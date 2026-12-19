import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_engine.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

final class _MemoryRemote implements SyncObjectReader, SyncObjectWriter {
  final Map<String, List<int>> objects = <String, List<int>>{};

  @override
  Future<void> put(String key, List<int> bytes) async {
    objects[key] = List<int>.of(bytes);
  }

  @override
  Future<List<int>?> get(String key) async => objects[key];

  @override
  Future<List<SyncObjectInfo>> list(String prefix) async {
    return <SyncObjectInfo>[
      for (final entry in objects.entries)
        if (entry.key.startsWith(prefix))
          SyncObjectInfo(key: entry.key, size: entry.value.length),
    ];
  }

  @override
  Future<void> getFile(String key, File destination) async {
    final bytes = objects[key];
    if (bytes == null) throw StateError('missing');
    await destination.writeAsBytes(bytes);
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

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase deviceA;
  late AppDatabase deviceB;
  late _MemoryRemote remote;
  final timestamp = DateTime.utc(2026, 12, 17);

  setUp(() async {
    deviceA = AppDatabase(NativeDatabase.memory());
    deviceB = AppDatabase(NativeDatabase.memory());
    await deviceA.customSelect('SELECT 1;').getSingle();
    await deviceB.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(deviceA);
    await SyncCapture.install(deviceB);
    remote = _MemoryRemote();
  });

  tearDown(() async {
    await deviceA.close();
    await deviceB.close();
  });

  Future<void> runEngine(AppDatabase db, String deviceId) {
    return SyncEngine.run(
      db: db,
      reader: remote,
      writer: remote,
      deviceId: deviceId,
      platform: 'android',
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
    );
  }

  Future<void> seedConversation(AppDatabase db) async {
    await db.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'Shared', ?, ?);",
      <Object?>[
        timestamp.microsecondsSinceEpoch,
        timestamp.microsecondsSinceEpoch,
      ],
    );
    await db.customStatement(
      'INSERT INTO message_rows '
      '(id, conversation_id, role, timestamp, message_order, version, '
      "extras_json) VALUES ('m1', 'c1', 'user', ?, 0, 0, '{}');",
      <Object?>[timestamp.microsecondsSinceEpoch],
    );
  }

  test('two devices converge through upload, fetch, and apply', () async {
    await seedConversation(deviceA);

    await runEngine(deviceA, 'device-a');
    await runEngine(deviceB, 'device-b');

    final conversation = await deviceB
        .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
        .getSingle();
    expect(conversation.read<String>('title'), 'Shared');
    final message = await deviceB
        .customSelect("SELECT id FROM message_rows WHERE id = 'm1';")
        .getSingle();
    expect(message.read<String>('id'), 'm1');
    expect(await SyncCapture.readPending(deviceB), isEmpty);
  });

  test('an update on device B reaches device A', () async {
    await seedConversation(deviceA);
    await runEngine(deviceA, 'device-a');
    await runEngine(deviceB, 'device-b');

    await deviceB.customStatement(
      "UPDATE message_rows SET translation = 'translated', "
      'updated_at = ? WHERE id = ?;',
      <Object?>[DateTime.now().toUtc().microsecondsSinceEpoch, 'm1'],
    );

    await runEngine(deviceB, 'device-b');
    await runEngine(deviceA, 'device-a');

    final row = await deviceA
        .customSelect("SELECT translation FROM message_rows WHERE id = 'm1';")
        .getSingle();
    expect(row.read<String>('translation'), 'translated');
  });

  test('business configuration rows reach the other device', () async {
    await deviceA.customStatement(
      'INSERT INTO assistant_rows (id, sort_order, payload, updated_at) '
      "VALUES ('a1', 0, '{}', ?);",
      <Object?>[timestamp.microsecondsSinceEpoch],
    );

    await runEngine(deviceA, 'device-a');
    await runEngine(deviceB, 'device-b');

    final rows = await deviceB
        .customSelect("SELECT id FROM assistant_rows WHERE id = 'a1';")
        .get();
    expect(rows, hasLength(1));
  });

  test('a delete on device B reaches device A', () async {
    await seedConversation(deviceA);
    await runEngine(deviceA, 'device-a');
    await runEngine(deviceB, 'device-b');

    await deviceB.customStatement("DELETE FROM message_rows WHERE id = 'm1';");

    await runEngine(deviceB, 'device-b');
    await runEngine(deviceA, 'device-a');

    final rows = await deviceA
        .customSelect("SELECT id FROM message_rows WHERE id = 'm1';")
        .get();
    expect(rows, isEmpty);
  });
}
