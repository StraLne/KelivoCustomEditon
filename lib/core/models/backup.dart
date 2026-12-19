import 'dart:convert';

import 'backup_scope.dart';
export 'backup_scope.dart';

class BackupSettingsSaveException implements Exception {
  const BackupSettingsSaveException([this.reason]);

  /// Machine-readable reason for UI-specific guidance, e.g. `s3_https_required`.
  final String? reason;
}

enum RestoreMode {
  overwrite, // 覆盖所选内容，保留未选内容
  merge, // 增量合并：智能去重
}

Map<String, dynamic>? _decodeBackupPreference(
  Object? stored,
  void Function(String?)? onInvalidField,
) {
  if (stored == null) return null;
  if (stored is String) {
    try {
      final json = jsonDecode(stored);
      if (json is Map<String, dynamic>) return json;
    } on FormatException {
      // The decoder's exception may contain the stored credentials.
    }
  }
  onInvalidField?.call(null);
  return null;
}

class _BackupConfigFields {
  const _BackupConfigFields(this.json, this.onInvalidField);

  final Map<String, dynamic> json;
  final void Function(String)? onInvalidField;

  T? read<T>(String name) {
    final value = json[name];
    if (value is T) return value;
    if (json.containsKey(name)) onInvalidField?.call(name);
    return null;
  }

  String trimmed(String name, [String fallback = '']) {
    final value = read<String>(name)?.trim();
    return value == null || value.isEmpty ? fallback : value;
  }

  BackupScope get scope {
    final flags = read<Map<String, dynamic>>('scope');
    if (flags == null) return const BackupScope();
    final valid = <String, bool>{};
    for (final category in BackupCategory.values) {
      final name = category.name;
      final enabled = flags[name];
      if (enabled is bool) {
        valid[name] = enabled;
      } else if (flags.containsKey(name)) {
        onInvalidField?.call('scope.$name');
      }
    }
    return BackupScope.fromJson(valid);
  }
}

class WebDavConfig {
  final String url;
  final String username;
  final String password;
  final String path;
  final String userAgent;
  final BackupScope scope;

  const WebDavConfig({
    this.url = '',
    this.username = '',
    this.password = '',
    this.path = 'kelivo_backups',
    this.userAgent = '',
    this.scope = const BackupScope(),
  });

  WebDavConfig copyWith({
    String? url,
    String? username,
    String? password,
    String? path,
    String? userAgent,
    BackupScope? scope,
  }) {
    return WebDavConfig(
      url: url ?? this.url,
      username: username ?? this.username,
      password: password ?? this.password,
      path: path ?? this.path,
      userAgent: userAgent ?? this.userAgent,
      scope: scope ?? this.scope,
    );
  }

  Map<String, dynamic> toJson() => {
    'url': url,
    'username': username,
    'password': password,
    'path': path,
    'userAgent': userAgent,
    'scope': scope.toJson(),
  };

  static WebDavConfig fromJson(
    Map<String, dynamic> json, {
    void Function(String)? onInvalidField,
  }) {
    final fields = _BackupConfigFields(json, onInvalidField);
    return WebDavConfig(
      url: fields.trimmed('url'),
      username: fields.trimmed('username'),
      password: fields.read<String>('password') ?? '',
      path: fields.trimmed('path', const WebDavConfig().path),
      userAgent: fields.read<String>('userAgent') ?? '',
      scope: fields.scope,
    );
  }

  static WebDavConfig fromPreference(
    Object? stored, {
    void Function(String?)? onInvalidField,
  }) {
    final json = _decodeBackupPreference(stored, onInvalidField);
    return json == null
        ? const WebDavConfig()
        : fromJson(json, onInvalidField: onInvalidField);
  }

  String toJsonString() => jsonEncode(toJson());
}

class S3Config {
  final String
  endpoint; // e.g. https://s3.amazonaws.com or https://<accountid>.r2.cloudflarestorage.com
  final String
  region; // e.g. us-east-1 / auto (for some S3-compatible providers)
  final String bucket;
  final String accessKeyId;
  final String secretAccessKey;
  final String sessionToken; // optional
  final String prefix; // object key prefix/folder
  final bool
  pathStyle; // safer for custom endpoints (no bucket subdomain TLS mismatch)
  final String userAgent;
  final String signingService; // AWS SigV4 service name: 's3' or 'oss'.
  final BackupScope scope;

  const S3Config({
    this.endpoint = '',
    this.region = 'us-east-1',
    this.bucket = '',
    this.accessKeyId = '',
    this.secretAccessKey = '',
    this.sessionToken = '',
    this.prefix = 'kelivo_backups',
    this.pathStyle = true,
    this.userAgent = '',
    this.signingService = 's3',
    this.scope = const BackupScope(),
  });

  /// Aliyun OSS rejects path-style access with `SecondLevelDomainForbidden`;
  /// its S3-compatible endpoint requires virtual-host addressing.
  factory S3Config.aliyunOss({
    required String endpoint,
    required String region,
    required String bucket,
    required String accessKeyId,
    required String secretAccessKey,
    String sessionToken = '',
    String prefix = 'kelivo_backups',
  }) {
    return S3Config(
      endpoint: endpoint,
      region: region,
      bucket: bucket,
      accessKeyId: accessKeyId,
      secretAccessKey: secretAccessKey,
      sessionToken: sessionToken,
      prefix: prefix,
      pathStyle: false,
      signingService: 'oss',
    );
  }

