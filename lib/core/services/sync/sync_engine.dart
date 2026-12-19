import 'package:drift/drift.dart';

import 'sync_applier.dart';
import 'sync_fetcher.dart';
import 'sync_object_reader.dart';
import 'sync_object_writer.dart';
import 'sync_uploader.dart';

final class SyncEngineResult {
  const SyncEngineResult({
    required this.upload,
    required this.fetch,
    required this.apply,
  });

  final SyncUploadResult upload;
  final SyncFetchResult fetch;
  final SyncApplyResult apply;
}

final class SyncEngine {
  SyncEngine._();

  static Future<SyncEngineResult> run({
    required GeneratedDatabase db,
    required SyncObjectReader reader,
    required SyncObjectWriter writer,
    required String deviceId,
    required String platform,
    required String appVersion,
    required int dbSchemaVersion,
    void Function(Set<String> conversationIds)? onApplied,
    int maxRecords = 200,
    int maxBytes = 1024 * 1024,
    int maxFiles = 100,
  }) async {
    final upload = await SyncUploader.upload(
      db: db,
      writer: writer,
      deviceId: deviceId,
      platform: platform,
      appVersion: appVersion,
      dbSchemaVersion: dbSchemaVersion,
      maxRecords: maxRecords,
      maxBytes: maxBytes,
    );
    final fetched = await SyncFetcher.fetch(
      db: db,
      reader: reader,
      localDeviceId: deviceId,
      localSchemaVersion: dbSchemaVersion,
      maxFiles: maxFiles,
    );
    final applied = await SyncApplier.apply(
      db: db,
      files: fetched.files,
      onApplied: onApplied,
    );
    return SyncEngineResult(upload: upload, fetch: fetched, apply: applied);
  }
}
