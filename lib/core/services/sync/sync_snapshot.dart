import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:drift/drift.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../../database/app_database.dart';
import '../../database/message_search_index.dart';
import '../../database/message_timeline_index.dart';
import 'sync_capture.dart';
import 'sync_object_reader.dart';
import 'sync_object_writer.dart';
import 'sync_watermarks.dart';

final class SyncSnapshotException implements Exception {
  const SyncSnapshotException(this.reason);

  final String reason;

  @override
  String toString() => 'sync_snapshot_failed:$reason';
}

final class SyncSnapshotMetadata {
  const SyncSnapshotMetadata({
    required this.deviceId,
    required this.createdAt,
    required this.platform,
    required this.appVersion,
    required this.dbSchemaVersion,
    required this.watermarks,
    required this.objectKey,
    required this.plaintextBytes,
    required this.objectBytes,
    this.compressed = false,
    this.formatVersion = currentFormatVersion,
  });

  static const currentFormatVersion = 1;

  final int formatVersion;
  final String deviceId;
  final DateTime createdAt;
  final String platform;
  final String appVersion;
  final int dbSchemaVersion;
  final Map<String, int> watermarks;
  final String objectKey;
  final int plaintextBytes;
  final int objectBytes;
  final bool compressed;

  Map<String, Object?> toJson() => <String, Object?>{
    'format_version': formatVersion,
    'device_id': deviceId,
    'created_at': createdAt.toUtc().toIso8601String(),
    'platform': platform,
    'app_version': appVersion,
    'db_schema_version': dbSchemaVersion,
    'watermarks': watermarks,
    'object_key': objectKey,
    'plaintext_bytes': plaintextBytes,
    'object_bytes': objectBytes,
    'compressed': compressed,
  };

  static SyncSnapshotMetadata fromJson(Map<String, Object?> json) {
    final formatVersion = _requireInt(json, 'format_version');
    if (formatVersion != currentFormatVersion) {
      throw const FormatException('snapshot_format_version');
    }
    final rawWatermarks = json['watermarks'];
    if (rawWatermarks is! Map) {
      throw const FormatException('snapshot_watermarks');
    }
    final watermarks = <String, int>{};
    for (final entry in rawWatermarks.entries) {
      final value = entry.value;
      if (value is! int) {
        throw const FormatException('snapshot_watermarks');
      }
      watermarks[entry.key.toString()] = value;
    }
    final createdAt = DateTime.tryParse(_requireString(json, 'created_at'));
    if (createdAt == null) {
      throw const FormatException('snapshot_created_at');
    }
    final objectKey = _requireString(json, 'object_key');
    if (!objectKey.startsWith('sync/snapshots/') ||
        !objectKey.endsWith('.db')) {
      throw const FormatException('snapshot_object_key');
    }
    return SyncSnapshotMetadata(
      formatVersion: formatVersion,
      deviceId: _requireString(json, 'device_id'),
      createdAt: createdAt.toUtc(),
      platform: _requireString(json, 'platform'),
      appVersion: _requireString(json, 'app_version'),
      dbSchemaVersion: _requireInt(json, 'db_schema_version'),
      watermarks: Map<String, int>.unmodifiable(watermarks),
      objectKey: objectKey,
      plaintextBytes: _requireInt(json, 'plaintext_bytes'),
      objectBytes: _requireInt(json, 'object_bytes'),
      compressed: json['compressed'] == true,
    );
  }
}

final class SyncSnapshotDownload {
  const SyncSnapshotDownload({
    required this.metadata,
    required this.databaseFile,
  });

  final SyncSnapshotMetadata metadata;
  final File databaseFile;
}

/// Creates and fetches plaintext whole-database baseline snapshots.
final class SyncSnapshot {
  SyncSnapshot._();

