import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_bootstrap.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory directory;
  late AppDatabase local;
  late AppDatabase source;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('kelivo_bootstrap_');
    local = AppDatabase(NativeDatabase.memory());
    source = AppDatabase(NativeDatabase.memory());
    await local.customSelect('SELECT 1;').getSingle();
    await source.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(local);
  });

  tearDown(() async {
    await local.close();
    await source.close();
    if (await directory.exists()) {
      await directory.delete(recursive: true);
    }
  });

  Future<void> seedSource() async {
    await source.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'snapshot title', 1000, 4000);",
    );
    await source.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c2', 'only in snapshot', 1000, 4000);",
    );
    await source.customStatement(
      'INSERT INTO message_rows '
      '(id, conversation_id, role, timestamp, message_order, version, '
      "extras_json) VALUES ('m2', 'c2', 'user', 4000, 0, 0, '{}');",
    );
  }

  Future<File> snapshotFile() async {
    final file = File('${directory.path}/snapshot.db');
    await source.customStatement('VACUUM INTO ?;', <Object?>[file.path]);
    return file;
  }

  test('merges a snapshot into an empty local database', () async {
    await seedSource();
    final file = await snapshotFile();

    final result = await SyncBootstrap.mergeSnapshotFile(
      db: local,
      snapshotFile: file,
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
    );

    expect(result.appliedRecords, 3);
    final conversations = await local
        .customSelect('SELECT id, title FROM conversation_rows ORDER BY id;')
        .get();
    expect(conversations.map((row) => row.read<String>('id')), ['c1', 'c2']);
    final message = await local
        .customSelect("SELECT id FROM message_rows WHERE id = 'm2';")
        .getSingle();
    expect(message.read<String>('id'), 'm2');
    expect(await SyncCapture.readPending(local), isEmpty);
  });

  test('keeps locally newer rows while adding snapshot-only rows', () async {
    await seedSource();
    await local.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'local title', 1000, 5000);",
    );
    final file = await snapshotFile();

    final applied = <String>{};
    final result = await SyncBootstrap.mergeSnapshotFile(
      db: local,
      snapshotFile: file,
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
      onApplied: applied.addAll,
    );

    final c1 = await local
        .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
        .getSingle();
    expect(c1.read<String>('title'), 'local title');
    final c2 = await local
        .customSelect("SELECT title FROM conversation_rows WHERE id = 'c2';")
        .getSingle();
    expect(c2.read<String>('title'), 'only in snapshot');
    expect(applied, contains('c2'));
    expect(result.appliedRecords, 3);
  });
}
