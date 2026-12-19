import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_delta_builder.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  final timestamp = DateTime.utc(2026, 12, 17);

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

  Future<void> seedConversation() async {
    await database
        .into(database.conversationRows)
        .insert(
          ConversationRowsCompanion.insert(
            id: 'conversation-1',
            title: 'Conversation',
            createdAt: timestamp,
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.messageRows)
        .insert(
          MessageRowsCompanion.insert(
            id: 'message-1',
            conversationId: 'conversation-1',
            role: 'user',
            timestamp: timestamp,
            messageOrder: 0,
          ),
        );
    await database
        .into(database.messagePartRows)
        .insert(
          MessagePartRowsCompanion.insert(
            conversationId: 'conversation-1',
            revisionId: 'message-1',
            ordinal: 3,
            kind: 'text',
            payload: '{"text":"hello"}',
            createdAt: timestamp,
            updatedAt: timestamp,
          ),
        );
  }

  Future<List<SyncDeltaRecord>> buildDeltas() async {
    final pending = await SyncCapture.readPending(database);
    return SyncDeltaBuilder.build(database, pending);
  }

  test('reads the current row for an insert', () async {
    await seedConversation();

    final deltas = await buildDeltas();
    final conversation = deltas.singleWhere(
      (delta) => delta.tableName == 'conversation_rows',
    );

    expect(conversation.op, 'insert');
    expect(conversation.row, isNotNull);
    expect(conversation.row!['id'], 'conversation-1');
    expect(conversation.row!['title'], 'Conversation');
  });

  test('uses the latest row content for an update', () async {
    await seedConversation();
    await (database.update(database.conversationRows)
          ..where((row) => row.id.equals('conversation-1')))
        .write(const ConversationRowsCompanion(title: Value('Latest title')));

    final deltas = await buildDeltas();
    final conversation = deltas.singleWhere(
      (delta) => delta.tableName == 'conversation_rows',
    );

    expect(conversation.op, 'update');
    expect(conversation.row!['title'], 'Latest title');
  });

  test('composite keys read the right message part', () async {
    await seedConversation();

    final deltas = await buildDeltas();
    final part = deltas.singleWhere(
      (delta) => delta.tableName == 'message_part_rows',
    );

    expect(part.rowKey, '["message-1",3]');
    expect(part.row!['revision_id'], 'message-1');
    expect(part.row!['ordinal'], 3);
  });

  test('omits the local autoincrement part id', () async {
    await seedConversation();

    final deltas = await buildDeltas();
    final part = deltas.singleWhere(
      (delta) => delta.tableName == 'message_part_rows',
    );

    expect(part.row, isNot(contains('part_id')));
  });

  test('filters non-portable preference keys', () async {
    await database
        .into(database.preferenceRows)
        .insert(
          PreferenceRowsCompanion.insert(
            key: 'conversation_search_recent_v1',
            value: '["c1"]',
            updatedAt: timestamp,
          ),
        );
    await database
        .into(database.preferenceRows)
        .insert(
          PreferenceRowsCompanion.insert(
            key: 'window_width_v1',
            value: '900',
            updatedAt: timestamp,
          ),
        );

    final deltas = await buildDeltas();
    final preferences = deltas
        .where((delta) => delta.tableName == 'preference_rows')
        .toList();

    expect(preferences, hasLength(1));
    expect(preferences.single.rowKey, '["conversation_search_recent_v1"]');
  });

  test('encodes conversation position fields as anchor message IDs', () async {
    await seedConversation();
    await database
        .into(database.messageRows)
        .insert(
          MessageRowsCompanion.insert(
            id: 'message-2',
            conversationId: 'conversation-1',
            role: 'assistant',
            timestamp: timestamp,
            messageOrder: 1,
          ),
        );
    await database
        .into(database.messageRows)
        .insert(
          MessageRowsCompanion.insert(
            id: 'message-3',
            conversationId: 'conversation-1',
            role: 'user',
            timestamp: timestamp,
            messageOrder: 2,
          ),
        );
    await (database.update(
      database.conversationRows,
    )..where((row) => row.id.equals('conversation-1'))).write(
      const ConversationRowsCompanion(
        truncateIndex: Value(1),
        lastSummarizedMessageCount: Value(2),
        lastMemoryExtractedOrder: Value(2),
      ),
    );

    final deltas = await buildDeltas();
    final conversation = deltas.singleWhere(
      (delta) => delta.tableName == 'conversation_rows',
    );

    expect(conversation.row!['truncate_index'], 'message-2');
    expect(conversation.row!['last_summarized_message_count'], 'message-2');
    expect(conversation.row!['last_memory_extracted_order'], 'message-3');
  });

  test('drops position fields whose anchor cannot be resolved', () async {
    await seedConversation();
    await (database.update(
      database.conversationRows,
    )..where((row) => row.id.equals('conversation-1'))).write(
      const ConversationRowsCompanion(
        truncateIndex: Value(9),
        lastSummarizedMessageCount: Value(9),
        lastMemoryExtractedOrder: Value(-1),
      ),
    );

    final deltas = await buildDeltas();
    final conversation = deltas.singleWhere(
      (delta) => delta.tableName == 'conversation_rows',
    );

    expect(conversation.row!.containsKey('truncate_index'), isFalse);
    expect(
      conversation.row!.containsKey('last_summarized_message_count'),
      isFalse,
    );
    expect(conversation.row!['last_memory_extracted_order'], -1);
  });

  test('missing rows become deletes with no payload', () async {
    await seedConversation();
    await (database.delete(
      database.messageRows,
    )..where((row) => row.id.equals('message-1'))).go();

    final deltas = await buildDeltas();
    final message = deltas.singleWhere(
      (delta) => delta.tableName == 'message_rows',
    );
    final part = deltas.singleWhere(
      (delta) => delta.tableName == 'message_part_rows',
    );

    expect(message.op, 'delete');
    expect(message.row, isNull);
    expect(part.op, 'delete');
    expect(part.row, isNull);
  });
}
