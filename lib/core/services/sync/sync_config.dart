import 'dart:convert';

import 'package:drift/drift.dart';

import '../../models/backup.dart';

enum SyncMode {
  wholeZip('zip'),
  incremental('incremental');

  const SyncMode(this.storageValue);

  final String storageValue;

  static SyncMode fromStorage(Object? value) =>
      value == incremental.storageValue ? incremental : wholeZip;
}

final class SyncConfig {
  const SyncConfig({
    this.endpoint = '',
    this.region = 'cn-chengdu',
    this.bucket = '',
    this.prefix = 'kelivo_backups',
    this.pathStyle = false,
    this.signingService = 'oss',
    this.mode = SyncMode.wholeZip,
    this.enabled = false,
    this.fileScope = const BackupScope(),
  });

  final String endpoint;
  final String region;
  final String bucket;
  final String prefix;
  final bool pathStyle;
  final String signingService;
  final SyncMode mode;
  final bool enabled;
  final BackupScope fileScope;

  bool get hasDestination =>
      endpoint.trim().isNotEmpty && bucket.trim().isNotEmpty;

  SyncConfig copyWith({
    String? endpoint,
    String? region,
    String? bucket,
    String? prefix,
    bool? pathStyle,
    String? signingService,
    SyncMode? mode,
    bool? enabled,
    BackupScope? fileScope,
  }) {
    return SyncConfig(
      endpoint: endpoint ?? this.endpoint,
      region: region ?? this.region,
      bucket: bucket ?? this.bucket,
      prefix: prefix ?? this.prefix,
      pathStyle: pathStyle ?? this.pathStyle,
      signingService: signingService ?? this.signingService,
      mode: mode ?? this.mode,
      enabled: enabled ?? this.enabled,
      fileScope: fileScope ?? this.fileScope,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'endpoint': endpoint,
    'region': region,
    'bucket': bucket,
    'prefix': prefix,
    'path_style': pathStyle,
    'signing_service': signingService,
    'mode': mode.storageValue,
    'enabled': enabled,
    'file_scope': fileScope.toJson(),
  };

  static BackupScope _parseFileScope(Object? raw) {
    if (raw is! Map) return const BackupScope();
    try {
      return BackupScope.fromJson(raw);
    } on FormatException {
      return const BackupScope();
    }
  }

  static SyncConfig fromJson(Object? raw) {
    if (raw is! Map) return const SyncConfig();
    final endpoint = raw['endpoint'];
    final region = raw['region'];
    final bucket = raw['bucket'];
    final prefix = raw['prefix'];
    final pathStyle = raw['path_style'];
    final signingService = raw['signing_service'];
    final mode = raw['mode'];
    final enabled = raw['enabled'];
    final fileScope = raw['file_scope'];
    return SyncConfig(
      endpoint: endpoint is String ? endpoint : '',
      region: region is String ? region : 'cn-chengdu',
      bucket: bucket is String ? bucket : '',
      prefix: prefix is String ? prefix : 'kelivo_backups',
      pathStyle: pathStyle is bool ? pathStyle : false,
      signingService: signingService is String && signingService.isNotEmpty
          ? signingService
          : 'oss',
      mode: SyncMode.fromStorage(mode),
      enabled: enabled is bool ? enabled : false,
      fileScope: _parseFileScope(fileScope),
    );
  }
}

final class SyncConfigStore {
  SyncConfigStore._();

  static const key = 'sync_config_v1';

  static Future<SyncConfig> load(GeneratedDatabase db) async {
    final rows = await db
        .customSelect(
          'SELECT value FROM preference_rows WHERE key = ? LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>(key)],
        )
        .get();
    if (rows.isEmpty) return const SyncConfig();
    try {
      final first = jsonDecode(rows.single.read<String>('value'));
      final decoded = first is String ? jsonDecode(first) : first;
      return SyncConfig.fromJson(decoded);
    } on FormatException {
      return const SyncConfig();
    }
  }

  static Future<void> save(GeneratedDatabase db, SyncConfig config) async {
    // preference_rows values are JSON-encoded scalars; keep the config JSON as
    // a string scalar so BusinessRepository.preferenceSnapshot can decode it.
    final encoded = jsonEncode(config.toJson());
    await db.customStatement(
      'INSERT INTO preference_rows (key, value, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value, '
      'updated_at = excluded.updated_at;',
      <Object?>[
        key,
        jsonEncode(encoded),
        DateTime.now().toUtc().microsecondsSinceEpoch,
      ],
    );
  }
}
