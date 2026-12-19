import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';

import '../../models/backup.dart';
import '../backup/s3_client.dart';
import '../backup/s3_credential_store.dart';
import 'sync_applier.dart';
import 'sync_bootstrap.dart';
import 'sync_capture.dart';
import 'sync_config.dart';
import 'sync_engine.dart';
import 'sync_file_engine.dart';
import 'sync_file_index.dart';
import 'sync_object_reader.dart';
import 'sync_object_writer.dart';
import 'sync_snapshot.dart';
import 'sync_watermarks.dart';

final class SyncSessionException implements Exception {
  const SyncSessionException(this.reason);

  final String reason;

  @override
  String toString() => 'sync_session_failed:$reason';
}

/// Plaintext backend marker under `sync/meta.json`.
final class SyncRemoteMeta {
  const SyncRemoteMeta({this.formatVersion = currentFormatVersion});

  static const key = 'sync/meta.json';
  static const currentFormatVersion = 1;

  final int formatVersion;

  Map<String, Object?> toJson() => <String, Object?>{
    'format_version': formatVersion,
  };

  static SyncRemoteMeta fromJson(Map<String, Object?> json) {
    final formatVersion = json['format_version'];
    if (formatVersion is! int || formatVersion != currentFormatVersion) {
      throw const FormatException('sync_meta_version');
    }
    return const SyncRemoteMeta();
  }
}

final class SyncRemoteMetaStore {
  SyncRemoteMetaStore._();

  static Future<SyncRemoteMeta?> read(SyncObjectReader reader) async {
    final bytes = await reader.get(SyncRemoteMeta.key);
    if (bytes == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const SyncSessionException('meta');
    }
    if (decoded is! Map) {
      throw const SyncSessionException('meta');
    }
    try {
      return SyncRemoteMeta.fromJson(Map<String, Object?>.from(decoded));
    } on FormatException {
      throw const SyncSessionException('meta');
    }
  }

  static Future<SyncRemoteMeta> ensure({
    required SyncObjectReader reader,
    required SyncObjectWriter writer,
  }) async {
    final existing = await read(reader);
    if (existing != null) return existing;
    const meta = SyncRemoteMeta();
    await writer.put(
      SyncRemoteMeta.key,
      utf8.encode(jsonEncode(meta.toJson())),
    );
    return meta;
  }
}

final class SyncBootstrapResult {
  const SyncBootstrapResult({required this.applied, required this.metadata});

  final SyncApplyResult applied;
  final SyncSnapshotMetadata metadata;
}

final class SyncSession {
  SyncSession._({
    required this.db,
    required this.reader,
    required this.writer,
    required this.meta,
    required this.deviceId,
    required this.platform,
    required this.appVersion,
    required this.dbSchemaVersion,
    required this.backendKey,
  });

  final GeneratedDatabase db;
  final SyncObjectReader reader;
  final SyncObjectWriter writer;
  final SyncRemoteMeta meta;
  final String deviceId;
  final String platform;
  final String appVersion;
  final int dbSchemaVersion;
  final String backendKey;

  static Future<SyncSession> open({
    required GeneratedDatabase db,
    required SyncConfig config,
    required S3Credentials credentials,
    required String deviceId,
    required String platform,
    required String appVersion,
    required int dbSchemaVersion,
    SyncObjectReader? reader,
    SyncObjectWriter? writer,
  }) async {
    if (!config.hasDestination) {
      throw const SyncSessionException('config');
    }
    if (credentials.isEmpty) {
      throw const SyncSessionException('credentials');
    }
    if (S3Config.endpointError(config.endpoint) == 'https_required') {
      throw const SyncSessionException('s3_https_required');
    }

    final effectiveReader = reader ?? _buildReader(config, credentials);
    final effectiveWriter = writer ?? _buildWriter(config, credentials);
    final meta = await SyncRemoteMetaStore.ensure(
      reader: effectiveReader,
      writer: effectiveWriter,
    );
    return SyncSession._(
      db: db,
      reader: effectiveReader,
      writer: effectiveWriter,
      meta: meta,
      deviceId: deviceId,
      platform: platform,
      appVersion: appVersion,
      dbSchemaVersion: dbSchemaVersion,
      backendKey:
          '${config.endpoint.trim()}|${config.bucket.trim()}|${config.prefix.trim()}',
    );
  }

  Future<SyncEngineResult> run({
    void Function(Set<String> conversationIds)? onApplied,
  }) {
    return SyncEngine.run(
      db: db,
      reader: reader,
      writer: writer,
      deviceId: deviceId,
      platform: platform,
      appVersion: appVersion,
      dbSchemaVersion: dbSchemaVersion,
      onApplied: onApplied,
    );
  }

  Future<SyncSnapshotMetadata> uploadSnapshot({
    required Directory workDirectory,
  }) {
    return SyncSnapshot.createAndUpload(
      db: db,
      writer: writer,
      deviceId: deviceId,
      platform: platform,
      appVersion: appVersion,
      dbSchemaVersion: dbSchemaVersion,
      workDirectory: workDirectory,
    );
  }

  Future<SyncSnapshotDownload> downloadSnapshot({
    required Directory workDirectory,
  }) {
    return SyncSnapshot.downloadLatest(
      reader: reader,
      workDirectory: workDirectory,
      localSchemaVersion: dbSchemaVersion,
    );
  }

