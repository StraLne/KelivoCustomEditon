import 'package:drift/drift.dart';

/// A pending local mutation read from `sync_change_rows`.
final class SyncChangeRecord {
  const SyncChangeRecord({
    required this.seq,
    required this.tableName,
    required this.rowKey,
    required this.op,
    required this.changedAt,
  });

  final int seq;
  final String tableName;
  final String rowKey;
  final String op;
  final int changedAt;
}

/// Local change capture for record-level sync.
///
/// The change log is intentionally created at runtime, like the search and
/// timeline indexes: it is local state, never part of a backup snapshot, and
/// only exists while incremental sync is enabled.
final class SyncCapture {
  SyncCapture._();

  static const changeTable = 'sync_change_rows';
  static const watermarkTable = 'sync_applied_watermarks';
  static const localStateTable = 'sync_local_state';
  static const controlTable = 'sync_control';
  static const pausedKey = 'capture_paused';

  static const _schemaStatements = <String>[
    '''
CREATE TABLE IF NOT EXISTS sync_change_rows (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  table_name TEXT NOT NULL,
  row_key TEXT NOT NULL,
  op TEXT NOT NULL CHECK (op IN ('insert', 'update', 'delete')),
  changed_at INTEGER NOT NULL
);''',
    '''
CREATE INDEX IF NOT EXISTS idx_sync_change_rows_key
ON sync_change_rows (table_name, row_key, seq);''',
    '''
CREATE TABLE IF NOT EXISTS sync_applied_watermarks (
  device_id TEXT PRIMARY KEY,
  applied_seq INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);''',
    '''
CREATE TABLE IF NOT EXISTS sync_local_state (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);''',
    '''
CREATE TABLE IF NOT EXISTS sync_control (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
);''',
  ];

  static const _capturedExtensionKinds =
      "'messageFavorite', 'conversationContext', "
      "'conversationCompression', 'conversationImageContext', "
      "'compressionTemplate', 'compressionRecipe', 'workspace', 'skill'";

  static const _linkedWorkspaceExclusionNew =
      r"NOT (NEW.kind = 'workspace' AND json_extract(NEW.payload, '$.kind') = 'linked')";

  static const _linkedWorkspaceExclusionOld =
      r"NOT (OLD.kind = 'workspace' AND json_extract(OLD.payload, '$.kind') = 'linked')";

  static const _capturedTables = <_CapturedTable>[
    _CapturedTable('conversation_rows', newKey: 'NEW.id'),
    _CapturedTable('message_rows', newKey: 'NEW.id'),
    _CapturedTable('message_part_rows', newKey: 'NEW.revision_id, NEW.ordinal'),
    _CapturedTable('message_prompt_rows', newKey: 'NEW.revision_id'),
    _CapturedTable(
      'provider_artifact_rows',
      newKey: 'NEW.revision_id, NEW.kind',
    ),
    _CapturedTable(
      'gen_ui_surface_state_rows',
      newKey: 'NEW.revision_id, NEW.surface_key',
    ),
    _CapturedTable('asset_rows', newKey: 'NEW.id'),
    _CapturedTable(
      'message_asset_rows',
      newKey: 'NEW.revision_id, NEW.asset_id, NEW.kind',
    ),
    _CapturedTable(
      'conversation_mcp_server_rows',
      newKey: 'NEW.conversation_id, NEW.server_id',
    ),
    _CapturedTable('tombstone_rows', newKey: 'NEW.scope, NEW.entity_id'),
    _CapturedTable('assistant_rows', newKey: 'NEW.id'),
    _CapturedTable('provider_rows', newKey: 'NEW.provider_key'),
    _CapturedTable('provider_group_rows', newKey: 'NEW.id'),
    _CapturedTable('mcp_server_rows', newKey: 'NEW.id'),
    _CapturedTable('world_book_rows', newKey: 'NEW.id'),
    _CapturedTable('assistant_memory_rows', newKey: 'NEW.id'),
    _CapturedTable('quick_phrase_rows', newKey: 'NEW.id'),
    _CapturedTable('search_service_rows', newKey: 'NEW.id'),
    _CapturedTable('tts_service_rows', newKey: 'NEW.id'),
    _CapturedTable('instruction_injection_rows', newKey: 'NEW.id'),
    _CapturedTable('assistant_tag_rows', newKey: 'NEW.id'),
    _CapturedTable('user_profile_field_rows', newKey: 'NEW.id'),
    _CapturedTable('memory_entry_rows', newKey: 'NEW.id'),
    _CapturedTable('preference_rows', newKey: 'NEW.key'),
    _CapturedTable('generation_topic_rows', newKey: 'NEW.id'),
    _CapturedTable('generation_batch_rows', newKey: 'NEW.id'),
    _CapturedTable('generation_item_rows', newKey: 'NEW.id'),
    _CapturedTable(
      'extension_entity_rows',
      newKey: 'NEW.kind, NEW.id',
      newKindFilter:
          'NEW.kind IN ($_capturedExtensionKinds) AND $_linkedWorkspaceExclusionNew',
      oldKindFilter:
          'OLD.kind IN ($_capturedExtensionKinds) AND $_linkedWorkspaceExclusionOld',
    ),
  ];

