import 'dart:convert';

import 'package:drift/drift.dart';

import 'sync_object_reader.dart';
import 'sync_ops.dart';
import 'sync_retention.dart';
import 'sync_watermarks.dart';

final class SyncFetchResult {
  const SyncFetchResult({required this.files, required this.headers});

  final List<SyncOpsFile> files;
  final List<SyncDeviceHeader> headers;
}

final class SyncFetchException implements Exception {
  const SyncFetchException(this.reason, this.key);

  final String reason;
  final String key;

  @override
  String toString() => 'sync_fetch_failed:$reason:$key';
}

final class SyncSchemaMismatchException implements Exception {
  const SyncSchemaMismatchException({
    required this.deviceId,
    required this.remoteSchema,
    required this.localSchema,
  });

  final String deviceId;
  final int remoteSchema;
  final int localSchema;

  @override
  String toString() =>
      'sync_schema_mismatch:$deviceId:$remoteSchema!=$localSchema';
}

final class SyncFetcher {
  SyncFetcher._();

  static Future<SyncFetchResult> fetch({
    required GeneratedDatabase db,
    required SyncObjectReader reader,
    required String localDeviceId,
    required int localSchemaVersion,
    int maxFiles = 100,
  }) async {
    if (maxFiles <= 0) throw ArgumentError.value(maxFiles, 'maxFiles');

    final headers = <SyncDeviceHeader>[];
    for (final object in await reader.list('sync/devices/')) {
      if (!object.key.endsWith('.json')) continue;
      final bytes = await reader.get(object.key);
      if (bytes == null) {
        throw SyncFetchException('missing_header', object.key);
      }
      headers.add(_decodeHeader(bytes, object.key));
    }
    headers.sort((left, right) => left.deviceId.compareTo(right.deviceId));

    final prunedThrough = await SyncOpsRetention.readPruned(reader);
    final files = <SyncOpsFile>[];
    for (final header in headers) {
      if (files.length >= maxFiles) break;
      if (header.deviceId == localDeviceId) continue;
      if (header.dbSchemaVersion != localSchemaVersion) {
        throw SyncSchemaMismatchException(
          deviceId: header.deviceId,
          remoteSchema: header.dbSchemaVersion,
          localSchema: localSchemaVersion,
        );
      }

      final watermark = await SyncWatermarks.read(db, header.deviceId);
      if (header.maxSeq <= watermark) continue;
      if ((prunedThrough[header.deviceId] ?? 0) > watermark) {
        throw SyncHistoryExpiredException(
          deviceId: header.deviceId,
          watermark: watermark,
          maxSeq: header.maxSeq,
        );
      }

      final candidates = <_OpsCandidate>[];
      for (final object in await reader.list('sync/ops/${header.deviceId}/')) {
        final name = object.key.split('/').last;
        final match = RegExp(r'^(\d+)-(\d+)\.json$').firstMatch(name);
        if (match == null) continue;
        final start = int.parse(match.group(1)!);
        final end = int.parse(match.group(2)!);
        if (end <= watermark) continue;
        if (start > header.maxSeq) continue;
        candidates.add(_OpsCandidate(start: start, end: end, key: object.key));
      }
      candidates.sort((left, right) {
        final byStart = left.start.compareTo(right.start);
        return byStart != 0 ? byStart : left.key.compareTo(right.key);
      });
      if (candidates.isEmpty) {
        throw SyncHistoryExpiredException(
          deviceId: header.deviceId,
          watermark: watermark,
          maxSeq: header.maxSeq,
        );
      }

      for (final candidate in candidates) {
        if (files.length >= maxFiles) break;
        final bytes = await reader.get(candidate.key);
        if (bytes == null) {
          throw SyncFetchException('missing_ops', candidate.key);
        }
        final SyncOpsFile file;
        try {
          file = SyncOpsCodec.decode(bytes);
        } on FormatException {
          throw SyncFetchException('decode', candidate.key);
        }
        if (file.deviceId != header.deviceId) {
          throw SyncFetchException('device_mismatch', candidate.key);
        }
        if (file.startSeq != candidate.start || file.endSeq != candidate.end) {
          throw SyncFetchException('range_mismatch', candidate.key);
        }
        if (file.endSeq > header.maxSeq) continue;
        files.add(file);
      }
    }

    return SyncFetchResult(files: files, headers: headers);
  }

  static SyncDeviceHeader _decodeHeader(List<int> bytes, String key) {
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw SyncFetchException('header_decode', key);
    }
    if (decoded is! Map) {
      throw SyncFetchException('header_decode', key);
    }
    try {
      return SyncDeviceHeader.fromJson(Map<String, Object?>.from(decoded));
    } on FormatException {
      throw SyncFetchException('header_decode', key);
    }
  }
}

final class _OpsCandidate {
  const _OpsCandidate({
    required this.start,
    required this.end,
    required this.key,
  });

  final int start;
  final int end;
  final String key;
}