  /// Bootstraps a new (or merging) device from the latest remote snapshot.
  ///
  /// Snapshot rows are replayed through the same applier as incremental ops, so
  /// an empty device receives everything and a device with local data keeps
  /// its newer rows. The snapshot's recorded watermarks are installed after the
  /// merge so the next incremental run only pulls ops created after it.
  /// Runs one file-level incremental pass over [contentRoot].
  Future<SyncFileRunResult> runFiles({
    required Directory contentRoot,
    required BackupScope scope,
    required SyncFileBaselineStore baselineStore,
    required Directory workDirectory,
    Directory? recycleBin,
    Directory? conflictCopies,
    bool windowsRules = false,
    bool Function()? isCancelled,
  }) {
    return SyncFileEngine.run(
      reader: reader,
      writer: writer,
      contentRoot: contentRoot,
      scope: scope,
      backendKey: backendKey,
      deviceId: deviceId,
      baselineStore: baselineStore,
      workDirectory: workDirectory,
      recycleBin: recycleBin,
      conflictCopies: conflictCopies,
      windowsRules: windowsRules,
      isCancelled: isCancelled,
    );
  }

  Future<int> pullFiles({
    required Iterable<String> paths,
    required Directory contentRoot,
    required BackupScope scope,
    required Directory workDirectory,
    bool windowsRules = false,
  }) {
    return SyncFileEngine.pullPaths(
      reader: reader,
      contentRoot: contentRoot,
      scope: scope,
      paths: paths,
      workDirectory: workDirectory,
      windowsRules: windowsRules,
    );
  }

  Future<SyncSnapshotMetadata?> maybeUploadSnapshot({
    required Directory workDirectory,
    DateTime? now,
  }) async {
    final watermarks = await SyncWatermarks.readAll(db);
    if (await SyncSnapshot.isFresh(
      reader: reader,
      watermarks: watermarks,
      now: now,
    )) {
      return null;
    }
    final metadata = await SyncSnapshot.createAndUpload(
      db: db,
      writer: writer,
      deviceId: deviceId,
      platform: platform,
      appVersion: appVersion,
      dbSchemaVersion: dbSchemaVersion,
      workDirectory: workDirectory,
      now: now,
    );
    await SyncSnapshot.prune(reader: reader, writer: writer);
    return metadata;
  }

  Future<SyncBootstrapResult> bootstrapFromSnapshot({
    required Directory workDirectory,
    void Function(Set<String> conversationIds)? onApplied,
  }) async {
    await SyncCapture.installState(db);
    var maxPendingSeq = 0;
    for (final record in await SyncCapture.readPending(db)) {
      if (record.seq > maxPendingSeq) maxPendingSeq = record.seq;
    }
    final download = await downloadSnapshot(workDirectory: workDirectory);
    try {
      final applied = await SyncBootstrap.mergeSnapshotFile(
        db: db,
        snapshotFile: download.databaseFile,
        appVersion: appVersion,
        dbSchemaVersion: dbSchemaVersion,
        onApplied: onApplied,
      );
      for (final entry in download.metadata.watermarks.entries) {
        await SyncWatermarks.write(db, entry.key, entry.value);
      }
      // The merged state becomes the new baseline. Local pending changes are
      // now covered by that snapshot, so the change log can be trimmed.
      final snapshotWork = Directory(
        '${workDirectory.path}/bootstrap-snapshot',
      );
      await SyncSnapshot.createAndUpload(
        db: db,
        writer: writer,
        deviceId: deviceId,
        platform: platform,
        appVersion: appVersion,
        dbSchemaVersion: dbSchemaVersion,
        workDirectory: snapshotWork,
      );
      await SyncSnapshot.prune(reader: reader, writer: writer);
      if (maxPendingSeq > 0) {
        await SyncCapture.deleteThrough(db, maxPendingSeq);
      }
      return SyncBootstrapResult(applied: applied, metadata: download.metadata);
    } finally {
      for (final suffix in const <String>['', '-wal', '-shm', '-journal']) {
        final file = File('${download.databaseFile.path}$suffix');
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {
          // Best-effort cleanup of the downloaded snapshot.
        }
      }
    }
  }

  static S3Config _s3Config(SyncConfig config, S3Credentials credentials) {
    return S3Config(
      endpoint: config.endpoint,
      region: config.region,
      bucket: config.bucket,
      accessKeyId: credentials.accessKeyId,
      secretAccessKey: credentials.secretAccessKey,
      sessionToken: credentials.sessionToken,
      prefix: config.prefix,
      pathStyle: config.pathStyle,
      signingService: config.signingService,
    );
  }

  static S3SyncObjectReader _buildReader(
    SyncConfig config,
    S3Credentials credentials,
  ) {
    return S3SyncObjectReader(
      client: const S3BackupClient(),
      config: _s3Config(config, credentials),
      basePrefix: _basePrefix(config),
    );
  }

  static S3SyncObjectWriter _buildWriter(
    SyncConfig config,
    S3Credentials credentials,
  ) {
    return S3SyncObjectWriter(
      client: const S3BackupClient(),
      config: _s3Config(config, credentials),
      basePrefix: _basePrefix(config),
    );
  }

  static String _basePrefix(SyncConfig config) {
    var prefix = config.prefix.trim().replaceAll(RegExp(r'^/+'), '');
    if (prefix.isEmpty) return '';
    if (!prefix.endsWith('/')) prefix = '$prefix/';
    return prefix;
  }
}
