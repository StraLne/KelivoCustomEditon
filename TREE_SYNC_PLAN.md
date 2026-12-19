# Kelivo 会话级同步 + OSS 增量备份 — 实施计划

- 状态：需求定稿；A0 真桶探针通过；A1 核心、移动端/桌面端 UI、provider、前台/桌面生命周期、新设备快照初始化与界面刷新、本地变更 1 秒防抖上传、消息墓碑、自动基线、连接探测、恢复暂停捕获已接；A2a 配置/生成历史与 A2b 文件同步已接；S3 凭据迁移、恢复后文件基线重置、全局互斥锁、ops 30 天清理与历史过期重初始化、工作区目录写锁、文件首轮 10 秒延迟、位置型字段锚点消息 ID、附件立即下载、S3/OSS 卡标题/HTTPS 校验/移动端测试连接、A2b 首次上传引导（总量/分类体积/要求提示/屏幕常亮/取消续传）、首次启用/导入阻塞进度、备份完整性验证（云端/本地两模式）、换同步密码分代（可中断续传）、首次上传 DB 快照体积清点、恢复后基线重建验证、增量云端数据组装整包 zip 服务、l10n state 已补；**2026-12-19 起同步链路改为明文：无客户端加密、无同步密码、无内容哈希校验，文件变化按 size+mtime 判断**；已清理旧同步加密/哈希代码，新增明文风险确认；安全性依赖 OSS 私有桶 + 仅授权该桶的 RAM AccessKey + AccessKey 存设备安全存储，建议 OSS 控制台开启 SSE-OSS；已构建 release APK 1.3.10.9（build 102，versionCode 2102，明文同步版，release 签名通过），真机/Windows 验收待做；剩余真机/Windows 验收、在带 libsodium 环境验证云数据整包组装
- 定稿日期：2026-12-17
- 仓库：`E:\claudecode\kelivo\kelivo-1.3.10`
- 分支：`fork-1.3.10`（`pubspec.yaml` 1.3.10+95）
- 目标平台：Android、Windows（阶段 A / B）；iOS/macOS/Linux 隐藏增量入口
- 规模：3 台设备，数据总量约 3–4 GB
- 约定：先读 `AGENTS.md`；桌面端与移动端成对改；图标用 `lucide_icons_flutter`；改表走 Drift 迁移与生成器；现有 WebDAV 整包备份、恢复、导入导出行为一律不改。

---

## 0. 需求定稿（修订版）

原始提示词已由 2026-12-17 的设计拷问修订。以下条目是**最终需求**；与原文冲突时以本节为准。

### 0.1 与原始需求不一致的 10 处

1. **不新增独立 OSS 卡**：复用并扩展现有 S3 目的地（`S3BackupClient`、`S3Config`、移动端 `_S3SettingsPage`、桌面端 S3 卡）。增加 `service=oss` 与阿里云 endpoint 预设，不出现第三张远程卡。
2. **配置不走文件级同步**：助手、供应商、世界书、技能等实际是 SQLite 行，并入记录级同步；文件链路只负责真正的文件。
3. **删除「同一消息 ID 两端内容不同 → 保留两个版本」**：现有编辑/重新生成是追加新 `message_rows`（新 ID + version），同 ID 内容分歧基本不会发生。改为确定性重排 + `updated_at` LWW。
4. **不复用 `mergeBackupSnapshot` 做首次合并**：它是整会话复制（有差异就生成 `merge-<hash>` 新会话），不是逐行合并。首次启用改为「快照行按序号 0 的操作重放，走与增量相同的应用引擎」。
5. **补三张同步表**：`provider_artifact_rows`、`message_prompt_rows`、`gen_ui_surface_state_rows`。
6. **附件以 `content_hash` 为跨设备身份**：`asset_rows.id` 是本地生成的；同 hash 不同 ID 时映射到本地 asset，并重写 `message_asset_rows`。
7. **位置型字段传锚点消息 ID**：`truncate_index`、`last_summarized_message_count`、`last_memory_extracted_order` 不再传整数。
8. **扩展删除墓碑**：`tombstone_rows` 增加 `scope='message'`；消息删除必须跨设备传播。
9. **S3/OSS 凭据进安全存储**：不再明文留在 `preference_rows`，不再进可移植设置和整包 zip。
10. **排除 linked 工作区**：不传行、不传文件，避免泄露 `hostPath` 和上传数据目录外的路径。

### 0.2 目标

1. 会话、消息及其从属数据按记录双向同步；前台自动运行；界面直接刷新，**不重启**。
2. 附件、图片、工作区等按文件增量同步；前台每 5 分钟一轮。
3. 保留现有整包 zip 备份/导出/恢复，内容完整可独立解压。
4. 两条新链路只做 S3 兼容对象存储（阿里云 OSS 为首要目标）；WebDAV 维持现状。
5. 支持 Android ↔ Android、Windows ↔ Windows、Windows ↔ Android。

### 0.3 非目标

- 不做 WebDAV 的逐文件或记录级同步。
- 不做后台常驻推送（无服务器；只在前台或 Windows 进程存活期间轮询）。
- 不做启动时文件对齐。
- 不做「两端都变就停下询问」的冲突弹窗；除消息版本由 append-only 模型自然保留外，一律本地优先/时间新者赢。

---

## 0.9 2026-12-19 变更：同步明文模式（覆盖既有加密设计）

- 同步链路（会话记录级 ops、基线快照、文件级增量对象）全部改为**明文存放**，不再有同步密码、salt、passwordVerifier、密钥派生、加解密、换密码分代。
- 操作文件 `.kenc` → `.json`；快照对象 `.db`（无 `.kenc`）；文件对象名改为 `sync/files/objects/<原路径>.<mtimeMs>.<设备ID前8位>`（超长路径回退 `_long/<mtimeMs>-<prefix>-<micros>`），不再带内容哈希。
- 文件索引条目只保留路径、size、mtimeMs、对象名、版本号；本地基线只保留 path/size/mtimeMs/version。
- 删除同步链路全部哈希计算与比对（扫描、首次全量、下载后校验、完整性验证），文件变化只按 `size + mtime(ms)` 判断；下载后只核对 size 并设置本地 mtime。
- 「验证备份完整性」改为检查存在性与大小，结果分 缺失 / 多余 / 大小不符；不再比对哈希。
- 开启同步前弹出一次明文风险确认：同步内容会明文存 OSS，含会话记录、附件和设置里的 API Key；确认后写入本地 `sync_local_state.plaintext_consent_v1`，之后不再重复弹。
- 安全建议：OSS 桶必须私有；RAM AccessKey 只授权该桶；AccessKey 仅存设备安全存储；可在 OSS 控制台开启 SSE-OSS，客户端不做加密。
- 旧同步加密文件（`sync_crypto.dart`、`sync_password_rotation.dart`、`sync_generation_objects.dart`、`sync_secret_store.dart`）已删除；现有 OSS 测试前缀需清空后重新全量上传。现有 WebDAV 与整包 zip 的加密、应用资产去重哈希保持不动。

## 1. 传输入口与 OSS

### 1.1 统一 S3/OSS 卡

- 扩展现有 S3 配置卡，标题改为「S3 / OSS 兼容存储」；字段沿用并补齐：
  - AccessKey ID、AccessKey Secret、Session Token（可选）
  - Endpoint、Region（OSS 可留空/忽略）、Bucket、前缀、path-style
  - 同步模式：整包（默认）/ 增量
- Endpoint 统一强制 HTTPS；现有 http endpoint 被拒绝并提示修改。
- 增量模式对所有 S3 兼容 endpoint 开放，阿里云只是预设。
- 阿里云 OSS 必须用虚拟主机风格（`pathStyle=false`）；path-style 返回 `SecondLevelDomainForbidden`。
- 卡内提供「测试连接」：验证读、写、列、删；删权限用临时探针对象，写完删掉，不碰已有对象。错误区分鉴权失败 / 无权限 / 桶不存在 / 域名不可达。
- 整包模式与增量模式共用同一目的地；切换模式不删除另一种模式的远端数据。切到增量时自动停掉整包定时自动备份；手动整包备份与导出仍可用。

### 1.2 凭据存储

- 新增 secure-storage 键（名称实现时确定），保存 S3/OSS 的 AccessKey ID、Secret、Session Token。
- 从可移植设置、整包 zip、日志、同步内容、项目文档中移除这三项。
- 旧 S3 配置迁移：首次读取时从旧 `s3_config_v1` 取出凭据写入安全存储，然后从 preference 中删除；迁移失败则提示重新输入。
- WebDAV 配置与凭据行为保持不变（按需求不改）。

### 1.3 A0 协议探针

签名 service 已参数化（`S3Config.signingService`）。2026-12-17 用真实桶（endpoint `https://oss-cn-chengdu.aliyuncs.com`、bucket `kelivo-multi-platform-sync`、region `cn-chengdu`）验证通过：

- `service=oss` 与 `service=s3` 都被接受；使用 `oss`。
- 必须 virtual-host（`pathStyle=false`）；path-style 返回 `SecondLevelDomainForbidden`。
- PUT / GET / ListObjectsV2 / DELETE 全部可用。
- `UNSIGNED-PAYLOAD` 流式上传可用（64 KB 探针文件）。
- `If-Match` / `If-None-Match` 返回 `NotImplemented`：条件写不可用。
- CopyObject 未单独探针；现有整包备份在该步失败时会回退到直接 PUT，而 PUT 已验证可用。

- `service=oss` 与现有 `service=s3` 的 SigV4 差异
- `UNSIGNED-PAYLOAD` 是否接受；不接受则改为签名 payload
- `PUT` / `GET` / `ListObjectsV2`（分页）/ `DELETE`
- `CopyObject`（现有整包备份 finalize 用到；不可用则走直接 PUT 回退）
- 条件写：`If-Match` / `If-None-Match`；不支持则写后读回比对
- 单次 PUT 50 MB 稳定性
- path-style 与虚拟主机风格
- UTF-8 对象键、含中文/空格的路径

回退顺序：S3 兼容适配 → 适配层加 OSS 原生 V4 签名。不允许为此新增第二套客户端接口。

### 1.4 远端布局

```
sync/meta.json                                 明文：格式版本、salt、密码校验值、当前 generation
sync/devices/<deviceId>.json                   明文设备头
sync/ops/<deviceId>/<startSeq>-<endSeq>.kenc   加密操作文件
sync/snapshots/<createdAt>-<deviceId>.json     明文快照元数据（含各设备水位）
sync/snapshots/<createdAt>-<deviceId>.kenc     加密数据库快照
sync/files/index.json                          明文文件索引（不含内容）
sync/files/objects/<root>/<path>.<hash16>.kenc 加密文件对象（内容寻址）
```

整包 zip 继续使用现有前缀与命名，不与其他子前缀互相覆盖。

---

## 2. 记录级同步

### 2.1 同步范围

**同步的表（A1）**

| 表 | 自然键 |
|---|---|
| `conversation_rows` | `id` |
| `message_rows` | `id` |
| `message_part_rows` | `(revision_id, ordinal)` |
| `message_prompt_rows` | `revision_id` |
| `provider_artifact_rows` | `(revision_id, kind)` |
| `gen_ui_surface_state_rows` | `(revision_id, surface_key)` |
| `asset_rows` | `id`（跨设备以 `content_hash` 对齐） |
| `message_asset_rows` | `(revision_id, asset_id, kind)` |
| `conversation_mcp_server_rows` | `(conversation_id, server_id)` |
| `tombstone_rows` | `(scope, entity_id)` |
| `extension_entity_rows`（会话级 kind） | `(kind, id)` |

会话级 `extension_entity_rows` kind：`messageFavorite`、`conversationContext`、`conversationCompression`、`conversationImageContext`。`composerDraft`、`contextCompressionTask`、`backupSessionLinkReceipt` 不同步。

**A2a 增加**