  /// Creates the local state tables without installing capture triggers.
  static Future<void> installState(GeneratedDatabase db) async {
    await db.transaction(() async {
      for (final sql in _schemaStatements) {
        await db.customStatement(sql);
      }
      await db.customStatement(
        "INSERT OR IGNORE INTO sync_control (key, value) "
        "VALUES ('$pausedKey', '0');",
      );
    });
  }

  /// Installs the local sync tables and capture triggers. Idempotent.
  static Future<void> install(GeneratedDatabase db) async {
    await installState(db);
    await db.transaction(() async {
      for (final table in _capturedTables) {
        for (final op in _CaptureOp.values) {
          final name = _triggerName(table.name, op);
          await db.customStatement('DROP TRIGGER IF EXISTS $name;');
          await db.customStatement(table.triggerSql(op));
        }
      }
    });
  }

  /// Removes the capture triggers. Local state tables and their rows stay.
  static Future<void> uninstall(GeneratedDatabase db) async {
    await db.transaction(() async {
      for (final table in _capturedTables) {
        for (final op in _CaptureOp.values) {
          await db.customStatement(
            'DROP TRIGGER IF EXISTS ${_triggerName(table.name, op)};',
          );
        }
      }
    });
  }

  /// Removes all local sync state and capture triggers.
  ///
  /// Used before writing a database snapshot: a backup must never carry
  /// another device's cursors, change log, or local device identity.
  static Future<void> discard(GeneratedDatabase db) async {
    await db.transaction(() async {
      for (final table in _capturedTables) {
        for (final op in _CaptureOp.values) {
          await db.customStatement(
            'DROP TRIGGER IF EXISTS ${_triggerName(table.name, op)};',
          );
        }
      }
      for (final table in const <String>[
        changeTable,
        watermarkTable,
        localStateTable,
        controlTable,
      ]) {
        await db.customStatement('DROP TABLE IF EXISTS $table;');
      }
    });
  }

  /// Pauses or resumes capture, e.g. while applying remote operations.
  static Future<void> setPaused(GeneratedDatabase db, bool paused) async {
    await db.customStatement(
      'INSERT INTO sync_control (key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value;',
      <Object?>[pausedKey, paused ? '1' : '0'],
    );
  }

  /// Whether capture is currently paused.
  static Future<bool> isPaused(GeneratedDatabase db) async {
    final rows = await db
        .customSelect(
          'SELECT value FROM sync_control WHERE key = ? LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>(pausedKey)],
        )
        .get();
    return rows.isNotEmpty && rows.single.read<String>('value') == '1';
  }