  static Future<SyncSnapshotMetadata> createAndUpload({
    required GeneratedDatabase db,
    required SyncObjectWriter writer,
    required String deviceId,
    required String platform,
    required String appVersion,
    required int dbSchemaVersion,
    required Directory workDirectory,
    DateTime? now,
  }) async {
    await workDirectory.create(recursive: true);
    final createdAt = (now ?? DateTime.now()).toUtc();
    final base = 'snapshot-${createdAt.microsecondsSinceEpoch}-$deviceId';
    final dbFile = File('${workDirectory.path}/$base.db');
    final compressedFile = File('${dbFile.path}.gz');

    try {
      await _vacuumInto(db, dbFile);

      final snapshotDb = AppDatabase.open(file: dbFile);
      try {
        await snapshotDb.customSelect('SELECT 1;').getSingle();
        await SyncCapture.discard(snapshotDb);
        for (final sql in <String>[
          ...MessageTimelineIndex.discardStatements,
          ...MessageSearchIndex.discardStatements,
        ]) {
          await snapshotDb.customStatement(sql);
        }
        for (final table in const <String>[
          'usage_event_rows',
          'usage_day_rows',
          'asset_gc_rows',
          'gc_audit_rows',
          'asset_reference_dirty_rows',
          'generation_run_rows',
        ]) {
          await snapshotDb.customStatement('DELETE FROM $table;');
        }
        await snapshotDb.customStatement('PRAGMA wal_checkpoint(TRUNCATE);');
      } finally {
        await snapshotDb.close();
      }
      for (final suffix in const <String>['-wal', '-shm', '-journal']) {
        final sidecar = File('${dbFile.path}$suffix');
        if (await sidecar.exists()) await sidecar.delete();
      }

      final originalBytes = await dbFile.length();
      await _compressFile(dbFile, compressedFile);
      final useCompressed = await compressedFile.length() < originalBytes;
      final payloadFile = useCompressed ? compressedFile : dbFile;
      final metadata = SyncSnapshotMetadata(
        deviceId: deviceId,
        createdAt: createdAt,
        platform: platform,
        appVersion: appVersion,
        dbSchemaVersion: dbSchemaVersion,
        watermarks: await SyncWatermarks.readAll(db),
        objectKey: 'sync/snapshots/$base.db',
        plaintextBytes: originalBytes,
        objectBytes: await payloadFile.length(),
        compressed: useCompressed,
      );

      await writer.putFile(metadata.objectKey, payloadFile);
      await writer.put(
        'sync/snapshots/$base.json',
        utf8.encode(jsonEncode(metadata.toJson())),
      );
      return metadata;
    } finally {
      if (await dbFile.exists()) await dbFile.delete();
      if (await compressedFile.exists()) await compressedFile.delete();
    }
  }

  /// Whether the latest remote snapshot is under 24 hours old and covers
  /// [watermarks].
  static Future<bool> isFresh({
    required SyncObjectReader reader,
    required Map<String, int> watermarks,
    DateTime? now,
  }) async {
    final objects = await reader.list('sync/snapshots/');
    SyncSnapshotMetadata? latest;
    for (final object in objects.where(
      (object) => object.key.endsWith('.json'),
    )) {
      final bytes = await reader.get(object.key);
      if (bytes == null) continue;
      try {
        final metadata = SyncSnapshotMetadata.fromJson(_decodeJson(bytes));
        if (latest == null || metadata.createdAt.isAfter(latest.createdAt)) {
          latest = metadata;
        }
      } on FormatException {
        continue;
      }
    }
    if (latest == null) return false;
    final nowUtc = (now ?? DateTime.now()).toUtc();
    if (nowUtc.difference(latest.createdAt) >= const Duration(hours: 24)) {
      return false;
    }
    for (final entry in watermarks.entries) {
      if ((latest.watermarks[entry.key] ?? 0) < entry.value) return false;
    }
    return true;
  }

