import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_applier.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_delta_builder.dart';
import 'package:Kelivo/core/services/sync/sync_ops.dart';
import 'package:Kelivo/core/services/sync/sync_watermarks.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions, Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;

  setUp(() async {
    database = AppDatabase(
      NativeDatabase.memory(
        setup: (rawDatabase) {
          rawDatabase.execute('PRAGMA foreign_keys = ON;');
        },
      ),
    );
    await database.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(database);
  });

  tearDown(() => database.close());

  SyncDeltaRecord record({
    required int seq,
    required String table,
    required String rowKey,
    required String op,
    Map<String, Object?>? row,
    int changedAt = 1000,
  }) {
    return SyncDeltaRecord(
      seq: seq,
      tableName: table,
      rowKey: rowKey,
      op: op,
      changedAt: changedAt,
      row: row,
    );
  }

  SyncOpsFile file(List<SyncDeltaRecord> records, {int? endSeq}) {
    final start = records
        .map((record) => record.seq)
        .reduce((a, b) => a < b ? a : b);
    final end =
        endSeq ??
        records.map((record) => record.seq).reduce((a, b) => a > b ? a : b);
    return SyncOpsFile(
      deviceId: 'device-2',
      startSeq: start,
      endSeq: end,
      dbSchemaVersion: 9,
      appVersion: '1.3.10',
      records: records,
    );
  }

  Map<String, Object?> conversationRow({
    String id = 'c1',
    String title = 'remote',
    int createdAt = 1000,
    int updatedAt = 2000,
    int truncateIndex = -1,
  }) {
    return <String, Object?>{
      'id': id,
      'title': title,
      'created_at': createdAt,
      'updated_at': updatedAt,
      'truncate_index': truncateIndex,
    };
  }

  Map<String, Object?> messageRow({
    String id = 'm1',
    String conversationId = 'c1',
    int timestamp = 1000,
    int messageOrder = 0,
    int version = 0,
    String? groupId,
    int? updatedAt,
  }) {
    return <String, Object?>{
      'id': id,
      'conversation_id': conversationId,
      'role': 'user',
      'timestamp': timestamp,
      'message_order': messageOrder,
      'version': version,
      if (groupId != null) 'group_id': groupId,
      'is_streaming': 0,
      'extras_json': '{}',
      if (updatedAt != null) 'updated_at': updatedAt,
    };
  }

  Future<void> insertLocalConversation({
    String id = 'c1',
    String title = 'local',
    int updatedAt = 2000,
    int truncateIndex = 2,
  }) {
    return database.customStatement(
      'INSERT INTO conversation_rows '
      '(id, title, created_at, updated_at, truncate_index) '
      'VALUES (?, ?, ?, ?, ?);',
      <Object?>[id, title, 1000, updatedAt, truncateIndex],
    );
  }

  Future<void> insertLocalMessage({
    String id = 'm1',
    String conversationId = 'c1',
    int timestamp = 1000,
    int messageOrder = 0,
    int? updatedAt,
  }) {
    return database.customStatement(
      'INSERT INTO message_rows '
      '(id, conversation_id, role, timestamp, message_order, version, '
      'extras_json, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?);',
      <Object?>[
        id,
        conversationId,
        'user',
        timestamp,
        messageOrder,
        0,
        '{}',
        updatedAt,
      ],
    );
  }

  test(
    'applies inserts, advances the watermark, and keeps capture paused',
    () async {
      final ops = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'conversation_rows',
          rowKey: '["c1"]',
          op: 'insert',
          row: conversationRow(),
        ),
        record(
          seq: 2,
          table: 'message_rows',
          rowKey: '["m1"]',
          op: 'insert',
          row: messageRow(),
          changedAt: 2000,
        ),
      ]);

      final result = await SyncApplier.apply(db: database, files: [ops]);

      expect(result.appliedRecords, 2);
      expect(await SyncWatermarks.read(database, 'device-2'), 2);
      expect(await SyncCapture.readPending(database), isEmpty);
      final conversation = await database
          .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
          .getSingle();
      expect(conversation.read<String>('title'), 'remote');
      final message = await database
          .customSelect("SELECT id FROM message_rows WHERE id = 'm1';")
          .getSingle();
      expect(message.read<String>('id'), 'm1');
    },
  );

  test('keeps the local row when its timestamp is newer', () async {
    await insertLocalConversation(updatedAt: 5000, title: 'local');

    final older = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'conversation_rows',
        rowKey: '["c1"]',
        op: 'update',
        row: conversationRow(title: 'older', updatedAt: 4000),
      ),
    ]);
    await SyncApplier.apply(db: database, files: [older]);

    expect(await _title(database), 'local');

    final newer = file(<SyncDeltaRecord>[
      record(
        seq: 2,
        table: 'conversation_rows',
        rowKey: '["c1"]',
        op: 'update',
        row: conversationRow(title: 'newer', updatedAt: 6000),
      ),
    ]);
    await SyncApplier.apply(db: database, files: [newer]);

    expect(await _title(database), 'newer');
  });

  test(
    'keeps a locally newer row when a delete is older and requeues it',
    () async {
      await insertLocalConversation(updatedAt: 5000);

      final delete = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'conversation_rows',
          rowKey: '["c1"]',
          op: 'delete',
          changedAt: 4000,
        ),
      ]);
      await SyncApplier.apply(db: database, files: [delete]);

      expect(await _conversationCount(database), 1);
      final pending = await SyncCapture.readPending(database);
      expect(
        pending.any(
          (change) =>
              change.tableName == 'conversation_rows' && change.op == 'insert',
        ),
        isTrue,
      );
    },
  );

  test(
    'a conversation tombstone removes the conversation and blocks old messages',
    () async {
      await insertLocalConversation(updatedAt: 2000);
      await insertLocalMessage(timestamp: 2000);

      final tombstone = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'tombstone_rows',
          rowKey: '["conversation","c1"]',
          op: 'insert',
          row: <String, Object?>{
            'scope': 'conversation',
            'entity_id': 'c1',
            'deleted_at': 3000,
            'payload': '{}',
          },
          changedAt: 3000,
        ),
      ]);
      await SyncApplier.apply(db: database, files: [tombstone]);

      expect(await _conversationCount(database), 0);
      expect(await _messageCount(database), 0);

      final staleInsert = file(<SyncDeltaRecord>[
        record(
          seq: 2,
          table: 'message_rows',
          rowKey: '["m2"]',
          op: 'insert',
          row: messageRow(id: 'm2', timestamp: 2500, messageOrder: 1),
          changedAt: 2500,
        ),
      ]);
      await SyncApplier.apply(db: database, files: [staleInsert]);

      expect(await _messageCount(database), 0);
    },
  );

  test('renumbers colliding message orders deterministically', () async {
    await insertLocalConversation();
    await insertLocalMessage(id: 'm1', timestamp: 1000, messageOrder: 0);

    final insert = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'message_rows',
        rowKey: '["m2"]',
        op: 'insert',
        row: messageRow(id: 'm2', timestamp: 2000, messageOrder: 0),
        changedAt: 2000,
      ),
    ]);
    await SyncApplier.apply(db: database, files: [insert]);

    final rows = await database
        .customSelect(
          'SELECT id, message_order FROM message_rows '
          'WHERE conversation_id = ? ORDER BY message_order;',
          variables: [const Variable<String>('c1')],
        )
        .get();
    expect(rows.map((row) => row.read<String>('id')), ['m1', 'm2']);
    expect(rows.map((row) => row.read<int>('message_order')), [0, 1]);
  });

  test(
    'does not overwrite device-local positional conversation fields',
    () async {
      await insertLocalConversation(truncateIndex: 2);

      final update = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'conversation_rows',
          rowKey: '["c1"]',
          op: 'update',
          row: conversationRow(
            title: 'remote title',
            updatedAt: 6000,
            truncateIndex: 99,
          ),
        ),
      ]);
      await SyncApplier.apply(db: database, files: [update]);

      final row = await database
          .customSelect(
            'SELECT title, truncate_index FROM conversation_rows '
            'WHERE id = ?;',
            variables: [const Variable<String>('c1')],
          )
          .getSingle();
      expect(row.read<String>('title'), 'remote title');
      expect(row.read<int>('truncate_index'), 2);
    },
  );

  test('resolves conversation position anchors against local order', () async {
    await insertLocalConversation(updatedAt: 1000, truncateIndex: -1);
    await insertLocalMessage(id: 'm1', messageOrder: 0);
    await insertLocalMessage(id: 'm2', messageOrder: 1);
    await insertLocalMessage(id: 'm3', messageOrder: 2);

    final update = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'conversation_rows',
        rowKey: '["c1"]',
        op: 'update',
        row: <String, Object?>{
          ...conversationRow(title: 'anchored', updatedAt: 6000),
          'truncate_index': 'm3',
          'last_summarized_message_count': 'm2',
          'last_memory_extracted_order': 'm2',
        },
      ),
    ]);
    await SyncApplier.apply(db: database, files: [update]);

    final row = await database
        .customSelect(
          'SELECT title, truncate_index, last_summarized_message_count, '
          'last_memory_extracted_order FROM conversation_rows WHERE id = ?;',
          variables: [const Variable<String>('c1')],
        )
        .getSingle();
    expect(row.read<String>('title'), 'anchored');
    expect(row.read<int>('truncate_index'), 2);
    expect(row.read<int>('last_summarized_message_count'), 2);
    expect(row.read<int>('last_memory_extracted_order'), 1);
  });

  test('missing conversation anchors keep local position values', () async {
    await insertLocalConversation(updatedAt: 1000, truncateIndex: 1);
    await database.customStatement(
      'UPDATE conversation_rows SET last_summarized_message_count = 1, '
      'last_memory_extracted_order = 0 WHERE id = ?;',
      <Object?>['c1'],
    );
    await insertLocalMessage(id: 'm1', messageOrder: 0);

    final update = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'conversation_rows',
        rowKey: '["c1"]',
        op: 'update',
        row: <String, Object?>{
          ...conversationRow(title: 'remote title', updatedAt: 6000),
          'truncate_index': 'gone',
          'last_summarized_message_count': 'gone',
          'last_memory_extracted_order': 'gone',
        },
      ),
    ]);
    await SyncApplier.apply(db: database, files: [update]);

    final row = await database
        .customSelect(
          'SELECT title, truncate_index, last_summarized_message_count, '
          'last_memory_extracted_order FROM conversation_rows WHERE id = ?;',
          variables: [const Variable<String>('c1')],
        )
        .getSingle();
    expect(row.read<String>('title'), 'remote title');
    expect(row.read<int>('truncate_index'), 1);
    expect(row.read<int>('last_summarized_message_count'), 1);
    expect(row.read<int>('last_memory_extracted_order'), 0);
  });

  test(
    'resolves conversation anchors from messages in the same ops file',
    () async {
      final ops = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'conversation_rows',
          rowKey: '["c1"]',
          op: 'insert',
          row: <String, Object?>{
            ...conversationRow(updatedAt: 6000),
            'truncate_index': 'm2',
            'last_summarized_message_count': 'm1',
            'last_memory_extracted_order': 'm2',
          },
        ),
        record(
          seq: 2,
          table: 'message_rows',
          rowKey: '["m1"]',
          op: 'insert',
          row: messageRow(id: 'm1', messageOrder: 0),
        ),
        record(
          seq: 3,
          table: 'message_rows',
          rowKey: '["m2"]',
          op: 'insert',
          row: messageRow(id: 'm2', messageOrder: 1, timestamp: 1100),
        ),
      ]);
      await SyncApplier.apply(db: database, files: [ops]);

      final row = await database
          .customSelect(
            'SELECT truncate_index, last_summarized_message_count, '
            'last_memory_extracted_order FROM conversation_rows WHERE id = ?;',
            variables: [const Variable<String>('c1')],
          )
          .getSingle();
      expect(row.read<int>('truncate_index'), 1);
      expect(row.read<int>('last_summarized_message_count'), 1);
      expect(row.read<int>('last_memory_extracted_order'), 1);
    },
  );

  test('renumbers MCP ordinals by server id on collision', () async {
    await insertLocalConversation();
    await database.customStatement(
      "INSERT INTO conversation_mcp_server_rows "
      "(conversation_id, server_id, ordinal) VALUES ('c1', 'server-a', 0);",
    );

    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'conversation_mcp_server_rows',
        rowKey: '["c1","server-b"]',
        op: 'insert',
        row: <String, Object?>{
          'conversation_id': 'c1',
          'server_id': 'server-b',
          'ordinal': 0,
        },
      ),
    ]);
    await SyncApplier.apply(db: database, files: [ops]);

    final rows = await database
        .customSelect(
          'SELECT server_id, ordinal FROM conversation_mcp_server_rows '
          'WHERE conversation_id = ? ORDER BY server_id;',
          variables: [const Variable<String>('c1')],
        )
        .get();
    expect(rows.map((row) => row.read<String>('server_id')), [
      'server-a',
      'server-b',
    ]);
    expect(rows.map((row) => row.read<int>('ordinal')), [0, 1]);
  });

  test('moves the newer colliding revision to the next version', () async {
    await insertLocalConversation();
    await insertLocalMessage(id: 'm1', timestamp: 1000);
    await database.customStatement(
      "UPDATE message_rows SET group_id = 'g1', version = 1 WHERE id = 'm1';",
    );

    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'message_rows',
        rowKey: '["m2"]',
        op: 'insert',
        row: messageRow(id: 'm2', timestamp: 2000, groupId: 'g1', version: 1),
        changedAt: 2000,
      ),
    ]);
    await SyncApplier.apply(db: database, files: [ops]);

    final rows = await database
        .customSelect('SELECT id, version FROM message_rows ORDER BY id;')
        .get();
    expect(rows.map((row) => row.read<String>('id')), ['m1', 'm2']);
    expect(rows.map((row) => row.read<int>('version')), [1, 2]);
  });

  test(
    'moves the local occupant when the incoming revision is older',
    () async {
      await insertLocalConversation();
      await insertLocalMessage(id: 'm2', timestamp: 2000);
      await database.customStatement(
        "UPDATE message_rows SET group_id = 'g1', version = 1 WHERE id = 'm2';",
      );

      final ops = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'message_rows',
          rowKey: '["m1"]',
          op: 'insert',
          row: messageRow(id: 'm1', timestamp: 1000, groupId: 'g1', version: 1),
          changedAt: 1000,
        ),
      ]);
      await SyncApplier.apply(db: database, files: [ops]);

      final rows = await database
          .customSelect('SELECT id, version FROM message_rows ORDER BY id;')
          .get();
      expect(rows.map((row) => row.read<String>('id')), ['m1', 'm2']);
      expect(rows.map((row) => row.read<int>('version')), [1, 2]);
    },
  );

  test('maps a remote asset id to the local content-hash row', () async {
    await insertLocalConversation();
    await insertLocalMessage();
    await database.customStatement(
      'INSERT INTO asset_rows '
      '(id, content_hash, path, byte_size, created_at, last_referenced_at) '
      "VALUES ('asset_local', 'hash-1', 'local-path', 3, 1000, 1000);",
    );

    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'asset_rows',
        rowKey: '["asset_remote"]',
        op: 'update',
        row: <String, Object?>{
          'id': 'asset_remote',
          'content_hash': 'hash-1',
          'path': 'remote-path',
          'byte_size': 3,
          'created_at': 1000,
          'last_referenced_at': 2000,
        },
      ),
      record(
        seq: 2,
        table: 'message_asset_rows',
        rowKey: '["m1","asset_remote","image"]',
        op: 'insert',
        row: <String, Object?>{
          'conversation_id': 'c1',
          'revision_id': 'm1',
          'asset_id': 'asset_remote',
          'kind': 'image',
        },
      ),
    ]);
    await SyncApplier.apply(db: database, files: [ops]);

    final asset = await database
        .customSelect(
          "SELECT id, path FROM asset_rows WHERE content_hash = 'hash-1';",
        )
        .getSingle();
    expect(asset.read<String>('id'), 'asset_local');
    expect(asset.read<String>('path'), 'remote-path');

    final link = await database
        .customSelect('SELECT asset_id FROM message_asset_rows;')
        .getSingle();
    expect(link.read<String>('asset_id'), 'asset_local');
  });

  test('reports affected conversation ids after applying', () async {
    final seen = <String>{};
    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'conversation_rows',
        rowKey: '["c1"]',
        op: 'insert',
        row: conversationRow(),
      ),
    ]);

    await SyncApplier.apply(db: database, files: [ops], onApplied: seen.addAll);

    expect(seen, {'c1'});
  });

  test(
    'applies business rows and skips local-only preferences and linked workspaces',
    () async {
      final ops = file(<SyncDeltaRecord>[
        record(
          seq: 1,
          table: 'preference_rows',
          rowKey: '["conversation_search_recent_v1"]',
          op: 'insert',
          row: <String, Object?>{
            'key': 'conversation_search_recent_v1',
            'value': '["c1"]',
            'updated_at': 1000,
          },
        ),
        record(
          seq: 2,
          table: 'preference_rows',
          rowKey: '["window_width_v1"]',
          op: 'insert',
          row: <String, Object?>{
            'key': 'window_width_v1',
            'value': '900',
            'updated_at': 1000,
          },
        ),
        record(
          seq: 3,
          table: 'assistant_rows',
          rowKey: '["a1"]',
          op: 'insert',
          row: <String, Object?>{
            'id': 'a1',
            'sort_order': 0,
            'payload': '{}',
            'updated_at': 1000,
          },
        ),
        record(
          seq: 4,
          table: 'extension_entity_rows',
          rowKey: '["workspace","w1"]',
          op: 'insert',
          row: <String, Object?>{
            'kind': 'workspace',
            'id': 'w1',
            'sort_order': 0,
            'payload': '{"kind":"linked"}',
            'updated_at': 1000,
          },
        ),
      ]);

      await SyncApplier.apply(db: database, files: [ops]);

      final preferences = await database
          .customSelect('SELECT key FROM preference_rows ORDER BY key;')
          .get();
      expect(preferences.map((row) => row.read<String>('key')), [
        'conversation_search_recent_v1',
      ]);
      final assistants = await database
          .customSelect('SELECT id FROM assistant_rows;')
          .get();
      expect(assistants.map((row) => row.read<String>('id')), ['a1']);
      final workspaces = await database
          .customSelect(
            "SELECT id FROM extension_entity_rows WHERE kind = 'workspace';",
          )
          .get();
      expect(workspaces, isEmpty);
    },
  );

  test('collects attachment URIs from applied message parts', () async {
    await insertLocalConversation();
    await insertLocalMessage();
    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'message_part_rows',
        rowKey: '["m1",0]',
        op: 'insert',
        row: <String, Object?>{
          'conversation_id': 'c1',
          'revision_id': 'm1',
          'ordinal': 0,
          'kind': 'image',
          'payload': '{"uri":"kelivo-file:///upload/a.png"}',
          'created_at': 1000,
          'updated_at': 1000,
        },
      ),
    ]);
    final result = await SyncApplier.apply(db: database, files: [ops]);

    expect(result.referencedAttachmentUris, {'kelivo-file:///upload/a.png'});
  });

  test('rejects an unknown table', () async {
    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'evil_table',
        rowKey: '["x"]',
        op: 'insert',
        row: <String, Object?>{'id': 'x'},
      ),
    ]);

    await expectLater(
      SyncApplier.apply(db: database, files: [ops]),
      throwsA(isA<SyncApplyException>()),
    );
  });

  test('rejects an unknown column', () async {
    final ops = file(<SyncDeltaRecord>[
      record(
        seq: 1,
        table: 'conversation_rows',
        rowKey: '["c1"]',
        op: 'insert',
        row: <String, Object?>{...conversationRow(), 'evil_column': 'x'},
      ),
    ]);

    await expectLater(
      SyncApplier.apply(db: database, files: [ops]),
      throwsA(isA<SyncApplyException>()),
    );
  });
}

Future<String> _title(AppDatabase database) async {
  final row = await database
      .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
      .getSingle();
  return row.read<String>('title');
}

Future<int> _conversationCount(AppDatabase database) async {
  final row = await database
      .customSelect('SELECT COUNT(*) AS n FROM conversation_rows;')
      .getSingle();
  return row.read<int>('n');
}

Future<int> _messageCount(AppDatabase database) async {
  final row = await database
      .customSelect('SELECT COUNT(*) AS n FROM message_rows;')
      .getSingle();
  return row.read<int>('n');
}
