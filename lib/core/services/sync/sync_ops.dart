import 'dart:convert';

import 'sync_delta_builder.dart';

/// One plaintext JSON batch of record operations.
final class SyncOpsFile {
  SyncOpsFile({
    required this.deviceId,
    required this.startSeq,
    required this.endSeq,
    required this.dbSchemaVersion,
    required this.appVersion,
    required this.records,
    this.formatVersion = currentFormatVersion,
  });

  static const currentFormatVersion = 1;

  final int formatVersion;
  final String deviceId;
  final int startSeq;
  final int endSeq;
  final int dbSchemaVersion;
  final String appVersion;
  final List<SyncDeltaRecord> records;

  Map<String, Object?> toJson() => <String, Object?>{
    'format_version': formatVersion,
    'device_id': deviceId,
    'start_seq': startSeq,
    'end_seq': endSeq,
    'db_schema_version': dbSchemaVersion,
    'app_version': appVersion,
    'records': <Object?>[for (final record in records) _recordToJson(record)],
  };

  static SyncOpsFile fromJson(Map<String, Object?> json) {
    final formatVersion = _requireInt(json, 'format_version');
    if (formatVersion > currentFormatVersion) {
      throw const FormatException('sync_ops_format_version');
    }
    final rawRecords = json['records'];
    if (rawRecords is! List) {
      throw const FormatException('sync_ops_records');
    }
    return SyncOpsFile(
      formatVersion: formatVersion,
      deviceId: _requireString(json, 'device_id'),
      startSeq: _requireInt(json, 'start_seq'),
      endSeq: _requireInt(json, 'end_seq'),
      dbSchemaVersion: _requireInt(json, 'db_schema_version'),
      appVersion: _requireString(json, 'app_version'),
      records: <SyncDeltaRecord>[
        for (final raw in rawRecords) _recordFromJson(raw),
      ],
    );
  }
}

/// Plaintext per-device header under `sync/devices/`.
final class SyncDeviceHeader {
  SyncDeviceHeader({
    required this.deviceId,
    required this.platform,
    required this.maxSeq,
    required this.updatedAt,
    required this.appVersion,
    required this.dbSchemaVersion,
    this.syncFormatVersion = currentFormatVersion,
  });

  static const currentFormatVersion = 1;

  final String deviceId;
  final String platform;
  final int maxSeq;
  final DateTime updatedAt;
  final String appVersion;
  final int dbSchemaVersion;
  final int syncFormatVersion;

  Map<String, Object?> toJson() => <String, Object?>{
    'sync_format_version': syncFormatVersion,
    'device_id': deviceId,
    'platform': platform,
    'max_seq': maxSeq,
    'updated_at': updatedAt.toUtc().toIso8601String(),
    'app_version': appVersion,
    'db_schema_version': dbSchemaVersion,
  };

  static SyncDeviceHeader fromJson(Map<String, Object?> json) {
    final formatVersion = _requireInt(json, 'sync_format_version');
    if (formatVersion > currentFormatVersion) {
      throw const FormatException('sync_device_header_format_version');
    }
    final updatedAt = DateTime.tryParse(_requireString(json, 'updated_at'));
    if (updatedAt == null) {
      throw const FormatException('sync_device_header_updated_at');
    }
    return SyncDeviceHeader(
      syncFormatVersion: formatVersion,
      deviceId: _requireString(json, 'device_id'),
      platform: _requireString(json, 'platform'),
      maxSeq: _requireInt(json, 'max_seq'),
      updatedAt: updatedAt.toUtc(),
      appVersion: _requireString(json, 'app_version'),
      dbSchemaVersion: _requireInt(json, 'db_schema_version'),
    );
  }
}

final class SyncOpsCodec {
  SyncOpsCodec._();

  static List<int> encode(SyncOpsFile file) {
    return utf8.encode(jsonEncode(file.toJson()));
  }

  static SyncOpsFile decode(List<int> bytes) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const FormatException('sync_ops_json');
    }
    if (decoded is! Map) {
      throw const FormatException('sync_ops_json');
    }
    return SyncOpsFile.fromJson(Map<String, Object?>.from(decoded));
  }
}

final class SyncOpsBatcher {
  SyncOpsBatcher._();

  /// Splits records into batches under both a record and an encoded-size cap.
  /// A single oversized record still gets its own batch.
  static List<List<SyncDeltaRecord>> split(
    List<SyncDeltaRecord> records, {
    required int maxRecords,
    required int maxBytes,
  }) {
    if (maxRecords <= 0) {
      throw ArgumentError.value(maxRecords, 'maxRecords');
    }
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }

    final batches = <List<SyncDeltaRecord>>[];
    var current = <SyncDeltaRecord>[];
    var currentBytes = 0;
    for (final record in records) {
      final bytes = utf8.encode(jsonEncode(_recordToJson(record))).length;
      final wouldExceedCount = current.length >= maxRecords;
      final wouldExceedBytes =
          current.isNotEmpty && currentBytes + bytes > maxBytes;
      if (wouldExceedCount || wouldExceedBytes) {
        batches.add(current);
        current = <SyncDeltaRecord>[];
        currentBytes = 0;
      }
      current.add(record);
      currentBytes += bytes;
    }
    if (current.isNotEmpty) batches.add(current);
    return batches;
  }
}

Map<String, Object?> _recordToJson(SyncDeltaRecord record) {
  return <String, Object?>{
    'seq': record.seq,
    'table': record.tableName,
    'row_key': jsonDecode(record.rowKey),
    'op': record.op,
    'changed_at': record.changedAt,
    'row': record.row,
  };
}

SyncDeltaRecord _recordFromJson(Object? raw) {
  if (raw is! Map) {
    throw const FormatException('sync_ops_record');
  }
  final json = Map<String, Object?>.from(raw);
  final key = json['row_key'];
  final op = json['op'];
  if (key is! List || op is! String) {
    throw const FormatException('sync_ops_record');
  }
  if (op != 'insert' && op != 'update' && op != 'delete') {
    throw const FormatException('sync_ops_record_op');
  }
  final rawRow = json['row'];
  final row = switch (rawRow) {
    null => null,
    Map() => Map<String, Object?>.from(rawRow),
    _ => throw const FormatException('sync_ops_record_row'),
  };
  return SyncDeltaRecord(
    seq: _requireInt(json, 'seq'),
    tableName: _requireString(json, 'table'),
    rowKey: jsonEncode(key),
    op: op,
    changedAt: _requireInt(json, 'changed_at'),
    row: row,
  );
}

int _requireInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int) throw FormatException('sync_ops_field:$key');
  return value;
}

String _requireString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('sync_ops_field:$key');
  }
  return value;
}