  static Future<SyncSnapshotDownload> downloadLatest({
    required SyncObjectReader reader,
    required Directory workDirectory,
    required int localSchemaVersion,
  }) async {
    await workDirectory.create(recursive: true);
    final objects = await reader.list('sync/snapshots/');

    SyncSnapshotMetadata? latest;
    for (final object in objects.where(
      (object) => object.key.endsWith('.json'),
    )) {
      final bytes = await reader.get(object.key);
      if (bytes == null) continue;
      final SyncSnapshotMetadata metadata;
      try {
        metadata = SyncSnapshotMetadata.fromJson(_decodeJson(bytes));
      } on FormatException {
        continue;
      }
      if (latest == null || metadata.createdAt.isAfter(latest.createdAt)) {
        latest = metadata;
      }
    }
    if (latest == null) {
      throw const SyncSnapshotException('no_snapshot');
    }
    if (latest.dbSchemaVersion != localSchemaVersion) {
      throw const SyncSnapshotException('schema');
    }

    final downloadedFile = File('${workDirectory.path}/snapshot-download.bin');
    final databaseFile = File('${workDirectory.path}/snapshot-download.db');
    try {
      try {
        await reader.getFile(latest.objectKey, downloadedFile);
      } catch (_) {
        throw const SyncSnapshotException('download');
      }
      if (await downloadedFile.length() != latest.objectBytes) {
        throw const SyncSnapshotException('size');
      }
      try {
        if (latest.compressed) {
          await _decompressFile(downloadedFile, databaseFile);
        } else {
          await downloadedFile.copy(databaseFile.path);
        }
      } catch (_) {
        throw const SyncSnapshotException('decompress');
      }
      try {
        final snapshotDb = AppDatabase.open(file: databaseFile);
        try {
          await snapshotDb.customSelect('SELECT 1;').getSingle();
        } finally {
          await snapshotDb.close();
        }
      } catch (_) {
        throw const SyncSnapshotException('schema');
      }
      return SyncSnapshotDownload(metadata: latest, databaseFile: databaseFile);
    } finally {
      if (await downloadedFile.exists()) await downloadedFile.delete();
    }
  }

  /// Deletes metadata and data objects for snapshots older than the newest
  /// [keep]. Orphan objects without metadata are left for a later cleanup pass.
  static Future<int> prune({
    required SyncObjectReader reader,
    required SyncObjectWriter writer,
    int keep = 3,
  }) async {
    if (keep < 1) throw ArgumentError.value(keep, 'keep');
    final objects = await reader.list('sync/snapshots/');
    final parsed = <(SyncSnapshotMetadata, String)>[];
    for (final object in objects.where(
      (object) => object.key.endsWith('.json'),
    )) {
      final bytes = await reader.get(object.key);
      if (bytes == null) continue;
      try {
        parsed.add((
          SyncSnapshotMetadata.fromJson(_decodeJson(bytes)),
          object.key,
        ));
      } on FormatException {
        continue;
      }
    }
    parsed.sort(
      (left, right) => right.$1.createdAt.compareTo(left.$1.createdAt),
    );
    var deleted = 0;
    for (final entry in parsed.skip(keep)) {
      final jsonKey = entry.$2;
      final dataKey = entry.$1.objectKey;
      await writer.delete(jsonKey);
      await writer.delete(dataKey);
      deleted += 1;
    }
    return deleted;
  }

  static Map<String, Object?> _decodeJson(List<int> bytes) {
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) {
      throw const FormatException('snapshot_json');
    }
    return Map<String, Object?>.from(decoded);
  }
}

Future<void> _compressFile(File source, File destination) async {
  await Isolate.run(() async {
    await File(source.path)
        .openRead()
        .transform(gzip.encoder)
        .pipe(File(destination.path).openWrite());
  });
}

Future<void> _decompressFile(File source, File destination) async {
  await Isolate.run(() async {
    await File(source.path)
        .openRead()
        .transform(gzip.decoder)
        .pipe(File(destination.path).openWrite());
  });
}

Future<void> _vacuumInto(GeneratedDatabase db, File destination) async {
  String? sourcePath;
  try {
    final rows = await db.customSelect('PRAGMA database_list;').get();
    for (final row in rows) {
      if (row.read<String>('name') == 'main') {
        final file = row.data['file'];
        if (file is String && file.isNotEmpty) sourcePath = file;
      }
    }
  } catch (_) {
    // Fall back to the live connection below.
  }
  if (sourcePath != null && await File(sourcePath).exists()) {
    final source = sourcePath;
    final target = destination.absolute.path;
    try {
      await Isolate.run(() {
        final connection = sqlite.sqlite3.open(source);
        try {
          connection.execute('PRAGMA busy_timeout = 10000;');
          connection.execute('VACUUM INTO ?', [target]);
        } finally {
          connection.close();
        }
      });
      return;
    } catch (_) {
      try {
        if (await destination.exists()) await destination.delete();
      } catch (_) {
        // Best-effort cleanup before the fallback attempt.
      }
    }
  }
  await db.customStatement('VACUUM INTO ?;', <Object?>[destination.path]);
}

int _requireInt(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int) throw FormatException('snapshot_field:$key');
  return value;
}

String _requireString(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('snapshot_field:$key');
  }
  return value;
}