- 15 类 `BusinessEntityKind`：assistant、provider、providerGroup、mcpServer、worldBook、assistantMemory、quickPhrase、searchService、ttsService、instructionInjection、assistantTag、memoryEntry、workspace（仅 managed）、skill、userProfileField。
- `extension_entity_rows` 全局 kind：`compressionTemplate`、`compressionRecipe`。
- 生成历史：`generation_topic_rows`、`generation_batch_rows`、`generation_item_rows`。
- `preference_rows`：只同步 `BusinessKeyRegistry` 判为可移植的键；`localOnly` / `discarded` 与 `BackupPortability.devicePreferenceKeys` 不同步。
- 供应商、搜索、TTS 等配置里的 API Key 随行同步；操作文件与快照加密。

**不同步**

- 派生：`message_search_fts` / `message_search_pending`、`timeline_*`、`context_operation_state`、`gen_ui_surface_search`。
- 统计/审计：`usage_event_rows`、`usage_day_rows`、`gc_audit_rows`。
- 运行时/队列：`generation_run_rows`、`asset_gc_rows`、`asset_reference_dirty_rows`、`contextCompressionTask`、`composerDraft`。
- 安装本地：`chat_storage_meta_rows`。
- linked 工作区：整行与文件都排除；managed 工作区按正常规则同步。
- `environment/` 目录。

### 2.2 本地变更捕获

本地同步状态表与搜索/时间线索引一样，**运行时创建**，不升 Drift schema：

- 它们只存本机状态（变更日志、水位、设备 ID、暂停开关），不属于业务数据。
- 走 `SyncCapture.install()` / `uninstall()` / `discard()`，不触发 v10 迁移、schema dump/generate/steps，也不改 `currentSchemaColumns`。
- 备份与同步快照通过 `SyncCapture.discard()` 删除这些表和触发器，绝不把设备游标带出去。

表结构（实现见 `lib/core/services/sync/sync_capture.dart`）：

```
sync_change_rows(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  table_name TEXT NOT NULL,
  row_key TEXT NOT NULL,        -- 规范化 JSON 数组
  op TEXT NOT NULL,             -- insert / update / delete
  changed_at INTEGER NOT NULL   -- epoch micros
)
sync_applied_watermarks(
  device_id TEXT PRIMARY KEY,
  applied_seq INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
)
sync_local_state(key TEXT PRIMARY KEY, value TEXT NOT NULL)  -- 设备 ID 等，不参与同步
sync_control(key TEXT PRIMARY KEY, value TEXT NOT NULL)      -- capture_paused 等
```

- 在同步范围内的表上创建 `AFTER INSERT / UPDATE / DELETE` 触发器；`WHEN` 条件检查 `sync_control.capture_paused != '1'`。
- 触发器与业务写入同一事务；不逐个改现有写入代码。
- `row_key` 规则：
  - 稳定主键 → 主键
  - `message_part_rows` → `(revision_id, ordinal)`
  - `message_asset_rows` → `(revision_id, asset_id, kind)`
  - `conversation_mcp_server_rows` → `(conversation_id, server_id)`
  - `provider_rows` → `provider_key`
  - `extension_entity_rows` → `(kind, id)`
  - `tombstone_rows` → `(scope, entity_id)`
  - 其余 → `id`
- 待上传按 `(table_name, row_key)` 取最新一条；流式生成中 `message_rows.is_streaming = 1` 的记录不推送，完成后推最终行。
- 应用远端、整包恢复、导入、合并时置 `capture_paused = 1`；范围外派生表不装触发器。
- 推送时按记录读取当前行完整数据；行不存在则发 `delete`。
- 每次成功上传并写完设备头后，删除 `seq <= 已上传水位` 的变更行，避免日志无限增长。

### 2.3 上传

- 本机会话改动后约 1 秒防抖开始上传。
- 批量约 200 条或 1 MB，打包为加密操作文件：
  `sync/ops/<deviceId>/<startSeq>-<endSeq>.kenc`
- 每条记录：表名、行键、操作、变更时间、完整行数据（删除时 `row=null`）。
- 先上传操作文件，成功后写 `sync/devices/<deviceId>.json`：
  设备 ID、平台、最大序号、时间、应用版本、数据库版本、同步格式版本。
- 设备头只由该设备自己写；头写失败重试。没有变更不写对象。

### 2.4 轮询与拉取

- 前台每 30 秒列出 `sync/devices/`，比较对象修改时间/ETag；只下载变化的头。
- 与本地水位比较，有新序号再下载对应操作文件。
- 启动、回到前台、下拉刷新、立即同步时立刻拉取一次。
- 操作按序号应用；一批一个事务；期间 `capture_paused=1`；成功后更新该设备水位。
- 事务内 `PRAGMA defer_foreign_keys=ON`，按依赖顺序应用表。
- 不只用裸 SQL 改表：应用后补齐副作用：
  - 搜索/时间线/GenUI FTS 由现有触发器自动维护；确认触发器在应用路径生效。
  - 消息应用后显式 bump `conversation_rows.updated_at`（现有原地更新路径不会 bump）。
  - 失效并重载 `ChatService`：会话列表 revision、当前打开的会话窗口；被删会话正在打开时关闭或提示。**不得要求重启。**
- 没有新操作时不做数据库写入。
- 设备头数据库版本高于本机支持或与本机不一致 → 停止应用并提示升级落后一端，不能只应用一部分。

### 2.5 冲突与合并

- 时钟：墙上时钟 + `deviceId` 字典序兜底；时钟偏差写进文档。
- 同一行两端都改：比较行内 `updated_at`（消息可用 `timestamp`），新者赢；时间相同保留本地。
- 两条不同消息追加到同一位置：
  - `message_order` 冲突按 `(timestamp, id)` 确定性重排冲突段；重排只改顺序，不 bump `updated_at`，不产生变更记录。
  - `(group_id, version)` 冲突：同组内按 `(timestamp, id)` 重排 version。
  - `conversation_mcp_server_rows.ordinal` 冲突：按 `server_id` 重排为 `0..n-1`。
- 同一消息 ID 内容不同：`updated_at` 新者赢；现有模型下极少发生。
- 消息片段按 `(revision_id, ordinal)` 合并；同键取时间较新。
- 会话标题、置顶等元数据按时间取新。
- 同一条消息的多个版本由现有 append-only 机制自然保留，不需要合成新版本。

### 2.6 位置型字段

操作文件中：

- `truncate_index` → 对应截断起始消息的 `messageId`（`-1` 表示不截断）
- `last_summarized_message_count` → 第 N 条消息的 `messageId`
- `last_memory_extracted_order` → 对应消息的 `messageId`

应用时按本地 `message_order` 换回整数；找不到锚点则保留本地值。表结构不变。

### 2.7 删除

- `tombstone_rows` 扩展到 `scope='message'`；会话删除继续写 `scope='conversation'`。
- 删除消息写墓碑 + `changed_at`；片段靠外键级联。
- 应用远端删除：本地行在删除时间之后被改过 → 保留并重新上传；否则删除。
- 会话删除级联；之后到达的旧插入按删除时间忽略，不能复活。
- 墓碑保留 90 天；墓碑随记录同步，并包含在基线快照中。
- 删除记录过期后离线超过 30 天的设备可能复活已删数据，写进文档与验收。

### 2.8 基线快照与首次启用

- 复用 `ChatDatabaseRepository.createConsistentSnapshot`（`VACUUM INTO`）。
- 快照排除：变更日志、水位、派生索引、运行时/本地表；**包含墓碑**。
- A1 快照只含会话相关表；A2a 起扩展到业务配置与生成历史。
- 快照元数据明文：格式版本、创建时间、设备 ID、DB/应用/同步版本、各设备水位、加密对象名、SHA-256、大小。
- 新鲜度门控：最新快照 < 24 小时且覆盖所有设备当前水位 → 跳过；否则任意设备可上传。保留最新 3 份。
- 新设备（本地为空）：下载快照 → 解密 → 走 `RestoreStartupGate` staging → **允许重启一次** → 按快照水位设置 → 拉后续 ops。
- 本地已有数据、远端也有、本机无水位：
  - 下载快照到临时库；
  - 把各表行转换成「序号 0 的初始操作」；
  - 走与增量相同的应用/冲突引擎，`capture_paused=1`；
  - 合并后上传新快照，清空本地变更日志并把水位设为新快照值；
  - 允许重启一次（仅首次合并）。
- 远端无数据：当首台设备，上传一份基线快照。
- 首次启用/合并必须由用户在备份页手动确认。
- 操作日志保留 30 天；设备落后超过保留期 → 用最新快照重新初始化，并提示。

### 2.9 附件联动

- 应用远端消息时，若引用本机没有的附件文件，立即触发该文件下载，不等 5 分钟定时。
- 文件到之前沿用现有占位显示。
- `asset_rows` 应用时按 `content_hash` 找本地行；命中则把远端 `asset_id` 映射到本地 ID，并重写 `message_asset_rows` 的关联。

---

## 3. 文件级增量同步（A2b）

### 3.1 类别与范围

复用现有 `BackupCategory`（16 类）与 `BackupScope`：

- `files` → `upload`、`images`、`avatars`、`fonts`、`sessions`
- `creations` → `generations`
- `skills` → `skills`
- `workspaces` → `workspaces`

规则：

- `sessions/` 只同步 `outputs` 等非派生文件；跳过 `sessions/<id>/attachments`（聊天附件的派生副本，由源文件重建）。
- linked 工作区不传行、不传文件。
- 关闭某类别不是删除：不删远端对象，索引条目保留；重新勾选后按正常规则比较，期间的本地删除照常传播。
- 设备本地设置不参与同步。
- 首次启用前显示总量与各类别体积；要求 Wi-Fi、前台、屏幕常亮；可取消并下次续传。

### 3.2 基线与索引

- 每台设备每个后端保存基线：路径、大小、mtime、哈希、索引版本、设备 ID；按 Endpoint + Bucket + 前缀绑定。
- 四象限：只本地变 → 推；只远端变 → 拉；两边都变 → 本地优先；都没变 → 无操作。
- 索引字段：格式版本、generation、salt、密码校验值、每文件路径/大小/mtime/明文哈希/密文哈希/对象名/版本号、删除记录、跳过记录。
- 写索引：先读最新版本，同路径取版本号大者合并；阿里云 OSS 的 S3 兼容接口不支持条件写（`NotImplemented`），固定用写后读回比对；冲突重试最多 3 次。
- 只有索引写成功后才更新基线。
- 索引缺失但本地有基线 → 视为远端重置，重新全量推送并重建索引；解析/校验失败 → 本轮中止；索引版本低于基线 → 停止自动同步并提示。

### 3.3 推送

- 先用大小 + mtime 与基线比对，变了才重算哈希；每天或启动时做一次全量哈希。
- 先传资产对象，再写索引；索引原子替换。
- 本地删除：先写带删除记录的新索引，再删远端对象。
- 对象名：`<root>/<relative>.<plainHash16>.kenc`；内容寻址，避免覆盖竞态与换密钥原地覆盖。
- 对象键超过 OSS 安全长度（约 1000 字节）时，改用 `objects/<hash16>.kenc`，路径→对象名由索引维护。
- 上传前后各取一次大小和 mtime；不一致放弃本轮。
- 上传前检查磁盘空间；启动时清理未完成暂存目录与 `.partial`。

### 3.4 拉取

- 只下载哈希不同的文件；下载后校验哈希再替换；替换加目录锁。
- 替换失败（被占用）跳过并下轮重试；下载后本地 mtime 记为索引值。
- 冲突本地优先；扫描时文件正在写/读失败/大小变化 → 跳过并记录，不算删除。
- 索引引用的对象缺失或哈希不符：标记该路径需重传；持有正确副本的设备下轮补传。
- 单文件 > 50 MB 不传不下，记入忽略清单；消息引用处显示「文件过大，未同步」。
- 符号链接 / junction / reparse point 不跟、不传。

### 3.5 删除与回收站

- 同一路径既有文件条目又有删除记录时，版本号大的赢。
- 删除记录保留 30 天；保留期内不物理删远端对象；清理前比对当前索引，仍被引用的跳过；只清理 24 小时以前上传的孤儿对象。
- 另一端：删除记录版本大于本机基线且本地未改过 → 删本地并进回收站（14 天，可手动恢复）；本地改过 → 保留并重新上传。
- 回收站只覆盖应用内删除；终端里删掉的文件只能靠远端删除记录在 30 天内恢复；界面写明。

