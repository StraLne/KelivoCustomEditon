import 'package:drift/drift.dart';

/// Per-device applied sequence numbers for record sync.
final class SyncWatermarks {
  SyncWatermarks._();

  static Future<int> read(GeneratedDatabase db, String deviceId) async {
    final rows = await db
        .customSelect(
          'SELECT applied_seq FROM sync_applied_watermarks '
          'WHERE device_id = ? LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>(deviceId)],
        )
        .get();
    return rows.isEmpty ? 0 : rows.single.read<int>('applied_seq');
  }

  static Future<Map<String, int>> readAll(GeneratedDatabase db) async {
    final rows = await db
        .customSelect(
          'SELECT device_id, applied_seq FROM sync_applied_watermarks;',
        )
        .get();
    return <String, int>{
      for (final row in rows)
        row.read<String>('device_id'): row.read<int>('applied_seq'),
    };
  }

  static Future<void> write(
    GeneratedDatabase db,
    String deviceId,
    int seq,
  ) async {
    await db.customStatement(
      'INSERT INTO sync_applied_watermarks (device_id, applied_seq, updated_at) '
      'VALUES (?, ?, ?) '
      'ON CONFLICT(device_id) DO UPDATE SET '
      'applied_seq = excluded.applied_seq, updated_at = excluded.updated_at;',
      <Object?>[deviceId, seq, DateTime.now().toUtc().microsecondsSinceEpoch],
    );
  }
}
