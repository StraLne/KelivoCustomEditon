import 'dart:convert';

import 'sync_object_reader.dart';
import 'sync_object_writer.dart';

/// Thrown when a device's local watermark falls behind operations that were
/// already pruned, so the missing history cannot be replayed.
final class SyncHistoryExpiredException implements Exception {
  const SyncHistoryExpiredException({
    required this.deviceId,
    required this.watermark,
    required this.maxSeq,
  });

  final String deviceId;
  final int watermark;
  final int maxSeq;

  @override
  String toString() => 'sync_history_expired:$deviceId:$watermark!=<$maxSeq';
}

/// 30-day retention for sync operation files.
final class SyncOpsRetention {
  SyncOpsRetention._();

  static const markerKey = 'sync/ops/pruned.json';
  static const retention = Duration(days: 30);
  static final _opsPattern = RegExp(r'^sync/ops/([^/]+)/(\d+)-(\d+)\.json$');

  static Future<Map<String, int>> readPruned(SyncObjectReader reader) async {
    final raw = await reader.get(markerKey);
    if (raw == null) return <String, int>{};
    try {
      final decoded = jsonDecode(utf8.decode(raw));
      if (decoded is! Map) return <String, int>{};
      final result = <String, int>{};
      for (final entry in decoded.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is String && value is int) result[key] = value;
      }
      return result;
    } on FormatException {
      return <String, int>{};
    }
  }

  /// Deletes operation files older than [retention].
  ///
  /// The pruned-through marker is written before any object is deleted so a
  /// lagging device can never silently skip missing ops. Returns the number of
  /// deleted operation files.
  static Future<int> prune({
    required SyncObjectReader reader,
    required SyncObjectWriter writer,
    DateTime? now,
    Duration retention = SyncOpsRetention.retention,
  }) async {
    final nowUtc = (now ?? DateTime.now()).toUtc();
    final cutoffMs = nowUtc.subtract(retention).millisecondsSinceEpoch;
    final objects = await reader.list('sync/ops/');
    final expired = <_ExpiredOps>[];
    for (final object in objects) {
      final match = _opsPattern.firstMatch(object.key);
      if (match == null) continue;
      final modified = object.lastModified;
      if (modified == null) continue;
      if (modified.toUtc().millisecondsSinceEpoch >= cutoffMs) continue;
      expired.add(
        _ExpiredOps(
          key: object.key,
          deviceId: match.group(1)!,
          endSeq: int.parse(match.group(3)!),
        ),
      );
    }
    if (expired.isEmpty) return 0;
    final pruned = await readPruned(reader);
    for (final entry in expired) {
      final previous = pruned[entry.deviceId] ?? 0;
      if (entry.endSeq > previous) pruned[entry.deviceId] = entry.endSeq;
    }
    await writer.put(markerKey, utf8.encode(jsonEncode(pruned)));
    var deleted = 0;
    for (final entry in expired) {
      try {
        await writer.delete(entry.key);
        deleted += 1;
      } catch (_) {
        // Best-effort deletion; the marker already forces lagging devices to
        // re-initialize from a snapshot.
      }
    }
    return deleted;
  }
}

final class _ExpiredOps {
  const _ExpiredOps({
    required this.key,
    required this.deviceId,
    required this.endSeq,
  });

  final String key;
  final String deviceId;
  final int endSeq;
}