### 3.6 排除与阈值

- 排除目录：`node_modules`、`.git`、`__pycache__`、`.venv`、`venv`、`build`、`dist`、`.dart_tool`、`target`、回收站、临时目录、冲突副本。
- 50 MB 阈值与排除目录只用于增量同步，不影响整包 zip。
- 工作区只同步文件部分，不含运行时元数据；推送前取得目录写锁，正被终端/沙箱使用时跳过并记「本轮跳过」。

### 3.7 互转与验证

- 增量云端数据能组装成目录结构一致的整包 zip。
- 整包（普通 zip 与加密备份）能作为增量初始数据导入，导入后写基线。
- 「验证备份完整性」两种模式：比对哈希，结果区分哈希不符、缺失、多余。

---

## 4. 整包 zip 备份

- 保留现有入口、格式（`kelivo-backup` v3）、恢复路径；WebDAV 与 S3/OSS 都能用。
- 无论当前模式，随时能生成完整整包 zip（设置、数据库快照、全部资产类别）。
- 未加密 zip 用标准解压工具可完整还原；加密沿用现有格式。
- 导出未加密 zip 前警告明文含 API Key 与全部聊天记录；导出后不留临时目录。
- 整包 zip 不受 50 MB 阈值和排除目录影响。
- 增量模式只影响 S3/OSS 目的地的定时自动备份；手动整包备份与导出始终可用。

---

## 5. 加密

- **同步密码独立于整包密码**：新增 secure-storage 键；换同步密码不影响 OSS 上历史整包备份。
- 所有设备对同一后端使用同一个同步密码；`sync/meta.json` 存 salt 与密码校验值；密码错误在拉取开始前失败。
- 容器复用 `KELIVENC`：AES-256-GCM（可选 ChaCha20-Poly1305）、1 MiB 分块、每块认证。
- 新增版本位：全局 salt、每轮派生一次，本轮文件/ops/快照复用；禁止每文件重复 Argon2id。
- 文件对象、操作文件、快照都加密；索引、设备头、`sync/meta.json` 明文（只含路径、大小、哈希、设备 ID、序号、salt、校验值）。
- 远端加密而本机没设密码或密码不同 → 同步前直接报错。
- 换密码（A3）：分代前缀 `sync/generations/<generationId>/...` + 指针切换；先完整写入新代，全部成功后切指针，再删旧代；可中断续传；不得原地覆盖。
- 现有整包加密读写不被破坏。

---

## 6. 平台

### 6.1 Android

- 仅前台运行：记录同步 30 秒轮询、文件同步 5 分钟一轮；切后台停止；回前台立刻补一轮。
- 复用 `MobileBackground` / `AppLifecycleState` 判定；不新增后台服务。
- 凭据用 `flutter_secure_storage`（Android Keystore/加密偏好）。

### 6.2 Windows

- 进程运行期间（含最小化到托盘）按同样频率运行；窗口重新激活立刻补一轮。
- 复用 `DesktopScheduledTasks` 的「引擎存活即运行」模型；新增窗口 show/restore 钩子。
- 单实例沿用现有命名 mutex 与 `RestoreBusinessLease`；同一设备只允许一个实例同步。
- 凭据用 `flutter_secure_storage`（Windows DPAPI/Credential Manager）。
- 文件系统：大小写不敏感、非法字符、保留名、结尾空格/点、长路径、junction/符号链接、占用重试、不做换行转换、不改权限位。

### 6.3 iOS/macOS/Linux

- 隐藏增量模式、立即同步、回收站入口；S3/OSS 整包备份保持可用。
- 不新增平台验收。

### 6.4 跨平台路径

- 索引、操作日志、清单里的路径一律用 `/` 分隔的 UTF-8 相对路径。
- 消息附件引用沿用 `kelivo-file:///` 与 asset ID；legacy 绝对路径在发送前改写。
- 整包 zip 内路径统一 `/`、UTF-8；恢复前检查大小写冲突与 Windows 非法文件名。

---

## 7. 界面

- 统一 S3/OSS 卡（复用现有位置）：字段、测试连接、同步模式、上次同步时间/结果、立即同步。
- 备份页始终有「立即备份整包」「导出完整 zip」「验证备份完整性」三个入口。
- 设置里有回收站入口（文件、删除时间、剩余天数、恢复），注明仅覆盖应用内删除。
- 首次启用/合并显示阻塞式进度（合并期间暂停聊天写入）；完成后提示重启（仅首次合并/快照导入）。
- 首次全量提示 Wi-Fi、保持前台、屏幕常亮；显示总量与分类体积。
- 所有新增文案中英文两套，走 `tool/l10n/translate.py sync/check`；图标用 Lucide。

---

## 8. 里程碑

### A0：OSS 协议探针

- ~~参数化 `S3BackupClient` 的 service（`s3` / `oss`）。~~ 已完成（2026-12-17）。
- 写一个不提交凭据的探针脚本/测试，对真实桶执行 1.3 节全部检查。
- 输出：支持矩阵 + 需要适配的差异 + 是否启用原生签名兜底。
- 完成条件：整包备份与最小 ops 读写在同一桶上跑通。

### A1：会话记录同步（Android）

1. 本地捕获基础层：运行时创建变更表、水位表、暂停开关，安装触发器；完整行读取、设备 ID、ops/设备头格式、批量切分。
2. 同步核心：设备 ID、ops 文件、设备头、同步密码与 KELIVENC 扩展、30 秒轮询、应用、冲突重排、消息墓碑、锚点字段。
3. 最小基线快照：上传/下载/导入（允许重启一次），不做轮换与保留 3 份。
4. Android 前台生命周期与最小 UI：模式开关、状态、立即同步、首次启用向导。
5. 界面刷新：ChatService 列表 revision、当前会话窗口重载。
- 完成条件：两台 Android 真机；A 发消息 B 30 秒内看到且不重启；编辑/重新生成两端版本都在；同时发消息不撞唯一约束；删除传播；新设备快照启动；远端数据库版本高于本机时停止并提示。

### A2a：配置与生成历史

- 15 类业务实体、压缩模板/配方、生成三表、可移植偏好的触发器与应用。
- 快照扩展到业务表；新设备配置开箱即用。
- 完成条件：三台设备中任一台改供应商/助手/世界书，另一端同步后可用；linked 工作区不出现；生成历史一致。

### A2b：文件增量

- 基线、索引、推送、拉取、删除与回收站、分类、50 MB、首传向导、续传。
- 完成条件：3–4 GB 首次全量可中断续传；删文件另一端进回收站；关闭类别不删远端；同名重建不被旧删除记录删掉；配置变更重置基线。

### A3：收尾

- 快照轮换与保留 3 份、换密码分代、完整状态 UI、回收站页、完整性验证。
- 完成条件：需求第十一节「文件级与整包」全部通过。

### B：Windows

- 桌面备份面板对齐、托盘生命周期、DPAPI、Windows 文件系统规则、跨端 zip。
- 完成条件：手机 ↔ Windows 双向同步全部验收项通过。

---

## 9. 验收要点（修订）

**记录级（A1）**

- A 发消息 → B 前台 30 秒内看到，不重启。
- A 编辑/重新生成 → B 出现两个版本，可切换。
- A、B 同时发消息 → 两条都在，顺序一致，无唯一约束报错。
- A 删会话/消息 → B 同步后消失，旧消息不复活。
- B 离线后重开 → 补齐；新设备用快照 + ops 完整恢复。
- 两端都有数据首次启用 → 按记录合并，消息不丢。
- 远端 DB 版本高于本机 → 停止并提示。
- 同步后搜索、时间线、会话排序正确。
- Windows 托盘仍 30 秒轮询；Android 切后台停止。

**配置（A2a）**

- 助手/供应商/世界书/技能/MCP/记忆/压缩模板同步后可用。
- 供应商 API Key 同步；索引与日志里没有密钥。
- linked 工作区不出现、不传文件。

**文件与整包（A2b/A3）**

- 上传图片后 OSS 出现加密对象；再同步不产生新上传。
- 删本地图 → 另一端进回收站可恢复。
- 关闭类别不删远端；重新勾选后期间删除传播。
- 首次全量中断可续传；同名重建不被旧删除记录删掉；配置变更重置基线；恢复整包清空基线。
- 整包导出解压完整；整包可作为增量初始数据导入。
- 未设密码 zip 可标准解压；设密码导出有明文警告。
- 导出 zip 与日志不含 AccessKey；设备 ID 不在 zip 里。
- 回归：WebDAV 整包、S3 整包模式行为不变。

**跨平台（B）**

- Android ↔ Windows 30 秒内互见。
- `test:1.txt` / `CON.txt` 到 Windows 被跳过并记录，其他文件正常。
- `A.png` 与 `a.png` 检测冲突并记录，不覆盖。
- Windows 导出 zip 在 Android 恢复，反向也可以；中文文件名正常。
- 两端 schema 不一致时停止记录同步并提示。

---

## 10. 已知取舍与风险

1. 墙上时钟可能让两端排序略有差异；两条消息都保留。时钟偏差写进文档。
2. 索引、设备头、对象名是明文：路径、大小、哈希、设备 ID 可见；只有内容加密。
3. 删除记录 30 天过期后，离线超过 30 天的设备可能把已删文件传回来。
4. 3–4 GB 首次上传要几十分钟到一小时；只能前台、可暂停续传。
5. A1 不同步附件字节与配置，另一端先是占位；A2 补齐。
6. 现有 S3 用户会感受到两处行为变化：凭据迁移到安全存储、HTTP endpoint 被拒。
7. 阿里云 OSS 的 S3 兼容性未实测；A0 失败时按「S3 适配优先、原生签名兜底」处理。
8. `CopyObject`、条件写、`UNSIGNED-PAYLOAD` 可能在 OSS 上不可用，已有回退设计。
9. 数据库文件本身的体积、`sessions/<id>/attachments` 的占比尚未实测；A0/A1 前先量，决定快照体积与首传时长。

---

## 11. 待确认 / 待实测

- 数据库 `kelivo.db` 实际大小（当前只知总量 3–4 GB）。
- `sessions/`、`generations/`、`workspaces/` 各自体积。
- ~~OSS 桶的 region/path-style 选择与 RAM 子账号的最小权限清单~~ 已定：`cn-chengdu`，virtual-host；RAM 子账号待确认。
- ~~A0 探针结果~~ 已完成：virtual-host 必需；`oss`/`s3` 均可；PUT/GET/LIST/DELETE/流式 PUT 可用；条件写不可用；CopyObject 未单独测，现有回退到直接 PUT。
- ~~统一 S3 卡落在备份页的具体位置~~ 已定：保持现有 S3 卡位置，不移动布局。

---

## 12. 文档维护规则

- 开工前先读本文件。
- 每完成一个可验证小步（最多 20–30 分钟）更新一次。
- 只写验证过的事实；方案回退不删旧记录，标注「已废弃 + 原因」。
- 不放密码、密钥、token、AccessKey。
- 每步写明「Android 已验证 / Windows 待验证」。
- 变更日志时间倒序，一行一条。

---

## 13. 进度

### 已完成

