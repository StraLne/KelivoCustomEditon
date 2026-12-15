<div align="center">

<img src="assets/app_icon.png" alt="Kelivo" width="112" />

# Kelivo Custom Edition

基于开源 **Kelivo 1.3.10** 源码的社区分支，增加了 Android 设备本地工具。

[下载](https://github.com/StraLne/KelivoCustomEditon/releases) · [上游项目](https://github.com/Chevey339/kelivo)

[English](README.md) · **简体中文**

</div>

## 关于本仓库

本仓库以 **Kelivo 1.3.10** 的源码为基础。Kelivo 是一个使用 Flutter 构建的开源跨平台 LLM 客户端。本分支保留上游的架构与完整功能，并在此基础上做了下列改动。

本分支独立维护，与上游项目**没有隶属或背书关系**。完整的上游文档——供应商、工作区、MCP、记忆、世界书、联网搜索、语音、备份等——请参阅[上游 README](https://github.com/Chevey339/kelivo#readme)。

## 本分支的改动

### 日历与闹钟工具

在助手的 **本地工具** 页面中按助手开启。仅在 Android 上提供，其他平台不显示。

- **修改日历**（`calendar_modify`）
  - 修改或删除本设备上的日历日程。
  - 修改重复日程中的单次事件时会拆分系列，只改动该次事件；无法安全拆分的重复规则会被拒绝并给出说明。
  - 每次调用都需要用户确认，并需要日历权限。
- **设置闹钟**（`alarm_set`）
  - 通过系统时钟应用设置一次性或每周重复的闹钟。
  - 每次调用都需要用户确认。
- **创建日程**现在优先使用手机本地日历，这样它创建的日程仍可被 `calendar_modify` 修改。

### 短信、文件与已安装应用工具

在助手的 **本地工具** 页面中，可以为每个助手单独开启以下三个设备工具。它们仅在 Android 上提供，其他平台不显示。

- **短信**（`sms`）
  - 读取收件箱，可按发件号码或正文关键词过滤，并限制返回条数。
  - 向最多 10 个收件人发送短信；长文本会自动拆分为多段短信。
  - 需要 `READ_SMS` 和 `SEND_SMS` 权限。每次调用都需要用户确认；权限被拒绝（包括 Android 13+ 的受限设置）时会给出前往系统设置的入口。
- **文件管理**（`files`）
  - 在共享存储中列出、读取、写入、创建目录、复制、移动和删除文件。
  - 文本读写上限为 1 MB，并校验 UTF-8 编码。
  - 拒绝路径穿越；禁止访问 `Android/data` 和 `Android/obb`；拒绝删除共享存储根目录或 `Android` 目录。
  - 需要“所有文件访问”权限。每次调用都需要用户确认。
- **已安装应用**（`installed_apps`）
  - 列出已安装应用，返回包名、应用名、版本名、版本号和是否为系统应用。
  - 支持关键词过滤、结果数量限制，以及排除系统应用。
  - 只读工具，不需要确认。

### 工具界面、权限与渲染

- 在助手设置和对话工具面板中增加这些工具的条目、图标和本地化名称。
- 开启工具时按需请求权限；权限被拒绝时引导用户前往系统设置。
- 日历修改、闹钟、短信和文件操作需要审批；已安装应用列表为只读。
- 聊天中的工具调用卡片会显示新工具对应的图标和名称。

### 本地化

- 为英语、简体中文、繁体中文、韩语、俄语和土耳其语补充文案与描述。

### 其他改动

- 移除应用内赞助页面和桌面端赞助弹窗。
- 启用 Gradle 构建缓存，构建产物不再提交进源码仓库。
- 为本地工具注册表、闹钟请求模型、日历重复规则编辑、短信参数解析和文件工具补充单元测试。

## 下载

Android APK 发布在本仓库的 [Releases](https://github.com/StraLne/KelivoCustomEditon/releases) 页面，按 ABI 拆分（`arm64-v8a`、`armeabi-v7a`、`x86_64`）。Release 包使用项目 release key 签名，新版本可以直接覆盖安装。

## 从源码构建

环境要求与上游一致：Flutter 3.47.6 或更高版本、目标平台工具链，以及 Android 构建所需的 Android SDK。

```bash
git clone https://github.com/StraLne/KelivoCustomEditon.git
cd KelivoCustomEditon
flutter pub get
flutter run
```

构建 Release APK：

```bash
flutter build apk --release --split-per-abi
```

包版本遵循 Dart 的三段式 semver。四段式显示版本（例如 `1.3.10.1`）通过命令行传入：

```bash
flutter build apk --release --split-per-abi --build-name=1.3.10.1 --build-number=95
```

## 上游与许可证

Kelivo 由 [Chevey339](https://github.com/Chevey339) 及贡献者创建。本分支沿用上游许可证：**GNU Affero General Public License v3.0**，详见 [LICENSE](LICENSE)。上游源码：<https://github.com/Chevey339/kelivo>。