import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import 'sync_capture.dart';
import 'sync_delta_builder.dart';
import 'sync_object_writer.dart';
import 'sync_ops.dart';
import 'sync_watermarks.dart';

final class SyncUploadResult {
  const SyncUploadResult({
    this.maxUploadedSeq = 0,
    this.uploadedOps = const <String>[],
    this.header,
    this.blockedByStreaming = false,
  });

  final int maxUploadedSeq;
  final List<String> uploadedOps;
  final SyncDeviceHeader? header;
  final bool blockedByStreaming;
}

/// Uploads local changes as plaintext JSON ops files, then advances the device
/// header and trims the change log.
///
/// While any streaming message or part is pending for upload, the whole round
/// is held back. Uploading the non-streaming remainder would advance the
/// watermark past changes that are deliberately not in the ops file, and other
/// devices would never ask for them again.
final class SyncUploader {
  SyncUploader._();

  static Future<SyncUploadResult> upload({
    required GeneratedDatabase db,
    required SyncObjectWriter writer,
    required String deviceId,
    required String platform,
    required String appVersion,
    required int dbSchemaVersion,
    int maxRecords = 200,
    int maxBytes = 1024 * 1024,
  }) async {
    final pending = await SyncCapture.readPending(db);
    if (pending.isEmpty) return const SyncUploadResult();

    final deltas = await SyncDeltaBuilder.build(db, pending);
    if (deltas.isEmpty) return const SyncUploadResult();
    if (await _hasStreamingDelta(db, deltas)) {
      return const SyncUploadResult(blockedByStreaming: true);
    }

    final batches = SyncOpsBatcher.split(
      deltas,
      maxRecords: maxRecords,
      maxBytes: maxBytes,
    );
    final uploadedOps = <String>[];
    for (final batch in batches) {
      final startSeq = batch.map((delta) => delta.seq).reduce(min);
      final endSeq = batch.map((delta) => delta.seq).reduce(max);
      final file = SyncOpsFile(
        deviceId: deviceId,
        startSeq: startSeq,
        endSeq: endSeq,
        dbSchemaVersion: dbSchemaVersion,
        appVersion: appVersion,
        records: batch,
      );
      final bytes = SyncOpsCodec.encode(file);
      final key = 'sync/ops/$deviceId/$startSeq-$endSeq.json';
      await writer.put(key, bytes);
      uploadedOps.add(key);
    }

    final maxSeq = deltas.map((delta) => delta.seq).reduce(max);
    final header = SyncDeviceHeader(
      deviceId: deviceId,
      platform: platform,
      maxSeq: maxSeq,
      updatedAt: DateTime.now().toUtc(),
      appVersion: appVersion,
      dbSchemaVersion: dbSchemaVersion,
    );
    await writer.put(
      'sync/devices/$deviceId.json',
      utf8.encode(jsonEncode(header.toJson())),
    );
    // Remember this device's own uploaded seq so snapshots record a watermark
    // that covers the ops they already contain.
    await SyncWatermarks.write(db, deviceId, maxSeq);

    await SyncCapture.deleteThrough(db, maxSeq);
    return SyncUploadResult(
      maxUploadedSeq: maxSeq,
      uploadedOps: uploadedOps,
      header: header,
    );
  }

  static Future<bool> _hasStreamingDelta(
    GeneratedDatabase db,
    List<SyncDeltaRecord> deltas,
  ) async {
    final streamingByMessage = <String, bool>{};
    for (final delta in deltas) {
      if (delta.tableName != 'message_rows') continue;
      final row = delta.row;
      if (row == null) continue;
      final id = row['id'];
      final streaming = row['is_streaming'] == 1;
      if (id is String) streamingByMessage[id] = streaming;
      if (streaming) return true;
    }

    for (final delta in deltas) {
      if (delta.tableName != 'message_part_rows') continue;
      final revisionId = delta.row?['revision_id'];
      if (revisionId is! String) continue;
      final known = streamingByMessage[revisionId];
      if (known == true) return true;
      if (known == false) continue;
      final rows = await db
          .customSelect(
            'SELECT is_streaming FROM message_rows WHERE id = ? LIMIT 1;',
            variables: <Variable<Object>>[Variable<String>(revisionId)],
          )
          .get();
      final streaming =
          rows.isNotEmpty && rows.single.read<int>('is_streaming') == 1;
      streamingByMessage[revisionId] = streaming;
      if (streaming) return true;
    }
    return false;
  }
}