- 2026-12-17：需求拷问完成；本计划定稿。
- 2026-12-17：**A0 签名参数化**。`S3Config` 新增 `signingService`（默认 `s3`，可设 `oss`），`S3BackupClient` 三处 SigV4 scope/signature 改为跟随配置。改动：`lib/core/models/backup.dart`、`lib/core/services/backup/s3_client.dart`。验证：`test/core/services/backup/s3_signing_service_test.dart` 3 条通过；现有 S3 测试 26 条通过。
- 2026-12-17：**A1 本地捕获基础层**。
  - `lib/core/services/sync/sync_capture.dart`：运行时建 `sync_change_rows` / `sync_applied_watermarks` / `sync_local_state` / `sync_control`，为 11 张会话表安装增删改触发器；支持暂停、按 `(表, 行键)` 取最新、按水位清理、整体丢弃。
  - `lib/core/services/sync/sync_delta_builder.dart`：按自然键读取当前完整行；行不存在发 delete；剔除 `message_part_rows.part_id`。
  - `lib/core/services/sync/sync_identity.dart`：设备 ID 首次生成并固定，只写 `sync_local_state`。
  - `lib/core/services/sync/sync_ops.dart`：ops 文件与设备头的 JSON 编解码、格式版本拒绝、200 条/1 MB 批量切分。
  - `lib/core/services/sync/sync_watermarks.dart`：每设备应用水位读写。
  - `lib/core/services/backup/s3_client.dart`：新增原始对象 `putRawObject` / `getRawObject` / `deleteRawObject` / `listRawObjects`，不写整包备份 manifest，支持 `If-Match` / `If-None-Match` 与 412。
  - `lib/core/services/backup/data_sync.dart`：整包备份 sanitize 时调用 `SyncCapture.discard()`，本地同步状态与触发器不进入 zip。
  - 验证：`test/core/services/sync/` 共 28 条通过；`s3_raw_object_test.dart` 7 条通过；`backup_portability_test.dart`、`app_database_schema_test.dart` 等 75 条相关测试通过。
- 2026-12-17：**A0 真桶探针通过**。验证 virtual-host、PUT/GET/LIST/DELETE、两种 service 名、`UNSIGNED-PAYLOAD` 流式上传；确认条件写不可用。新增 `S3Config.aliyunOss` 预设（强制 virtual-host + `oss`）与 `putRawFile`。探针只创建/删除临时对象；凭据仅从环境变量读取，未写入仓库。
- 2026-12-17：**A1 同步管线（本地可验证部分）**。
  - `lib/core/services/sync/sync_crypto.dart`：KELIVENC v5，全局 salt、每轮派生一次，1 MiB AES-256-GCM 分块、每块 AAD 绑定头部与序号；错误密码/篡改/版本/长度全部拒绝。9 条测试。
  - `lib/core/services/sync/sync_object_writer.dart` / `sync_object_reader.dart`：上传器/拉取器的远端接口，以及 `S3SyncObjectWriter` / `S3SyncObjectReader`（复用 `putRawObject` / `getRawObject` / `listRawObjects`）。
  - `lib/core/services/sync/sync_uploader.dart`：pending → 完整行 → 分批 → 加密 → `sync/ops/<device>/<start>-<end>.kenc` → 设备头 → 清理水位。流式消息/片段未完成时整轮暂停上传。5 条测试。
  - `lib/core/services/sync/sync_fetcher.dart`：列设备头 → 按水位筛 ops → 解密解码 → 校验设备/区间 → DB schema 版本拦截。6 条测试。
  - 验证：sync 测试累计 48 条；静态分析 `dart analyze --fatal-infos lib test integration_test tool` 与 `dart analyze --fatal-infos hook` 均 0 issue。
- 2026-12-17：**A1 应用引擎与端到端引擎**。
  - `lib/core/services/sync/sync_tables.dart`：A1 表注册表、自然键、时间戳列、应用时跳过的本地字段。
  - `lib/core/services/sync/sync_applier.dart`：行级 LWW；会话/消息墓碑；删除时本地较新则保留并重新入队；`message_order` 时间序重排；MCP ordinal 按 server_id 重排；message version 冲突按时间较老者保留、较新者顺延；附件按 `content_hash` 映射并重写 `message_asset_rows`；应用期间暂停捕获并推进水位；`onApplied` 回调。13 条测试。
  - `lib/core/services/sync/sync_engine.dart`：一轮「上传 → 拉取 → 应用」。3 条双数据库端到端测试（发送、更新、删除双向收敛）。
  - 验证：sync 测试累计 64 条；连同 S3 相关测试共 102 条通过；`dart analyze --fatal-infos lib test integration_test tool` 与 `dart analyze --fatal-infos hook` 均 0 issue。
- 2026-12-17：**A1 基线快照**。
  - `lib/core/services/sync/sync_crypto.dart` 新增文件级流式 `encryptFile` / `decryptFile`（空文件、多块、错密钥、截断）。4 条测试。
  - `sync_object_writer.dart` / `sync_object_reader.dart` 增加 `putFile` / `getFile` / `delete`；S3 实现走 `putRawFile` / `downloadToFile` / `deleteRawObject`。
  - `lib/core/services/sync/sync_snapshot.dart`：`VACUUM INTO` → `SyncCapture.discard` + 派生索引清理 → 清空 usage/GC/generation run → 流式加密 → 上传 `sync/snapshots/<base>.db.kenc` + 明文元数据（各设备水位、schema、SHA-256）→ `prune` 保留最新 3 份；`downloadLatest` 校验元数据/大小/哈希 → 解密 → schema 校验。4 条测试。
  - 验证：sync 测试累计 72 条；连同 S3 相关测试共 110 条通过；`dart analyze --fatal-infos lib test integration_test tool` 与 `dart analyze --fatal-infos hook` 均 0 issue。
- 2026-12-17：**首次启用合并**。
  - `lib/core/services/sync/sync_bootstrap.dart`：打开快照库，按 `syncTableSpecs` 读出所有行，转成序号 0..n-1 的 `insert` 记录，交给 `SyncApplier` 做 LWW 合并；`writeWatermarks:false`，不写入 `__snapshot__` 水位。2 条测试（空库导入、两端都有数据时本地较新者保留且快照独有行补入）。
  - 验证：sync 测试累计 74 条；连同 S3 相关测试共 112 条通过；静态分析 0 issue。
- 2026-12-17：**同步设置、凭据、调度器、会话**。
  - `lib/core/services/sync/sync_config.dart`：非密钥配置（endpoint/region/bucket/prefix/pathStyle/signing service/mode/enabled）存 `preference_rows` 的 `sync_config_v1`；已加入 `BusinessKeyRegistry.localOnlyKeys` 与 `BackupPortability.devicePreferenceKeys`，不进备份/同步。
  - `lib/core/services/sync/sync_secret_store.dart`：同步密码与 OSS AccessKey/Secret/SessionToken 走 `flutter_secure_storage`；`SecureKeyValueStore` 可注入内存实现测试。
  - `lib/core/services/sync/sync_controller.dart`：前台调度（记录 30 秒、文件 5 分钟）、单飞、停止/恢复、错误记录，不把错误抛回定时器。
  - `lib/core/services/sync/sync_session.dart`：首次打开创建 `sync/meta.json`（salt + 密码校验值），派生密钥、校验密码、构建 S3 reader/writer、跑引擎、上传/下载快照。
  - 验证：sync 测试累计 91 条；连同 S3 相关测试共 129 条通过；静态分析 0 issue。
- 2026-12-18：**app 接线与移动端 UI**。
  - `lib/core/providers/sync_provider.dart`：配置/凭据/密码、启用/停用、立即同步、上传/下载快照、状态与错误；`syncNow` 用 `force` 先等在途再新开一轮。
  - `main.dart` 注册 `SyncProvider`；`home_page.dart` 前台/后台切换启停调度器；`ChatDatabaseRepository.database` 暴露共享 DB。
  - `lib/features/backup/widgets/sync_settings_card.dart` + 移动端 S3 设置页：同步密码、启用开关、立即同步、上传基线；复用已保存的 S3/OSS 目的地；Aliyun endpoint 自动强制 virtual-host + `oss`。
  - l10n：新增 13 个键；按用户要求删除 ru/ko/tr 语言包（ARB、生成代码、`AppLanguage` 枚举、`translate.py` 目标与状态、Android `values-*`、iOS/macOS `.lproj` 与 Xcode/plist 引用），仅保留 en/zh_Hans/zh_Hant；`flutter gen-l10n` 通过。`translate.py check` 仅剩 zh_Hant 13 条手工翻译未入 state。
  - 验证：provider 2 条 + sync 目录 91 条，合计 93 条相关测试通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。
- 2026-12-19：**新设备快照初始化与界面刷新**。
  - `SyncSession.bootstrapFromSnapshot`：下载最新快照 → `SyncBootstrap.mergeSnapshotFile` 合并 → 按元数据写入各设备水位 → 清理解密文件；空设备得到全量，已有数据走 LWW。
  - `SyncProvider.bootstrapFromSnapshot`：打开会话、合并、启用增量并启动调度器。
  - 移动端同步卡新增「从远端快照导入」按钮（未启用时显示）；新增 2 个 l10n 键，en/zh/zh_Hans/zh_Hant 已填，`flutter gen-l10n` 通过。
  - `ChatService.reloadAfterExternalSync` + `ChatController` 监听：同步应用后清消息缓存、重载会话列表；当前打开的会话若受影响则重新加载。`main.dart` 把该回调作为 `onApplied` 传给 `SyncProvider`。
  - 验证：provider 3 条 + sync 目录 92 条，合计 95 条相关测试通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。
- 2026-12-19：**桌面端 UI 与 Windows 生命周期**。
  - `DesktopBackupPane` 在 S3 卡之后插入同一张 `SyncSettingsCard(destination: s3)`，桌面端获得同步密码、启用/停用、立即同步、上传基线、从远端快照导入。
  - `home_page.dart`：移动端非前台停同步；桌面端最小化/隐藏到托盘不停止，进程存活期间继续按间隔轮询。
  - `SyncProvider.onForeground`：已在前台时再触发一轮立即同步；`desktop_window_controller` 的 `onWindowFocus`/`onWindowRestore` 与 `desktop_tray_controller._showWindow` 调用 `notifyDesktopActivated`。
  - 验证：95 条 sync/provider 测试通过；`dart analyze` 0 issue。
- 2026-12-19：**文件级增量同步 A2b（核心）**。
  - `lib/core/services/sync/sync_file_index.dart`：远端索引（files/deletions/skipped/version）与本地基线模型；`FileSyncBaselineStore` 落盘 JSON。
  - `lib/core/services/sync/sync_file_scanner.dart`：按 `BackupScope.assetRoots` 扫描；排除目录、`sessions/<id>/attachments` 派生副本、符号链接、>50 MB；Windows 非法名/保留名/大小写冲突规则。
  - `lib/core/services/sync/sync_file_engine.dart`：本地上传/更新、远端拉取/更新（校验密文与明文哈希）、双边删除（本地进回收站）、30 天删除记录清理、索引写后读回校验、基线仅在索引成功后更新；内容寻址对象键 `sync/files/objects/<path>.<hash16>.kenc`。
  - `SyncSession.runFiles` + `SyncProvider._runFileSync` 接入 `SyncController.fileRunner`（5 分钟）；`main.dart` 传入内容根目录、基线文件、回收站目录、Windows 规则。
  - 验证：file engine 5 条 + provider 4 条 + sync 目录共 101 条测试通过；`dart analyze` 0 issue。
- 2026-12-19：**文件同步收尾：回收站、索引冲突重试、孤儿清理**。
  - `lib/core/services/sync/sync_recycle_bin.dart`：14 天回收站 `move` / `list` / `restore` / `pruneExpired`；引擎删除改用回收站，启动时清理过期项。
  - `sync_file_engine.dart`：索引写入冲突时合并本轮改动并重试最多 3 次；删除记录保存 `objectKey`，30 天内不清理对应对象；索引写成功后清理 24 小时以上未引用孤儿对象。
  - `SyncProvider` 暴露 `listRecycleBin` / `restoreFromRecycleBin`；`SyncRecycleBinDialog` 列出路径、删除时间、剩余天数并可恢复；同步卡新增「回收站」入口（移动端与桌面端共用）。
  - 新增 6 个 l10n 键（en/zh/zh_Hans/zh_Hant），`flutter gen-l10n` 通过。
  - 验证：sync 目录 + provider 共 107 条测试通过；`dart analyze` 0 issue。
- 2026-12-19：**首次启用文件冲突副本**。
  - `sync_file_engine.dart`：无基线且同路径内容不同时按 mtime 新者赢；输的一方保存到 `conflict_copies/<now>-<counter>/<path>`（独立目录，不在资产根，不参与扫描/同步/zip）；`SyncFileRunResult.conflicts` 计数。
  - `SyncSession.runFiles` / `SyncProvider` / `main.dart` 传入 `conflictCopies` 目录（应用数据根下 `conflict_copies/`）。
  - 验证：file engine 9 条 + sync/provider 共 109 条测试通过；`dart analyze` 0 issue。
