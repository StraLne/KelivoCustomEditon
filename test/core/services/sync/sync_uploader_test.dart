import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:Kelivo/core/services/sync/sync_ops.dart';
import 'package:Kelivo/core/services/sync/sync_uploader.dart';
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

final class _MemoryWriter implements SyncObjectWriter {
  final Map<String, List<int>> objects = <String, List<int>>{};

  @override
  Future<void> put(String key, List<int> bytes) async {
    objects[key] = List<int>.of(bytes);
  }

  @override
  Future<void> putFile(String key, File file) async {
    objects[key] = await file.readAsBytes();
  }

  @override
  Future<void> delete(String key) async {
    objects.remove(key);
  }
}

final class _FailingHeaderWriter implements SyncObjectWriter {
  final Map<String, List<int>> objects = <String, List<int>>{};

  @override
  Future<void> put(String key, List<int> bytes) async {
    if (key.startsWith('sync/devices/')) {
      throw StateError('header_failed');
    }
    objects[key] = List<int>.of(bytes);
  }

  @override
  Future<void> putFile(String key, File file) async {
    if (key.startsWith('sync/devices/')) {
      throw StateError('header_failed');
    }
    objects[key] = await file.readAsBytes();
  }

  @override
  Future<void> delete(String key) async {
    objects.remove(key);
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  final timestamp = DateTime.utc(2026, 12, 17);

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(database);
  });

  tearDown(() => database.close());

  Future<void> insertConversation(String id) {
    return database
        .into(database.conversationRows)
        .insert(
          ConversationRowsCompanion.insert(
            id: id,
            title: 'Conversation $id',
            createdAt: timestamp,
            updatedAt: timestamp,
          ),
        );
  }

  Future<void> insertMessage({
    String id = 'message-1',
    String conversationId = 'conversation-1',
    bool streaming = false,
  }) {
    return database
        .into(database.messageRows)
        .insert(
          MessageRowsCompanion.insert(
            id: id,
            conversationId: conversationId,
            role: 'assistant',
            timestamp: timestamp,
            messageOrder: 0,
            isStreaming: Value(streaming),
          ),
        );
  }

  Future<void> insertPart() {
    return database
        .into(database.messagePartRows)
        .insert(
          MessagePartRowsCompanion.insert(
            conversationId: 'conversation-1',
            revisionId: 'message-1',
            ordinal: 0,
            kind: 'text',
            payload: '{"text":"hello"}',
            createdAt: timestamp,
            updatedAt: timestamp,
          ),
        );
  }

  Future<SyncUploadResult> upload(
    SyncObjectWriter writer, {
    int maxRecords = 200,
  }) {
    return SyncUploader.upload(
      db: database,
      writer: writer,
      deviceId: 'device-1',
      platform: 'android',
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
      maxRecords: maxRecords,
      maxBytes: 1024 * 1024,
    );
  }

  test(
    'uploads pending changes, writes the header, and clears the log',
    () async {
      await insertConversation('conversation-1');
      await insertMessage();
      await insertPart();

      final writer = _MemoryWriter();
      final result = await upload(writer);

      final opsKey = writer.objects.keys.singleWhere(
        (key) => key.startsWith('sync/ops/device-1/'),
      );
      final ops = SyncOpsCodec.decode(writer.objects[opsKey]!);
      expect(ops.records, hasLength(3));
      expect(
        ops.records.map((record) => record.tableName),
        containsAll(<String>[
          'conversation_rows',
          'message_rows',
          'message_part_rows',
        ]),
      );

      final headerJson =
          jsonDecode(utf8.decode(writer.objects['sync/devices/device-1.json']!))
              as Map<String, Object?>;
      final header = SyncDeviceHeader.fromJson(headerJson);
      expect(header.maxSeq, result.maxUploadedSeq);
      expect(header.deviceId, 'device-1');
      expect(await SyncCapture.readPending(database), isEmpty);
    },
  );

  test('does nothing when there are no pending changes', () async {
    final writer = _MemoryWriter();
    final result = await upload(writer);

    expect(writer.objects, isEmpty);
    expect(result.maxUploadedSeq, 0);
    expect(result.blockedByStreaming, isFalse);
  });

  test('holds everything back while a message is streaming', () async {
    await insertConversation('conversation-1');
    await insertMessage(streaming: true);
    await insertPart();

    final writer = _MemoryWriter();
    final blocked = await upload(writer);

    expect(blocked.blockedByStreaming, isTrue);
    expect(writer.objects, isEmpty);
    expect(await SyncCapture.readPending(database), isNotEmpty);

    await (database.update(database.messageRows)
          ..where((row) => row.id.equals('message-1')))
        .write(const MessageRowsCompanion(isStreaming: Value(false)));

    final after = await upload(writer);
    expect(after.blockedByStreaming, isFalse);
    expect(
      writer.objects.keys.where((key) => key.startsWith('sync/ops/')),
      hasLength(1),
    );
    expect(await SyncCapture.readPending(database), isEmpty);
  });

  test('splits pending changes into multiple ops files', () async {
    await insertConversation('conversation-1');
    await insertConversation('conversation-2');
    await insertConversation('conversation-3');

    final writer = _MemoryWriter();
    final result = await upload(writer, maxRecords: 2);

    expect(
      writer.objects.keys.where((key) => key.startsWith('sync/ops/')),
      hasLength(2),
    );
    expect(writer.objects, contains('sync/devices/device-1.json'));
    expect(result.maxUploadedSeq, greaterThan(0));
    expect(await SyncCapture.readPending(database), isEmpty);
  });

  test('keeps the change log when the device header write fails', () async {
    await insertConversation('conversation-1');

    final writer = _FailingHeaderWriter();
    await expectLater(upload(writer), throwsStateError);

    expect(
      writer.objects.keys.where((key) => key.startsWith('sync/ops/')),
      hasLength(1),
    );
    expect(writer.objects.containsKey('sync/devices/device-1.json'), isFalse);
    expect(await SyncCapture.readPending(database), isNotEmpty);
  });
}
