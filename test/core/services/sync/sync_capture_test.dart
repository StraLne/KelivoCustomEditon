import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:drift/drift.dart';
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

  final timestamp = DateTime.utc(2026, 12, 17);

  Future<void> insertConversation({String id = 'conversation-1'}) {
    return database
        .into(database.conversationRows)
        .insert(
          ConversationRowsCompanion.insert(
            id: id,
            title: 'Conversation',
            createdAt: timestamp,
            updatedAt: timestamp,
          ),
        );
  }

  Future<void> insertMessage({
    String id = 'message-1',
    String conversationId = 'conversation-1',
  }) {
    return database
        .into(database.messageRows)
        .insert(
          MessageRowsCompanion.insert(
            id: id,
            conversationId: conversationId,
            role: 'user',
            timestamp: timestamp,
            messageOrder: 0,
          ),
        );
  }

  Future<void> insertPart({String revisionId = 'message-1', int ordinal = 0}) {
    return database
        .into(database.messagePartRows)
        .insert(
          MessagePartRowsCompanion.insert(
            conversationId: 'conversation-1',
            revisionId: revisionId,
            ordinal: ordinal,
            kind: 'text',
            payload: '{}',
            createdAt: timestamp,
            updatedAt: timestamp,
          ),
        );
  }

  Future<List<SyncChangeRecord>> pendingFor(String tableName) async {
    final records = await SyncCapture.readPending(database);
    return records.where((record) => record.tableName == tableName).toList();
  }

  test('install creates the local sync tables and triggers', () async {
    final names = await database
        .customSelect(
          "SELECT name, type FROM sqlite_master "
          "WHERE name LIKE 'sync_%' ORDER BY name;",
        )
        .get();
    final tableNames = <String>{};
    final triggerNames = <String>{};
    for (final row in names) {
      final type = row.read<String>('type');
      final name = row.read<String>('name');
      if (type == 'table') tableNames.add(name);
      if (type == 'trigger') triggerNames.add(name);
    }

    expect(
      tableNames,
      containsAll(<String>{
        'sync_change_rows',
        'sync_applied_watermarks',
        'sync_local_state',
        'sync_control',
      }),
    );
    expect(triggerNames, isNotEmpty);
  });

  test('captures an inserted conversation with a JSON row key', () async {
    await insertConversation();

    final records = await pendingFor('conversation_rows');

    expect(records, hasLength(1));
    expect(records.single.rowKey, '["conversation-1"]');
    expect(records.single.op, 'insert');
    expect(records.single.changedAt, greaterThan(0));
  });

  test(
    'merges repeated changes to the same row into the latest operation',
    () async {
      await insertConversation();
      await (database.update(database.conversationRows)
            ..where((row) => row.id.equals('conversation-1')))
          .write(const ConversationRowsCompanion(title: Value('First edit')));
      await (database.update(database.conversationRows)
            ..where((row) => row.id.equals('conversation-1')))
          .write(const ConversationRowsCompanion(title: Value('Second edit')));

      final records = await pendingFor('conversation_rows');

      expect(records, hasLength(1));
      expect(records.single.op, 'update');
    },
  );

  test('captures a delete with the old row key', () async {
    await insertConversation();
    final beforeDelete = await SyncCapture.readPending(database);
    await SyncCapture.deleteThrough(database, beforeDelete.last.seq);

    await (database.delete(
      database.conversationRows,
    )..where((row) => row.id.equals('conversation-1'))).go();

    final records = await pendingFor('conversation_rows');

    expect(records, hasLength(1));
    expect(records.single.rowKey, '["conversation-1"]');
    expect(records.single.op, 'delete');
  });

  test('paused capture writes nothing and resumes on unpause', () async {
    await SyncCapture.setPaused(database, true);
    await insertConversation(id: 'conversation-paused');

    expect(await SyncCapture.readPending(database), isEmpty);

    await SyncCapture.setPaused(database, false);
    await (database.update(database.conversationRows)
          ..where((row) => row.id.equals('conversation-paused')))
        .write(const ConversationRowsCompanion(title: Value('Resumed')));

    final records = await pendingFor('conversation_rows');

    expect(records, hasLength(1));
    expect(records.single.rowKey, '["conversation-paused"]');
    expect(records.single.op, 'update');
  });

  test('message parts use revision id and ordinal as the row key', () async {
    await insertConversation();
    await insertMessage();
    await insertPart(ordinal: 3);

    final records = await pendingFor('message_part_rows');

    expect(records, hasLength(1));
    expect(records.single.rowKey, '["message-1",3]');
    expect(records.single.op, 'insert');
  });

  test('only conversation-level extension kinds are captured', () async {
    await database
        .into(database.extensionEntityRows)
        .insert(
          ExtensionEntityRowsCompanion.insert(
            kind: 'composerDraft',
            id: 'conversation-1',
            sortOrder: 0,
            payload: '{}',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.extensionEntityRows)
        .insert(
          ExtensionEntityRowsCompanion.insert(
            kind: 'messageFavorite',
            id: 'message-1',
            sortOrder: 1,
            payload: '{}',
            updatedAt: timestamp,
          ),
        );

    final records = await pendingFor('extension_entity_rows');

    expect(records, hasLength(1));
    expect(records.single.rowKey, '["messageFavorite","message-1"]');
  });

  test('discard removes sync state and capture triggers', () async {
    await insertConversation();

    await SyncCapture.discard(database);

    final rows = await database
        .customSelect(
          "SELECT name, type FROM sqlite_master WHERE name LIKE 'sync_%';",
        )
        .get();
    expect(rows, isEmpty);
  });

  test('reports pending changes until they are deleted', () async {
    expect(await SyncCapture.hasPending(database), isFalse);

    await insertConversation();
    expect(await SyncCapture.hasPending(database), isTrue);

    final pending = await SyncCapture.readPending(database);
    await SyncCapture.deleteThrough(database, pending.last.seq);
    expect(await SyncCapture.hasPending(database), isFalse);
  });

  test('captures business rows and managed workspaces only', () async {
    await database
        .into(database.assistantRows)
        .insert(
          AssistantRowsCompanion.insert(
            id: 'a1',
            sortOrder: 0,
            payload: '{}',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.providerRows)
        .insert(
          ProviderRowsCompanion.insert(
            providerKey: 'p1',
            sortOrder: 0,
            payload: '{}',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.preferenceRows)
        .insert(
          PreferenceRowsCompanion.insert(
            key: 'k1',
            value: '1',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.extensionEntityRows)
        .insert(
          ExtensionEntityRowsCompanion.insert(
            kind: 'compressionTemplate',
            id: 't1',
            sortOrder: 0,
            payload: '{}',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.extensionEntityRows)
        .insert(
          ExtensionEntityRowsCompanion.insert(
            kind: 'workspace',
            id: 'w-linked',
            sortOrder: 0,
            payload: '{"kind":"linked"}',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.extensionEntityRows)
        .insert(
          ExtensionEntityRowsCompanion.insert(
            kind: 'workspace',
            id: 'w-managed',
            sortOrder: 0,
            payload: '{"kind":"managed"}',
            updatedAt: timestamp,
          ),
        );

    final records = await SyncCapture.readPending(database);

    expect(
      records.singleWhere((row) => row.tableName == 'assistant_rows').rowKey,
      '["a1"]',
    );
    expect(
      records.singleWhere((row) => row.tableName == 'provider_rows').rowKey,
      '["p1"]',
    );
    expect(
      records.singleWhere((row) => row.tableName == 'preference_rows').rowKey,
      '["k1"]',
    );
    final extensionKeys = records
        .where((row) => row.tableName == 'extension_entity_rows')
        .map((row) => row.rowKey)
        .toList();
    expect(
      extensionKeys,
      containsAll(<String>[
        '["compressionTemplate","t1"]',
        '["workspace","w-managed"]',
      ]),
    );
    expect(extensionKeys.any((key) => key.contains('w-linked')), isFalse);
  });

  test('runPaused pauses capture and restores the previous state', () async {
    await insertConversation();
    final before = await SyncCapture.readPending(database);
    await SyncCapture.deleteThrough(database, before.last.seq);

    final value = await SyncCapture.runPaused(database, () async {
      expect(await SyncCapture.isPaused(database), isTrue);
      await insertConversation(id: 'paused-inside');
      return 7;
    });

    expect(value, 7);
    expect(await SyncCapture.isPaused(database), isFalse);
    expect(await SyncCapture.readPending(database), isEmpty);

    await insertConversation(id: 'after');
    expect(
      (await SyncCapture.readPending(database)).single.rowKey,
      '["after"]',
    );
  });

  test(
    'uninstall drops capture triggers but keeps local state tables',
    () async {
      await SyncCapture.uninstall(database);
      await insertConversation(id: 'conversation-after-uninstall');

      expect(await SyncCapture.readPending(database), isEmpty);
      final tables = await database
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name = 'sync_change_rows';",
          )
          .get();
      expect(tables, hasLength(1));
    },
  );
}