- 2026-12-19：**文件同步类别勾选**。
  - `SyncConfig.fileScope`（BackupScope，JSON `file_scope`）；`SyncProvider._runFileSync` 使用配置里的 scope，不再写死全类别。
  - 同步卡新增 4 个类别开关（files / creations / skills / workspaces），复用 `BackupCategoryLabels`；切换即保存配置，关闭类别不删远端、基线保留。
  - 新增 l10n 键 `backupPageSyncFileCategories`；`flutter gen-l10n` 通过。
  - 验证：配置 scope 往返 + file engine 类别过滤测试；sync/provider 共 111 条测试通过；`dart analyze` 0 issue。
- 2026-12-19：**Windows 名称规则测试与 50 MB 未同步标记**。
  - `SyncFileScanner.windowsNameProblem` / `caseConflictPaths` 改为可测纯函数；大小写冲突按排序后第一个路径保留，后者记 `case_conflict`。
  - `SyncFileBaseline.skipped` 持久化；索引 `skipped` 改为合并而非整张替换，避免另一台设备清掉跳过记录。
  - `SyncProvider.isFileSkipped` 将 `kelivo-file:///...` 归一化为相对路径查询；消息附件渲染在 `ImagePart`/`FilePart` 不可用且被跳过时显示「文件过大，未同步」。
  - 新增 l10n 键 `backupPageSyncFileTooLarge`（en/zh/zh_Hans/zh_Hant），`flutter gen-l10n` 通过。
  - 验证：sync/provider 共 114 条测试通过；`dart analyze` 0 issue。
- 2026-12-19：**本地变更 1 秒防抖上传**。
  - `SyncCapture.hasPending` 快速检查待上传变更。
  - `SyncController.runRecordsNow` 只触发记录链路，不连带文件同步。
  - `SyncProvider` 新增变更观察器：前台/启用时每 1 秒检查，发现待上传变更后防抖 1 秒触发记录上传；后台/停用/dispose 停止；间隔与防抖可注入（测试用短间隔验证）。
  - 验证：capture/controller/provider 各新增 1 条；sync/provider 共 117 条测试通过；`dart analyze` 0 issue。
- 2026-12-19：**需求补齐：A2a 配置/生成历史、消息墓碑、自动基线、连接探测、恢复暂停捕获**。
  - 消息删除在 `_deleteMessages` 同事务写 `scope='message'` 墓碑并 90 天清理；新增 `tombstoneScopeMessage`。
  - A2a：`syncTableSpecs` / `sync_delta_builder` / 触发器新增 15 类业务实体表、`preference_rows`（`SyncPreferencePolicy` 只同步可移植键）、生成历史三表；`extension_entity_rows` 捕获 `compressionTemplate`/`compressionRecipe`/`workspace`/`skill`，排除 linked workspace；applier 增加依赖顺序、linked workspace 与不可移植偏好拦截、generation 父子存在性检查。
  - 首次合并后上传新基线快照并清理已覆盖的本地变更日志；`SyncSnapshot.isFresh` + `SyncSession.maybeUploadSnapshot` + provider 每小时检查，实现每日自动基线快照；启用增量时通过 `onIncrementalEnabled` 关闭整包自动备份（`main.dart` 接入 `SettingsProvider`）。
  - `SyncProvider.testConnection` 升级为读/写/列/删完整探测（写临时对象、读回、列出、删除、再确认不存在）；新增本地 HTTP 服务器测试。
  - `SyncCapture.runPaused` 在 `ChatService.mergeDatabaseSnapshot` 与 `DataSync.restoreFromLocalFile` 期间暂停捕获。
  - 文件同步：远端索引版本低于本地基线时抛 `index_rollback`；上传前重新 stat，大小/mtime 变化则放弃本轮。
  - 验证：sync/provider + delete 测试共 128 条通过；`dart analyze` 0 issue。
- 2026-12-18：**S3/OSS 凭据迁入安全存储**。
  - 新增 `lib/core/services/backup/s3_credential_store.dart`（`S3Credentials` / `S3CredentialStore` / `SecureKeyValueStore`，键 `kelivo.s3.credentials`）；`SyncSecretStore` 只保留同步密码，`SyncProvider` 注入独立 `S3CredentialStore`。
  - `S3Config.toJson` 不再写出 `accessKeyId`/`secretAccessKey`/`sessionToken`，`fromJson` 不再从 preference 读取凭据；新增 `storedCredentialsFrom` / `scrubStoredCredentials`。
  - `SettingsProvider` 首次加载时把旧 `s3_config_v1` 中的凭据写入安全存储并从 preference 原子剥离；写入失败置 `s3CredentialMigrationFailed` 并提示重新输入（移动端 S3 设置页与桌面 S3 卡均有提示）。后续 `updateS3Config` 分离写 preference 与安全存储，失败回滚并保持 `BackupSettingsSaveException`。
  - `BackupPortability.portable`、`BackupPortability.sanitizeDatabase`、`BusinessRestoreService._portablePreferences` 都会剥离旧 `s3_config_v1` 里的凭据，整包导出/导入不再携带。
  - 新增 l10n 键 `backupPageS3CredentialsMigrationFailed`。
  - 验证：`backup_server_settings_test` 6 条通过（含迁移成功/失败与队列保存）；`backup_portability_test` 全通过；`dart analyze` 0 issue。
- 2026-12-18：**恢复/导入后文件基线重置**。
  - `SyncFileBaselineStore.clear()`（`FileSyncBaselineStore` 删除基线文件）；`SyncResetHooks` 改为异步回调，`DataSync.restoreFromLocalFile`、`CherryImporter`、`ChatboxImporter` 在提交后 `await notifyDataReplaced()`。
  - `CherryImporter` / `ChatboxImporter` 的提交包在 `SyncCapture.runPaused` 内；`BusinessRepository` 增加 `database` getter 供暂停捕获使用。
  - `SyncProvider._handleDataReplaced` 清空基线、标记 `needsFileBaselineReset` 并在下一次文件同步成功后清除；同步卡显示 `backupPageSyncFileBaselineReset`。
  - 验证：`sync_provider_test`（基线清空后下次同步恢复）通过。
- 2026-12-18：**运行期收尾**。
  - 全局互斥：`BackupActivity` 新增 `syncActive` / `anyActive` / `beginSync()` / `endSync()`；记录/文件同步、启用、快照导入在备份/恢复/导出期间跳过或报忙；备份弹窗、导出、外部自动备份、本地快照任务改为检查 `anyActive`。
  - 文件同步首轮延迟：`SyncController.startupFileDelay` 默认 10 秒，启动后先跑记录链路，10 秒后补首轮文件；显式「立即同步」仍立即跑文件链路。
  - ops 保留与历史过期：新增 `lib/core/services/sync/sync_retention.dart`（30 天清理，清理前先写 `sync/ops/pruned.json` 标记各设备已清理到的序号）；`SyncFetcher` 在水位落后于清理标记或无可用 ops 时抛 `SyncHistoryExpiredException`；`SyncProvider` 捕获后用最新快照重新初始化并置 `historyExpiredReinitialized`，同步卡提示 `backupPageSyncHistoryReinitialized`；`SyncUploader` 上传成功后同时记录本设备水位，使快照元数据覆盖自身已上传序号。
  - 工作区目录写锁：新增 `WorkspaceActivity` 活跃目录注册表；`WorkspaceFileCoordinator.isLocked` 查询在途锁；`TerminalSessionManager` 在会话存活期间持有 workspace/session 挂载目录，`workspace_tools_service` 的 shell 命令执行期间持有 workspace 根；`SyncFileEngine` 对 `workspaces/<id>/...` 在目录被占用时跳过推/拉/删并写入 `skipped.reason = workspace_busy`，下一轮不忙后自动恢复。
  - 验证：`sync` 目录 + provider + settings/portability/backup_activity 共 155 条测试通过（新增 retention、fetcher、workspace busy、目录锁、互斥、基线重置、历史重初始化测试）；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。
- 2026-12-18：**l10n state 补齐**。
  - 新增 `backupPageSyncFileBaselineReset`、`backupPageSyncHistoryReinitialized`（此前 `backupPageS3CredentialsMigrationFailed` 已加），en/zh/zh_Hans/zh_Hant 手工翻译并 `flutter gen-l10n` 通过。
  - 补齐 `tool/l10n/state/zh_Hant.json` 26 条同步相关键指纹（含此前 23 条与新增 3 条）；`python tool/l10n/translate.py check` 输出 `zh_Hant: 0 pending / 6075 messages`，无失败项。

- 2026-12-19：**位置型字段锚点消息 ID**。
  - 新增 `lib/core/services/sync/sync_positional_fields.dart`：上传/快照时把 `truncate_index`、`last_summarized_message_count`、`last_memory_extracted_order` 换成锚点消息 ID（无法锚定则移除字段，`-1`/`0` 保留哨兵）；`SyncDeltaBuilder` 与 `SyncBootstrap` 接入。
  - `SyncApplier` 移除 `skipOnApply` 跳过逻辑：事务内先省略位置字段 upsert 会话，消息 upsert/重排后再按本地 `message_order` 解析锚点并回写整数；找不到锚点保持本地值/默认值（同一 ops 文件内新增的会话+消息也能解析）。
  - 验证：delta_builder 2 条、applier 3 条新测试通过（锚点编码、同文件解析、缺失锚点保留本地）。
- 2026-12-19：**附件立即下载**。
  - `SyncApplyResult.referencedAttachmentUris` 收集已应用 `message_part_rows` 中 `image`/`file` 的 `kelivo-file://` URI；`SyncProvider._pullMissingAttachments` 对本地缺失路径立即调用 `SyncSession.pullFiles`，成功后再次触发 `onApplied` 刷新界面。
  - 新增 `SyncFileEngine.pullPaths`（只拉缺失文件、按 scope/windowsRules 过滤、保留已有文件、失败留待下轮）与 `SyncSession.pullFiles`。
  - 验证：applier URI 收集、file engine `pullPaths`、provider 端到端「应用消息后立即拿到附件」测试通过。
- 2026-12-19：**统一 S3 / OSS 卡补齐**。
  - l10n `backupPageS3ServerSettings` 改为「S3 / OSS 兼容存储 / Compatible Storage」；新增 `backupPageS3HttpsRequired`。
  - `S3Config.endpointError`：非 loopback 的 http endpoint 判为 `https_required`；`S3BackupClient._validateConfigBasics`、`SettingsProvider.updateS3Config`（`BackupSettingsSaveException('s3_https_required')`）、`SyncSession.open` 均拒绝；loopback 保留给本地测试服务。移动端/桌面 S3 卡显示 HTTPS 提示；保存/测试失败按原因提示。
  - 移动端 `_S3SettingsPage` 新增「测试连接」按钮（用表单当前值调用 `S3BackupProvider.test`）。
  - 验证：`backup_server_settings_test` HTTPS 2 条新测试、`s3_signing_service_test` 客户端拒绝测试、备份页 widget 测试（除 2 条 libsodium 加密用例）通过；`translate.py check` 0 pending / 6076 messages。

- 2026-12-19：**A2b 首次启用引导与可取消文件同步**。
  - `SyncFileScanner.measure`：按与扫描相同的过滤规则只做 stat 统计总量/分类体积/超大跳过数，不读内容哈希。
  - `SyncProvider`：`needsInitialFileSyncGuide`、`measureInitialFiles`、`fileSyncRunning`、`cancelFileSync`；首轮文件同步期间按移动端平台持有/释放 wakelock（可注入测试）；每轮结束更新基线存在状态并通知 UI。
  - `SyncFileEngine.run` 支持 `isCancelled`：取消后停止继续推送/拉取/删除，仍写出已上传对象的索引与基线，下一轮自动续传；`SyncFileRunResult.cancelled`。
  - `SyncSettingsCard`：首次启用前弹出阻塞式对话框展示总量与 files/creations/skills/workspaces 分类体积、Wi-Fi/前台/屏幕常亮提示，可取消；移动端在非 Wi-Fi/以太网时提示先连 Wi-Fi；同步/文件上传进行中显示进度条与「取消上传」按钮；保存目的地时保留 `fileScope`。
  - 新增 9 个 l10n 键（en/zh/zh_Hans/zh_Hant）并更新 zh_Hant state 至 6085；`translate.py check` 0 pending。
  - 验证：measure/cancel-resume/provider wakelock 与引导状态测试通过；核心测试 181 条通过，`dart analyze --fatal-infos lib test integration_test tool` 0 issue；备份页 widget 测试除 2 条 libsodium 加密用例外通过。

