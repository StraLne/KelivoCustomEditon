import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:Kelivo/core/services/sync/sync_snapshot.dart';
import 'package:Kelivo/core/services/sync/sync_watermarks.dart';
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
  Future<void> putFile(String key, File file) async {
    objects[key] = await file.readAsBytes();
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
  Future<void> delete(String key) async {
    objects.remove(key);
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory workDirectory;
  late AppDatabase database;
  late _MemoryRemote remote;

  setUp(() async {
    workDirectory = await Directory.systemTemp.createTemp(
      'kelivo_snapshot_test_',
    );
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(database);
    remote = _MemoryRemote();
  });

  tearDown(() async {
    await database.close();
    if (await workDirectory.exists()) {
      await workDirectory.delete(recursive: true);
    }
  });

  Future<void> seed() async {
    await database.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'Snapshot conversation', 1000, 1000);",
    );
    await database.customStatement(
      'INSERT INTO message_rows '
      '(id, conversation_id, role, timestamp, message_order, version, '
      "extras_json) VALUES ('m1', 'c1', 'user', 1000, 0, 0, '{}');",
    );
    await SyncWatermarks.write(database, 'device-a', 3);
    await SyncWatermarks.write(database, 'device-b', 7);
  }

  test('creates, uploads, and downloads a baseline snapshot', () async {
    await seed();

    final metadata = await SyncSnapshot.createAndUpload(
      db: database,
      writer: remote,
      deviceId: 'device-a',
      platform: 'android',
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
      workDirectory: Directory('${workDirectory.path}/upload'),
    );

    expect(metadata.watermarks, {'device-a': 3, 'device-b': 7});
    expect(metadata.dbSchemaVersion, 9);
    final jsonKeys = remote.objects.keys.where((key) => key.endsWith('.json'));
    final encKeys = remote.objects.keys.where((key) => key.endsWith('.db'));
    expect(jsonKeys, hasLength(1));
    expect(encKeys, hasLength(1));
    expect(jsonKeys.single, startsWith('sync/snapshots/'));

    final storedMetadata = SyncSnapshotMetadata.fromJson(
      jsonDecode(utf8.decode(remote.objects[jsonKeys.single]!))
          as Map<String, Object?>,
    );
    expect(storedMetadata.objectKey, encKeys.single);

    final downloadDirectory = Directory('${workDirectory.path}/download');
    final downloaded = await SyncSnapshot.downloadLatest(
      reader: remote,
      workDirectory: downloadDirectory,
      localSchemaVersion: 9,
    );

    expect(await downloaded.databaseFile.exists(), isTrue);
    final snapshotDb = AppDatabase.open(file: downloaded.databaseFile);
    try {
      final conversation = await snapshotDb
          .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
          .getSingle();
      expect(conversation.read<String>('title'), 'Snapshot conversation');
      final message = await snapshotDb
          .customSelect("SELECT id FROM message_rows WHERE id = 'm1';")
          .getSingle();
      expect(message.read<String>('id'), 'm1');
      final syncTable = await snapshotDb
          .customSelect(
            "SELECT name FROM sqlite_master "
            "WHERE type = 'table' AND name = 'sync_change_rows';",
          )
          .get();
      expect(syncTable, isEmpty);
    } finally {
      await snapshotDb.close();
    }
  });

  test('prunes to the newest snapshots', () async {
    await seed();
    for (var index = 0; index < 4; index++) {
      await SyncSnapshot.createAndUpload(
        db: database,
        writer: remote,
        deviceId: 'device-a',
        platform: 'android',
        appVersion: '1.3.10',
        dbSchemaVersion: 9,
        workDirectory: Directory('${workDirectory.path}/upload-$index'),
        now: DateTime.utc(2026, 12, 17, 12, 0, index),
      );
    }

    expect(
      remote.objects.keys.where((key) => key.endsWith('.json')),
      hasLength(4),
    );
    final deleted = await SyncSnapshot.prune(
      reader: remote,
      writer: remote,
      keep: 3,
    );

    expect(deleted, 1);
    expect(
      remote.objects.keys.where((key) => key.endsWith('.json')),
      hasLength(3),
    );
    expect(
      remote.objects.keys.where((key) => key.endsWith('.db')),
      hasLength(3),
    );
    final oldest = DateTime.utc(2026, 12, 17, 12, 0, 0).microsecondsSinceEpoch;
    expect(
      remote.objects.containsKey(
        'sync/snapshots/snapshot-$oldest-device-a.json',
      ),
      isFalse,
    );
  });

  test('isFresh checks snapshot age and watermark coverage', () async {
    await seed();
    await SyncSnapshot.createAndUpload(
      db: database,
      writer: remote,
      deviceId: 'device-a',
      platform: 'android',
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
      workDirectory: Directory('${workDirectory.path}/upload'),
      now: DateTime.utc(2026, 12, 19, 12),
    );

    expect(
      await SyncSnapshot.isFresh(
        reader: remote,
        watermarks: const {'device-a': 3},
        now: DateTime.utc(2026, 12, 19, 13),
      ),
      isTrue,
    );
    expect(
      await SyncSnapshot.isFresh(
        reader: remote,
        watermarks: const {'device-a': 4},
        now: DateTime.utc(2026, 12, 19, 13),
      ),
      isFalse,
    );
    expect(
      await SyncSnapshot.isFresh(
        reader: remote,
        watermarks: const {'device-a': 3},
        now: DateTime.utc(2026, 12, 20, 13),
      ),
      isFalse,
    );
  });

  test('rejects a snapshot for another database schema', () async {
    await seed();
    await SyncSnapshot.createAndUpload(
      db: database,
      writer: remote,
      deviceId: 'device-a',
      platform: 'android',
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
      workDirectory: Directory('${workDirectory.path}/upload'),
    );

    await expectLater(
      SyncSnapshot.downloadLatest(
        reader: remote,
        workDirectory: Directory('${workDirectory.path}/schema'),
        localSchemaVersion: 10,
      ),
      throwsA(isA<SyncSnapshotException>()),
    );
  });
}