  S3Config copyWith({
    String? endpoint,
    String? region,
    String? bucket,
    String? accessKeyId,
    String? secretAccessKey,
    String? sessionToken,
    String? prefix,
    bool? pathStyle,
    String? userAgent,
    String? signingService,
    BackupScope? scope,
  }) {
    return S3Config(
      endpoint: endpoint ?? this.endpoint,
      region: region ?? this.region,
      bucket: bucket ?? this.bucket,
      accessKeyId: accessKeyId ?? this.accessKeyId,
      secretAccessKey: secretAccessKey ?? this.secretAccessKey,
      sessionToken: sessionToken ?? this.sessionToken,
      prefix: prefix ?? this.prefix,
      pathStyle: pathStyle ?? this.pathStyle,
      userAgent: userAgent ?? this.userAgent,
      signingService: signingService ?? this.signingService,
      scope: scope ?? this.scope,
    );
  }

  /// Non-secret destination settings only. Access credentials live in secure
  /// storage and never enter preference_rows, backups, or sync objects.
  Map<String, dynamic> toJson() => {
    'endpoint': endpoint,
    'region': region,
    'bucket': bucket,
    'prefix': prefix,
    'pathStyle': pathStyle,
    'userAgent': userAgent,
    'signingService': signingService,
    'scope': scope.toJson(),
  };

  /// Removes credential fields from a legacy stored `s3_config_v1` value.
  static Object? scrubStoredCredentials(Object? stored) {
    if (stored is! String || stored.isEmpty) return stored;
    final Object? decoded;
    try {
      decoded = jsonDecode(stored);
    } on FormatException {
      return stored;
    }
    if (decoded is! Map) return stored;
    if (!_credentialKeys.any(decoded.containsKey)) return stored;
    final cleaned = Map<String, dynamic>.from(decoded);
    for (final key in _credentialKeys) {
      cleaned.remove(key);
    }
    return jsonEncode(cleaned);
  }

  /// Reads legacy credentials from a stored `s3_config_v1` value, if present.
  static ({String accessKeyId, String secretAccessKey, String sessionToken})?
  storedCredentialsFrom(Object? stored) {
    if (stored is! String || stored.isEmpty) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(stored);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final accessKeyId = decoded['accessKeyId'];
    final secretAccessKey = decoded['secretAccessKey'];
    final sessionToken = decoded['sessionToken'];
    final hasAccessKeyId = accessKeyId is String && accessKeyId.isNotEmpty;
    final hasSecret = secretAccessKey is String && secretAccessKey.isNotEmpty;
    final hasToken = sessionToken is String && sessionToken.isNotEmpty;
    if (!hasAccessKeyId && !hasSecret && !hasToken) return null;
    return (
      accessKeyId: accessKeyId is String ? accessKeyId.trim() : '',
      secretAccessKey: secretAccessKey is String ? secretAccessKey : '',
      sessionToken: sessionToken is String ? sessionToken : '',
    );
  }

  static const _credentialKeys = <String>[
    'accessKeyId',
    'secretAccessKey',
    'sessionToken',
  ];

  /// Returns null when [endpoint] is empty/HTTPS, `invalid_endpoint` when it
  /// cannot be parsed, or `https_required` for plain HTTP non-loopback
  /// endpoints. Loopback HTTP stays usable for local test servers.
  static String? endpointError(String endpoint) {
    final trimmed = endpoint.trim();
    if (trimmed.isEmpty) return null;
    final normalized = trimmed.contains('://') ? trimmed : 'https://$trimmed';
    final uri = Uri.tryParse(normalized);
    if (uri == null || uri.host.isEmpty) return 'invalid_endpoint';
    if (uri.scheme == 'https') return null;
    if (uri.scheme == 'http') {
      final host = uri.host.toLowerCase();
      if (host == 'localhost' || host == '127.0.0.1' || host == '::1') {
        return null;
      }
    }
    return 'https_required';
  }

  static S3Config fromJson(
    Map<String, dynamic> json, {
    void Function(String)? onInvalidField,
  }) {
    final fields = _BackupConfigFields(json, onInvalidField);
    return S3Config(
      endpoint: fields.trimmed('endpoint'),
      region: fields.trimmed('region', const S3Config().region),
      bucket: fields.trimmed('bucket'),
      prefix: fields.trimmed('prefix', const S3Config().prefix),
      pathStyle: fields.read<bool>('pathStyle') ?? const S3Config().pathStyle,
      userAgent: fields.read<String>('userAgent') ?? '',
      signingService: fields.trimmed(
        'signingService',
        const S3Config().signingService,
      ),
      scope: fields.scope,
    );
  }

  static S3Config fromPreference(
    Object? stored, {
    void Function(String?)? onInvalidField,
  }) {
    final json = _decodeBackupPreference(stored, onInvalidField);
    return json == null
        ? const S3Config()
        : fromJson(json, onInvalidField: onInvalidField);
  }

  String toJsonString() => jsonEncode(toJson());
}

class BackupFileItem {
  final Uri href; // absolute
  final String displayName;
  final int size;
  final DateTime? lastModified;
  const BackupFileItem({
    required this.href,
    required this.displayName,
    required this.size,
    required this.lastModified,
  });
}