- 2026-12-19：**阻塞式进度与备份完整性验证**。
  - `SyncSettingsCard`：启用增量与导入快照时弹出不可关闭的 `DialogRoute` 阻塞进度（`backupPageSyncProgressEnabling` / `backupPageSyncProgressImporting`），防止合并期间继续操作。
  - 新增 `lib/core/services/sync/sync_file_verifier.dart`：
    - `verifyRemote`：下载索引引用的密文对象，校验密文 SHA-256 与解密后明文 SHA-256，报告哈希不符、缺失对象、索引未引用的多余对象（保留删除记录中的 objectKey）；
    - `verifyLocal`：按 scope 扫描本地文件计算 SHA-256 与远端索引比对，报告哈希不符、缺失文件、索引外的多余文件。
  - `SyncProvider.verifyFiles(mode)` 接入会话/锁/临时目录；同步卡新增「验证备份完整性」入口，选择云端/本地模式并显示检查数、哈希不符/缺失/多余列表。
  - 新增 13 个 l10n 键（en/zh/zh_Hans/zh_Hant）并更新 zh_Hant state 至 6099；`translate.py check` 0 pending。
  - 验证：`sync_file_verifier_test` 3 条通过（正常、云端异常、本地异常）；核心测试 184 条通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**文件索引缺失重置与回退阻断提示**。
  - `SyncFileEngine` 区分「远端索引对象不存在」与「索引解析失败」：索引不存在但本地有基线时视为远端重置，清掉本地基线并重新全量推送重建索引；解析失败仍中止本轮。
  - 远端索引版本低于本地基线仍抛 `index_rollback`；`SyncProvider` 捕获后置 `fileSyncBlocked` 暂停自动文件同步并在同步卡显示 `backupPageSyncFileIndexRollback`，保存同步配置或重新启用时解除；同步卡同时展示 `status.lastError`（`backupPageSyncLastError`）。
  - 验证：file engine 新增索引缺失重建测试、更新回退测试；核心测试 185 条通过；l10n state 6101；`dart analyze` 0 issue。

- 2026-12-19：**换同步密码分代（可中断续传）**。
  - `SyncRemoteMeta` v2：`generation_id` 可选；v1（无分代）保持原顶层 `sync/...` 布局，换密码后写入 `sync/generations/<id>/...`。新增 `SyncGenerationObjectReader/Writer` 把逻辑 `sync/...` 键映射到分代前缀且自动还原列出键。
  - `SyncSession.open` 先读 meta 再按 `generationId` 包装 reader/writer；`SyncSession.rotatePassword` 接入 `SyncPasswordRotation`。
  - `SyncPasswordRotation.rotate`：用新密码派生新 key；把所有旧对象流式解密→重新加密→写入新分代（明文元数据直接复制），随后重写 `sync/files/index.json` 的 `cipher_hash`（版本 +1）与 `sync/snapshots/*.json` 的 `cipher_sha256/ciphertext_bytes`；验证全部键写入后最后写 `sync/meta.json` 切指针，再删旧对象；待迁移状态（generationId/salt/verifier）存 `sync_local_state`，新密码暂存 secure storage 待用键，同密码重试跳过已写入对象续传；完成后清理待迁移状态。
  - `SyncSecretStore` 新增 pending password 读写删；`SyncProvider.rotatePassword` 成功后更新主密码并重开新分代会话；同步卡新增「更换同步密码」对话框与阻塞进度提示；新增 5 个 l10n 键并更新 zh_Hant state 至 6106。
  - 验证：`sync_password_rotation_test` 2 条通过（完整轮换后旧密码失效且新设备可读、模拟中途失败后同分代续传）；核心测试 187 条通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**首次上传前 DB 快照体积清点与恢复后基线验证**。
  - `SyncProvider.measureDatabaseBytes` 通过 `PRAGMA page_count/page_size` 计算数据库体积；首次上传对话框新增 `backupPageSyncFirstUploadDatabase` 行展示数据库快照体积（l10n state 更新至 6107）。
  - 强化恢复/导入后流程测试：数据被替换后下一次同步会上传恢复后的本地文件并成功写出基线（`upload/restored.txt` 进入基线且远端出现 `sync/files/` 对象）。
  - 验证：`sync_provider_test` 12 条通过；核心测试 187 条通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**增量云端数据组装成整包 zip**。
  - 新增 `DataSync.assembleSnapshotArchive`：用给定快照 DB 文件 + 资产根目录生成现有 v3 `kelivo-backup` 整包 zip（导出可移植设置、manifest、settings.json、database/kelivo.db、资产目录）；为 `_prepareBackupArchive` 增加 `assetRootPathsOverride` / `appVersionOverride`。
  - 新增 `lib/core/services/sync/sync_cloud_archive.dart`：下载并解密最新远端快照，读取远端文件索引并按 scope 用 `SyncFileEngine.pullPaths` 解密物化到临时目录，再调用 `DataSync.assembleSnapshotArchive` 生成整包 zip；同步暴露 `SyncFileEngine.readRemoteIndex` / `isPathInScope`。
  - 新增 `sync_cloud_archive_test`（检查 zip 含 manifest/settings/database/资产且 manifest 为 v3）；本机因 `NIX_SKIP_SODIUM_BUILD_HOOKS=1` 缺 libsodium native assets 自动跳过，需在带 MSVC/真机环境跑此测试。
  - 验证：`dart analyze --fatal-infos lib test integration_test tool` 0 issue；核心测试 187 条通过（另 1 条 libsodium 依赖测试跳过）。

- 2026-12-19：**构建 release APK 1.3.10.3（build 96）**。
  - 按约定用 `flutter build apk --release --split-per-abi --build-name=1.3.10.3 --build-number=96` 构建，未加 `--no-pub`；构建通过，产出 `build/app/outputs/flutter-apk/kelivo-1.3.10.3-{arm64-v8a,armeabi-v7a,x86_64}-release.apk` 及 `.sha1`。
  - 校验：`aapt2 dump badging` 显示 versionCode 2096 / versionName 1.3.10.3（arm64-v8a），`apksigner verify --print-certs` 为 Kelivo Release 证书；未上传 GitHub Release，未提交工作区。

- 2026-12-19：**修复同步捕获触发器导致启动失败并重建 1.3.10.4**。
  - 现象：真机（畅享 10s / Android，已启用增量同步）安装 1.3.10.3 后重启报 `trigger_schema:gen_ui_surface_state_rows`，启动失败数据目录完好。
  - 原因：`SyncCapture.install` 在 `gen_ui_surface_state_rows` 上创建 `sync_capture_*` 运行时触发器，而 `GenUiDerivedSchema.validate` 统计该表及其 `gen_ui_*` 触发器时未排除同步捕获触发器，导致数量不符。
  - 修复：`GenUiDerivedSchema.validate` 查询排除 `sync_capture_*` 触发器；新增 `gen_ui_schema_test` 用例覆盖「允许同步捕获触发器、仍拒绝其他意外触发器」。
  - 重新构建 `1.3.10.4`（build 97，versionCode 2097）：`aapt2` 校验 versionName/versionCode，`apksigner` 校验 Kelivo Release 签名通过；APK 覆盖安装可保留现有数据。
  - 验证：`gen_ui_schema_test` 18 条通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**修复 sync_config_v1 偏好编码导致启动失败并关闭仅 Wi-Fi 限制，重建 1.3.10.5**。
  - 现象：真机安装 1.3.10.4 启动报 `business_preference_value:sync_config_v1`（BusinessRepository 解码 preference 失败）。
  - 原因：`SyncConfigStore.save` 直接写 `preference_rows.value` 为 JSON 对象，但该表约定值是 JSON 标量（字符串需二次 JSON 编码）；`preferenceSnapshot` 解码所有行时抛错。
  - 修复：`SyncConfigStore.save` 写二次编码的 JSON 字符串，`load` 同时兼容字符串标量与旧对象格式；`BusinessStartupGate` 在迁移后、加载偏好前修复旧的 raw-object `sync_config_v1` 行（保留原 JSON 配置不丢失）；新增 startup gate 与 sync_config 回归测试。
  - 按用户要求移除首次上传的「仅 Wi-Fi」阻断检查：删除 `connectivity_plus` 检查与相关代码，l10n 文案改为「大量文件建议使用 Wi-Fi」；同步卡相关导入清理。
  - 重新构建 `1.3.10.5`（build 98，versionCode 2098），aapt2/apksigner 校验通过。
  - 验证：`business_startup_gate_test` 与 `sync_config_test` 全部通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**优化首次启用增量同步卡顿，重建 1.3.10.6**。
  - 原因：`enableIncremental` 阻塞进度期间在主 isolate 上同步执行 Argon2id 19 MiB 派生（低端机约 1–3 秒冻结），且首轮记录同步内立即执行 `_maybeAutoSnapshot`（VACUUM INTO 80 MB 库 + Dart AES-GCM 逐块加密 + SHA-256），导致进度弹窗丢帧/假死。
  - 修复：`SyncCrypto.deriveKey` 用 `Isolate.run` 把 Argon2 放后台 isolate；新增 `SyncCryptoKey.encryptFileWithDigest` 在后台 isolate 流式加密并同轮计算密文 SHA-256（快照创建改用，不再主线程重复读文件哈希）；`SyncProvider` 首次启用/快照导入时将自动基线快照延后 1.5 秒在初始化完成后执行，并受同步互斥锁保护。
  - 重新构建 `1.3.10.6`（build 99，versionCode 2099），aapt2/apksigner 校验通过。
  - 验证：`sync_crypto_test`、`sync_crypto_file_test`、`sync_snapshot_test`、`sync_provider_test` 共 30 条通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**进一步消除首次同步后的整页卡顿，重建 1.3.10.7**。
  - 文件扫描 `SyncFileScanner.scan` 整体移到 `Isolate.run`，哈希计算不再阻塞 UI isolate；仅在无 isolate 环境回退本地扫描。
  - 文件上传对 ≥256 KB 的文件改用后台 isolate 流式加密并同时计算密文 SHA-256（`encryptFileWithDigest`），避免主 isolate 做 AES + 二次哈希；小文件保留内联路径减少 isolate 启动开销。
  - `SyncSnapshot` 的 `VACUUM INTO` 优先通过 `PRAGMA database_list` 取得主库路径，在后台 isolate 用独立 sqlite3 连接执行，不再占用 Drift 主连接队列；内存库/失败时回退原连接。
  - 重新构建 `1.3.10.7`（build 100，versionCode 2100），aapt2/apksigner 校验通过。
  - 验证：file scanner/engine、snapshot、provider 共 33 条测试通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**上传提速，重建 1.3.10.8**。
  - `SyncFileEngine` 推送改为 4 路并发 worker（加密+上传并发），完成后按扫描顺序确定性分配索引版本/写入 `changedFiles`；取消语义保持：仅已完成上传进入索引/基线，下轮续传。
  - `S3BackupClient` 对不可取消请求（同步读写、探测、列表）复用静态 `http.Client` 长连接，避免每个小文件重新 TCP/TLS 握手；可取消备份上传仍使用独立 client 以保证取消时只关闭自身连接。
  - 快照上传前 gzip 压缩（`Isolate.run` 流式压缩），元数据新增 `compressed`；下载时按标记流式解压后再校验打开；`plaintextBytes` 保留原库大小，`ciphertextBytes/cipher_sha256` 为压缩后密文信息。老版本不识别 `compressed` 标记，需双端都使用新版本才能读取新快照。
  - 重新构建 `1.3.10.8`（build 101，versionCode 2101），aapt2/apksigner 校验通过。
  - 验证：file engine/snapshot/provider/session 36 条测试通过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue。

