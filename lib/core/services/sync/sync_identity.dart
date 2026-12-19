import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import 'sync_capture.dart';

/// Per-install identity used by record sync.
///
/// The id lives only in `sync_local_state`; it is never exported to a backup or
/// carried by sync records, so a new install always gets a fresh identity.
final class SyncIdentity {
  SyncIdentity._();

  static const deviceIdKey = 'device_id';

  static Future<String> ensureDeviceId(GeneratedDatabase db) async {
    await SyncCapture.installState(db);
    final existing = await _readDeviceId(db);
    if (existing != null) return existing;

    final candidate = const Uuid().v4();
    await db.customStatement(
      'INSERT OR IGNORE INTO sync_local_state (key, value) VALUES (?, ?);',
      <Object?>[deviceIdKey, candidate],
    );
    final stored = await _readDeviceId(db);
    if (stored == null) {
      throw StateError('sync_device_id_missing');
    }
    return stored;
  }

  static Future<String?> _readDeviceId(GeneratedDatabase db) async {
    final rows = await db
        .customSelect(
          'SELECT value FROM sync_local_state WHERE key = ? LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>(deviceIdKey)],
        )
        .get();
    return rows.isEmpty ? null : rows.single.read<String>('value');
  }
}