  /// Records a change manually, e.g. when applying a remote delete found a
  /// locally newer row that must be pushed back.
  static Future<void> enqueue(
    GeneratedDatabase db, {
    required String tableName,
    required String rowKey,
    required String op,
    DateTime? changedAt,
  }) async {
    if (op != 'insert' && op != 'update' && op != 'delete') {
      throw ArgumentError.value(op, 'op');
    }
    await db.customStatement(
      'INSERT INTO sync_change_rows (table_name, row_key, op, changed_at) '
      'VALUES (?, ?, ?, ?);',
      <Object?>[
        tableName,
        rowKey,
        op,
        (changedAt ?? DateTime.now()).toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  /// Runs [action] with capture paused, restoring the previous pause state.
  ///
  /// Used around backup restore, import, and snapshot merge so rows written by
  /// those operations are not captured as local edits and pushed back.
  static Future<T> runPaused<T>(
    GeneratedDatabase db,
    Future<T> Function() action,
  ) async {
    if (!await _hasControlTable(db)) return action();
    final wasPaused = await isPaused(db);
    await setPaused(db, true);
    try {
      return await action();
    } finally {
      try {
        await setPaused(db, wasPaused);
      } catch (_) {
        // The action may have closed or replaced the database.
      }
    }
  }

  static Future<bool> _hasControlTable(GeneratedDatabase db) async {
    final rows = await db
        .customSelect(
          "SELECT 1 FROM sqlite_master WHERE type = 'table' "
          "AND name = '$controlTable' LIMIT 1;",
        )
        .get();
    return rows.isNotEmpty;
  }

  /// Whether any local change is waiting to be uploaded.
  static Future<bool> hasPending(GeneratedDatabase db) async {
    final rows = await db
        .customSelect('SELECT 1 FROM sync_change_rows LIMIT 1;')
        .get();
    return rows.isNotEmpty;
  }

  /// The latest change per (table, row key), ordered by sequence.
  static Future<List<SyncChangeRecord>> readPending(
    GeneratedDatabase db, {
    int? limit,
  }) async {
    final rows = await db
        .customSelect(
          '''
SELECT latest.seq, latest.table_name, latest.row_key, latest.op,
       latest.changed_at
FROM sync_change_rows AS latest
JOIN (
  SELECT table_name, row_key, MAX(seq) AS seq
  FROM sync_change_rows
  GROUP BY table_name, row_key
) AS newest ON newest.seq = latest.seq
ORDER BY latest.seq
LIMIT ?;''',
          variables: <Variable<Object>>[Variable.withInt(limit ?? -1)],
        )
        .get();
    return <SyncChangeRecord>[
      for (final row in rows)
        SyncChangeRecord(
          seq: row.read<int>('seq'),
          tableName: row.read<String>('table_name'),
          rowKey: row.read<String>('row_key'),
          op: row.read<String>('op'),
          changedAt: row.read<int>('changed_at'),
        ),
    ];
  }

  /// Deletes every change row up to and including [seq].
  static Future<void> deleteThrough(GeneratedDatabase db, int seq) async {
    await db.customStatement(
      'DELETE FROM sync_change_rows WHERE seq <= ?;',
      <Object?>[seq],
    );
  }

  static String _triggerName(String table, _CaptureOp op) {
    return 'sync_capture_${table}_${op.name}';
  }

  static String _triggerTimes() =>
      'CAST((julianday(\'now\') - 2440587.5) * 86400000000 AS INTEGER)';
}

enum _CaptureOp {
  insert('INSERT', 'insert'),
  update('UPDATE', 'update'),
  delete('DELETE', 'delete');

  const _CaptureOp(this.sql, this.recordOp);

  final String sql;
  final String recordOp;
}

final class _CapturedTable {
  const _CapturedTable(
    this.name, {
    required this.newKey,
    this.newKindFilter,
    this.oldKindFilter,
  });

  final String name;
  final String newKey;
  final String? newKindFilter;
  final String? oldKindFilter;

  String triggerSql(_CaptureOp op) {
    final key = switch (op) {
      _CaptureOp.delete => newKey.replaceAll('NEW.', 'OLD.'),
      _ => newKey,
    };
    final filter = switch (op) {
      _CaptureOp.delete => oldKindFilter,
      _ => newKindFilter,
    };
    final enabled =
        "(SELECT value FROM sync_control WHERE key = '${SyncCapture.pausedKey}') "
        "IS NOT '1'";
    final condition = filter == null ? enabled : '$enabled AND $filter';
    return '''
CREATE TRIGGER ${SyncCapture._triggerName(name, op)}
AFTER ${op.sql} ON $name
WHEN $condition
BEGIN
  INSERT INTO ${SyncCapture.changeTable} (table_name, row_key, op, changed_at)
  VALUES ('$name', json_array($key), '${op.recordOp}', ${SyncCapture._triggerTimes()});
END;''';
  }
}