- 2026-12-19：**同步链路改为明文 + 无哈希校验，移除同步加密/密码**。
  - 删除 `sync_crypto.dart`、`sync_password_rotation.dart`、`sync_generation_objects.dart`、`sync_secret_store.dart` 及对应测试；`SyncRemoteMeta` 仅保留 `format_version: 1`；`SyncSession.open` 不再需要密码/派生密钥/分代包装。
  - `SyncUploader` 直接写明文 JSON ops：`sync/ops/<deviceId>/<start>-<end>.json`；`SyncFetcher` 直接解码 JSON；`SyncOpsRetention` 仅匹配 `.json`。
  - `SyncSnapshot` 改为明文快照：对象 `sync/snapshots/<base>.db`（保留 gzip 压缩标记与 `objectBytes` 大小核对），删除 ciphertextBytes/cipherSha256/加解密/哈希校验。
  - `SyncFileScanner` 去掉 SHA-256 与 isolate 哈希扫描，只 stat 取 size/mtime；`SyncFileIndexEntry`/`SyncFileBaselineEntry` 去掉 hash 字段；`SyncFileEngine` 改为 size+mtime 判变化、明文对象按 `原路径.<mtimeMs>.<deviceId前8位>` 命名（保留 4 路并发上传）、下载仅核对大小并设置 mtime；`pullPaths` 同步简化。
  - `SyncFileVerifier` 改为只检查存在/大小，字段 `sizeMismatch/missing/extra`；同步卡结果改为「大小不符 / 缺失 / 多余」；l10n 新增明文确认与大小不符文案，删除密码/换密码/旧哈希文案，zh_Hant state 6102。
  - `SyncProvider` 移除 secretStore、密码 API、换密码；新增明文同意状态（`plaintext_consent_v1` 存 `sync_local_state`，`enableIncremental`/`bootstrapFromSnapshot` 未同意抛 `consent`）；同步卡开启/导入前弹明文风险确认（会话、附件、设置 API Key 明文存放 + OSS 私有桶/RAM/SSE-OSS 建议）。
  - 同步相关代码 grep `kenc/salt/passwordVerifier/encrypt/decrypt/sha256/digest/hash/password` 仅剩资产 `content_hash`（应用资产去重哈希，按要求保留）；`BackupEncryption` 等整包 zip 加密未动。
  - 验证：`sync` 目录 + provider/connection 测试 131 条通过、1 条 libsodium 依赖测试跳过；`dart analyze --fatal-infos lib test integration_test tool` 0 issue；`translate.py check` 0 pending / 6102。真机需清空旧 OSS 测试前缀后重新全量上传。

### 进行中

- 无。

### 下一步（现在该做的第一个动作）

1. **A3 收尾**：增量云端数据组装成整包 zip；整包 zip 作为增量初始数据导入并写基线；空库/首次全量前清点 DB/asset 体积。
2. **真机验收 A1/A2b**：按第 9 节验收要点在两台 Android 真机（及 Android ↔ Windows）走一遍；需构造/安装 APK，真机操作由用户执行 `!` 前缀 adb。
3. **Windows 验收 B**：托盘轮询、DPAPI、Windows 文件系统名称/大小写规则、跨端 zip。
4. **发布 release APK（可选）**：1.3.10.3 已本地构建并验证签名；如需发布需确认后创建 GitHub Release 上传 3 个 APK 与 SHA256SUMS，并提交工作区改动（当前仍全部未提交）。

### 关键决策与理由

| 决策 | 理由 |
|---|---|
| 扩展 S3 卡而不是新增 OSS 卡 | 现有客户端/UI/自动备份/恢复已完整，重复一套成本翻倍 |
| 配置并入记录同步 | 配置实际是 SQLite 行，文件链路无法表达；行有稳定 ID 与 updated_at |
| 快照重放走应用引擎 | `mergeBackupSnapshot` 是整会话复制，会制造副本；应用引擎只有一套冲突语义 |
| 附件以 content_hash 为身份 | `asset_rows.id` 本地生成，同图不同 ID 会撞 UNIQUE |
| 位置字段传锚点 ID | 跨设备重排后整数会指错消息 |
| 消息墓碑扩展 scope='message' | 现有墓碑只覆盖会话删除，消息删除无法传播 |
| 独立同步密码 | 换密码不锁死历史整包备份 |
| A1 先只做会话 + 最小快照 | 最小端到端纵切，先验证最难的记录同步 |
| linked 工作区排除 | 避免 hostPath 泄露与上传数据目录外内容 |
| 50 MB 上限保持 | 现有客户端无分片上传；先覆盖绝大多数文件 |
| 同步状态表运行时创建 | 与搜索/时间线索引一致，免 v10 迁移与生成器；本地状态本就不进备份 |
| 统一 S3 卡保持现有位置 | 不改备份页布局；用户离开期间按最小改动执行 |
| 流式期间整轮暂停上传 | 否则设备头水位会越过未上传的流式片段，其他设备永远不会再拉取 |
| 同步加密用独立 KELIVENC v5 | 全局 salt + 每轮派生一次，避免每文件 Argon2；与整包 v3/v4 共存 |
| Aliyun 固定 virtual-host | 真桶验证 path-style 被 `SecondLevelDomainForbidden` 拒绝 |
| 索引写固定读回比对 | OSS S3 兼容接口不支持条件写（`NotImplemented`） |
| 应用时跳过位置型会话字段 | 在锚点消息 ID 方案落地前，传整数会截断错消息 |
| 附件按 content_hash 映射 | 远端 asset id 映射到本地同 hash 行，避免 UNIQUE 冲突与重复文件 |
| 快照整库保留业务表 | A1 的 `VACUUM INTO` 是完整库；只清本地/派生/运行态行，业务配置提前可用 |
| 快照保留最新 3 份 | 与需求一致；`prune` 按 createdAt 删除旧 `.json` + 对应 `.kenc` |
| 首次合并重放快照行 | 走同一应用引擎，`writeWatermarks:false`，只有一套冲突语义 |
| `sync_config_v1` 本地优先 | 配置与凭据按设备分开；不进备份、不进记录同步 |
| `sync/meta.json` 明文存 salt/校验值 | 密码错误在拉取前失败；内容不含密码 |
| 移动端同步卡复用 S3 目的地 | 用户只填同步密码；Aliyun endpoint 自动强制 virtual-host + `oss`，凭据再写一份到安全存储 |
| 新设备快照导入走实时合并 | 复用 `SyncBootstrap`，无需重启；空库即全量导入，已有数据按 LWW |
| 同步应用后 ChatController 重载当前会话 | A1 先保证消息直接出现；`setCurrentConversationAndLoad` 会重置滚动位置 |
| 桌面端托盘期间不停止同步 | 需求要求 Windows 进程存活期间持续轮询；窗口聚焦/恢复额外补一轮 |
| 文件同步本地优先、内容寻址 | 两边都变时保留本地；对象名含明文哈希，换密钥/覆盖不互相踩；独有冲突副本/回收站恢复留待收尾 |
| 基线只在索引写成功后更新 | 避免索引写失败后下次误判为「未变」；索引写后读回校验，冲突合并重试 3 次 |
| 回收站放应用数据根目录 `recycle_bin/` | 不在任何资产根下，不会被扫描/上传；14 天后清理 |
| 孤儿对象清理保留 24 小时门槛 | 避免删掉刚上传但索引尚未写入的对象；删除记录里的 objectKey 30 天内保留 |
| 首次冲突按 mtime 新者赢，输家存 `conflict_copies/` | 不在任何资产根下，不会被扫描/上传/进 zip；两边都有数据时不会静默丢文件 |
| 关闭文件类别不删远端 | 扫描只覆盖勾选类别；基线保留非当前类别条目，重新勾选后继续比较 |
| 索引 skipped 合并而非替换 | 一台设备不扫描的类别/文件不会被另一台设备清掉跳过记录 |
| 50 MB 标记在消息附件渲染层 | `isFileSkipped` 统一把 URI 归一化为相对路径；不可用附件且被跳过时显示「文件过大，未同步」 |
| 本地变更 1 秒防抖只跑记录链路 | 避免每次消息改动都触发文件扫描；文件仍按 5 分钟轮询 |
| S3 凭据单独放安全存储 `kelivo.s3.credentials` | `S3Config.toJson` 永不写凭据；旧 preference 启动时迁移并剥离，备份/同步/导入一律 scrub |
| 迁移失败也剥离 preference 凭据并提示重输 | 宁让用户重输也不把密钥留在可移植设置或整包 zip；`s3CredentialMigrationFailed` 在 S3 设置卡显示 |
| 恢复/导入用异步 `SyncResetHooks` 等基线清完 | 恢复或导入后若杀进程重启，未 await 的 clear 可能丢；统一 await 后再返回 |
| ops 清理先写 `pruned.json` 标记再删对象 | 落后超过 30 天的设备据此识别历史缺口，用最新快照重初始化 |
| 上传器同时写本设备水位 | 快照元数据覆盖本设备已上传序号，新设备导入快照后不会重复回放已清理的旧 ops |
| 文件同步首轮延迟 10 秒只影响自动启动 | 避免启动时与记录同步/UI 抢占；显式「立即同步」立即跑文件链路 |
| 工作区占用用 `WorkspaceActivity` + 目录锁 | 终端会话/壳命令登记活跃目录；文件同步跳过 busy workspace 并记 `workspace_busy`，不误报删除 |
| 位置字段在线路上传锚点消息 ID | 会话行先 upsert 时省略位置字段，消息应用并重排后再解析锚点回写；找不到锚点保留本地值或默认值 |
| 附件按 `message_part_rows` URI 立即补拉 | 应用引擎收集 `kelivo-file://` URI，Provider 只拉缺失路径并在存在后刷新会话；失败留待 5 分钟轮询 |
| 非 loopback http endpoint 一律拒绝 | `S3Config.endpointError` 在保存、同步会话打开和 S3 客户端三层校验；loopback 仅保留给本地测试服务 |
| 移动端 S3 卡补测试连接 | 直接使用表单当前值探测读/写/列/删，不需要先保存 |
| 首轮文件尺寸预览只 stat 不哈希 | 3–4 GB 首次预览不能先读全部内容；过滤规则与扫描一致，只差哈希 |
| 文件同步取消后仍写索引/基线 | 已上传对象按内容寻址保留，下一轮跳过已完成文件实现续传；已写入索引的取消轮次不再拉取远端变更 |
| 首轮文件同步移动端持 wakelock | 仅首次（基线不存在/被重置）持锁，结束 finally 释放；平台/测试环境不可用时静默跳过 |
| 完整性验证两模式：云端 / 本地 | 云端校验索引引用对象密文+明文哈希与多余对象；本地校验 scope 内文件哈希与索引比对；统一用 哈希不符/缺失/多余 三类结果 |
| 首次启用/导入使用不可关闭阻塞进度 | 合并期间阻止页面操作，DB 事务本身也串行化聊天写入；只展示进度，不强制重启 |
| 远端索引缺失 vs 解析失败分开处理 | 缺失按远端重置重新全量推送重建；解析失败中止本轮；版本回退暂停自动文件同步并提示 |
| 文件索引回退通过 `fileSyncBlocked` 停止自动轮次 | 避免每轮重复失败；保存配置或重新启用同步时解除，用户可在提示中看到原因 |
| 换密码分代用包装 reader/writer 映射逻辑键 | 业务层继续用 `sync/...` 逻辑键；v1 保持原布局，v2 meta 带 `generation_id` 时物理键自动映射到 `sync/generations/<id>/...` |
| 换密码重写密文哈希元数据 | 重新加密后密文变化，索引 `cipher_hash` 与快照 `cipher_sha256/ciphertext_bytes` 必须同步更新后才能通过完整性验证 |
| 换密码待迁移状态落 `sync_local_state` + pending 密码进安全存储 | 中断后同新密码重试可跳过分代中已存在对象续传；指针仅在全部键验证存在后才切换 |
| 新分代会话重开而不重启进程 | provider 替换 `_session` 并更新主密码；控制器定时回调读取新 session |
| 首次上传前同时清点 DB 快照大小 | 通过 SQLite PRAGMA 页数×页大小获取，不读文件内容；与分类资产体积一起展示 |
| 整包恢复/导入后以下一次文件同步写基线 | 基线清空后 `_needsFileBaselineReset` 触发重新扫描，已恢复文件上传并重建索引/基线；测试覆盖该路径 |
| 云端整包 zip 通过临时物化 + 复用 DataSync 打包 | 先解密最新快照与文件对象到临时目录，再用 `assembleSnapshotArchive` 走现有 manifest/校验/打包管线，避免另写格式；本机缺 libsodium 时测试跳过 |
| 同步改为明文 + size+mtime（2026-12-19 覆盖旧加密方案） | 用户明确不需要隐私加密、要求速度；去掉 Argon2/AES/SHA 后客户端开销显著降低；安全性靠 OSS 私有桶、最小权限 RAM AccessKey、AccessKey 安全存储和 SSE-OSS |
| 明文风险确认只弹一次 | 本地 `sync_local_state` 记录 `plaintext_consent_v1`；未确认时 provider 拒绝开启同步/导入快照，防止绕过 UI |

### 踩过的坑

- 2026-12-17：`mergeDatabaseSnapshot` 名字像逐行合并，实际是整会话复制；差点把首次启用建在错误引擎上。教训：合并语义必须读实现，不能看名字。
- 2026-12-17：Windows 主机没有 MSVC，`flutter test` 的 native assets 会失败（sodium 和 `hook/build.dart` 都要本机 C 编译器）。测试需设 `NIX_SKIP_SODIUM_BUILD_HOOKS=1`（sodium 自带）和 `NIX_SKIP_KELIVO_NATIVE_HOOKS=1`（本仓 `hook/build.dart` 新增的测试开关；正常构建不设）。依赖 libsodium 的加密备份测试在本机跑不了，需要 MSVC 或预编译 libsodium。
- 2026-12-17：Argon2id 19 MiB / 2 轮单次约 0.3–0.5 秒。同步每轮只派生一次，测试里用固定 salt 复用密钥；不要把派生放进每文件循环。
- 2026-12-17：message version 冲突目前是两两近似（较老者保留、较新者顺延），三方以上同时冲突未做全序收敛；`truncate_index` / 摘要/记忆水位在应用时保持本地值，锚点 ID 方案尚未落地。
- 2026-12-17：快照密文对象名是 `<base>.db.kenc`，元数据是 `<base>.json`；`prune` 必须用 metadata 里的 `objectKey` 删密文，不能把 `.json` 直接替换成 `.kenc`。
- 2026-12-17：`sync/meta.json` 由第一台设备创建；并发首次启用可能互相覆盖 salt，必须保证同一后端使用同一密码。后续可加「先读后写 + 读回比对」降低竞态。
- 2026-12-18：`translate.py sync/check` 需要 `KELIVO_L10N_API_KEY`（或 `~/.config/kelivo/l10n-api-key`），否则会停在隐藏输入。按用户要求已删除 ru/ko/tr 语言包与原生资源；`check` 仅剩 zh_Hant 13 条手工翻译的 state 指纹待补。**已废弃 2026-12-18：`check` 路径不创建 Client、不需要 API key；只有 `sync`/`describe` 需要。现已补齐 state 并确认 `check` 通过。**
- 2026-12-18：`chat_send_race_test.dart` 在本机有 11 条 Windows 临时目录删除失败（另一个进程占用），与同步改动无关；其余 258 条通过。
- 2026-12-18：`SettingsProvider` 测试若不注入 `s3CredentialStore`，在无平台插件的单测环境里修改 S3 凭据会因 secure storage 不可用抛 `BackupSettingsSaveException`；涉及凭据写入/迁移的测试需注入内存 `SecureKeyValueStore`。
- 2026-12-18：`BackupActivity.anyActive` 包含当前任务自己的 `isActive` 计数；`ExternalBackupAutoProvider._run` 内部检查必须只看 `externalActive || syncActive`，否则 `runIfDue` 先 `begin()` 再进 `_run` 会自锁报 `Backup already running`。
- 2026-12-18：本机 `flutter test` 依赖 libsodium 的整包加密测试（`backup_scope_test` 等）仍因 native asset 跳过而失败；与同步/凭据改动无关。
- 2026-12-18：widget 测试里默认 `FlutterSecureStorage` 平台通道不会回调，`await settings.loaded` 会永久挂起（testWidgets 假时钟下没有回复）。`FlutterSecureKeyValueStore` 在 `Platform.environment['FLUTTER_TEST'] == 'true'` 时读返回 null、写抛错、删 no-op；需要验证凭据的测试注入内存 `SecureKeyValueStore`。`test/support/backup_page_harness.dart` 与 `test/desktop/settings_card_layout_test.dart` 已补 `SyncProvider` provider，否则 `SyncSettingsCard` 找不到 Provider。
- 2026-12-18：`backup_page_settings_navigation_test` 中两条「keeps encryption enabled」用例依赖 Argon2/sodium，在本机跳过 native asset 环境下失败（与凭据/同步改动无关）；其余备份页 widget 测试通过。

### 变更日志

- 2026-12-17：创建本计划；记录需求修订 10 处、五轮拷问决策、A0–B 里程碑。
- 2026-12-17：实现 A0 签名参数化与 A1 本地捕获基础层；28 条 sync 测试、7 条 raw S3 测试、75 条相关回归通过；未构建 APK。
- 2026-12-17：实现 SyncCrypto（KELIVENC v5）、上传器、拉取器与 S3 原始对象读写；sync 测试累计 48 条；未构建 APK。
- 2026-12-17：A0 真桶探针通过；新增 `S3Config.aliyunOss` 与 `putRawFile`；确认 virtual-host 必需、条件写不可用、流式上传可用。
- 2026-12-17：实现应用器（LWW、墓碑、碰撞重排、附件 hash 映射）与端到端引擎；双设备发送/更新/删除收敛测试通过；sync 测试累计 64 条。
- 2026-12-17：实现文件级流式加密、快照创建/下载/保留 3 份；sync 测试累计 72 条，连同 S3 相关测试共 110 条通过。
- 2026-12-17：实现首次启用快照重放合并；sync 测试累计 74 条，连同 S3 相关测试共 112 条通过。
- 2026-12-17：实现同步配置/安全凭据/调度器/SyncSession；sync 测试累计 91 条，连同 S3 相关测试共 129 条通过。
- 2026-12-18：接入 SyncProvider、移动端同步卡与前台生命周期；provider + sync 相关 93 条测试通过；gen-l10n 通过，完整翻译待 API key。
- 2026-12-18：删除 ru/ko/tr 语言包及平台原生资源，仅保留中文（简/繁）与英文；语言切换测试与 locale 相关测试已更新。
- 2026-12-19：实现新设备快照初始化（下载/合并/设水位）、同步卡导入按钮、ChatService/ChatController 外部同步刷新；95 条相关测试通过；analyze 0 issue。
- 2026-12-19：桌面端 `DesktopBackupPane` 接入同步卡；Windows 托盘/聚焦生命周期与窗口激活补跑；95 条 sync/provider 测试通过。
- 2026-12-19：实现文件级增量同步核心（索引/基线/扫描/推拉/回收站/排除规则）并接入 provider 与 5 分钟调度；101 条 sync/provider 测试通过。
- 2026-12-19：补齐回收站弹窗/恢复、索引冲突合并重试、删除记录保留对象与孤儿清理；107 条 sync/provider 测试通过。
- 2026-12-19：实现首次启用文件冲突副本（mtime 新者赢，输家存 `conflict_copies/`）；109 条 sync/provider 测试通过。
- 2026-12-19：新增文件同步类别勾选（SyncConfig.fileScope + 同步卡 4 个开关）；111 条 sync/provider 测试通过。
- 2026-12-19：补充 Windows 名称/大小写冲突纯函数测试与 50 MB 未同步消息标记；114 条 sync/provider 测试通过。
- 2026-12-19：新增本地变更 1 秒防抖上传观察器；117 条 sync/provider 测试通过。
- 2026-12-19：补齐 A2a 配置/生成历史、消息墓碑、自动基线快照、连接读写删探测、恢复暂停捕获、文件索引回退校验；128 条相关测试通过。
- 2026-12-18：S3 凭据迁入安全存储（新 `s3_credential_store.dart`、迁移/失败提示、设置与整包/同步内容 scrub）；settings 6 条 + portability 全通过。
- 2026-12-18：恢复/导入后文件基线重置（异步 `SyncResetHooks`、DataSync/Cherry/Chatbox 接入与暂停捕获、同步卡提示）。
- 2026-12-18：运行期收尾（全局互斥、文件首轮 10 秒延迟、ops 30 天清理与历史过期快照重初始化、工作区活跃目录锁）；sync/provider 相关 155 条测试通过，`dart analyze` 0 issue。
- 2026-12-18：补齐 zh_Hant l10n state 26 条；`translate.py check` 0 pending、6075 messages 通过；`flutter gen-l10n` 通过。
- 2026-12-19：实现位置型字段锚点消息 ID 上传/快照编码与应用端解析；delta_builder/applier 新测试通过。
- 2026-12-19：实现附件缺失立即下载（applier 收集 URI、file engine `pullPaths`、provider 端到端测试通过）。
- 2026-12-19：补齐 S3/OSS 卡：标题改为「S3 / OSS 兼容存储」、HTTPS 强制与提示、移动端测试连接；l10n state 6076；核心测试 178 条通过，analyze 0 issue。
- 2026-12-19：实现 A2b 首次启用引导（总量/分类体积、Wi-Fi/前台/屏幕常亮、取消）、文件同步取消续传与首轮 wakelock；l10n state 6085；核心测试 181 条通过，analyze 0 issue。
- 2026-12-19：实现首次启用/导入阻塞式进度与备份完整性验证（云端/本地两模式）；l10n state 6099；核心测试 184 条通过，analyze 0 issue。
- 2026-12-19：处理远端文件索引缺失重建与版本回退阻断提示；l10n state 6101；核心测试 185 条通过，analyze 0 issue。
- 2026-12-19：实现换同步密码分代（流式重加密、密文哈希元数据重写、指针最后切换、中断续传、UI 对话框）；l10n state 6106；核心测试 187 条通过，analyze 0 issue。
- 2026-12-19：首次上传对话框增加 DB 快照体积清点；恢复后基线重建测试补齐；l10n state 6107；核心测试 187 条通过，analyze 0 issue。
- 2026-12-19：实现增量云端数据组装整包 zip 服务与测试（本机因缺 libsodium 跳过）；核心测试 187 条通过，analyze 0 issue。
- 2026-12-19：构建并验证 release APK 1.3.10.3（build 96，versionCode 2096，release 签名）；未上传、未提交。
- 2026-12-19：修复同步捕获触发器使 gen_ui 启动校验失败的问题；新增回归测试；重新构建 1.3.10.4（build 97，versionCode 2097）；未上传、未提交。
- 2026-12-19：修复 sync_config_v1 偏好二次编码并自动修复旧行；移除仅 Wi-Fi 上传限制；重新构建 1.3.10.5（build 98，versionCode 2098）；未上传、未提交。
- 2026-12-19：将 Argon2 派生与快照加密/哈希移到后台 isolate，并延后首次自动基线快照；重新构建 1.3.10.6（build 99，versionCode 2099）；未上传、未提交。
- 2026-12-19：文件扫描哈希、大文件加密哈希与快照 VACUUM 移出 UI 主线程/主连接；重新构建 1.3.10.7（build 100，versionCode 2100）；未上传、未提交。
- 2026-12-19：文件上传 4 路并发、S3 HTTP 连接复用、快照 gzip 压缩；重新构建 1.3.10.8（build 101，versionCode 2101）；未上传、未提交。
- 2026-12-19：同步链路改为明文（移除同步加密/密码/换密码/分代），文件同步去掉哈希改为 size+mtime，对象名改为 `路径.mtimeMs.设备前8位`，验证改为缺失/多余/大小不符，新增明文风险确认；l10n state 6102；sync/provider 相关 155 条测试通过；重新构建 1.3.10.9（build 102，versionCode 2102）；未上传、未提交。