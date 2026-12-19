import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_config.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:Kelivo/core/services/backup/s3_credential_store.dart';
import 'package:Kelivo/core/services/sync/sync_session.dart';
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
  Future<void> delete(String key) async {
    objects.remove(key);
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
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase deviceA;
  late AppDatabase deviceB;
  late _MemoryRemote remote;
  final timestamp = DateTime.utc(2026, 12, 17);

  const config = SyncConfig(
    endpoint: 'https://oss-cn-chengdu.aliyuncs.com',
    region: 'cn-chengdu',
    bucket: 'kelivo-bucket',
    prefix: 'kelivo_backups',
    pathStyle: false,
    signingService: 'oss',
    mode: SyncMode.incremental,
    enabled: true,
  );
  const credentials = S3Credentials(
    accessKeyId: 'id',
    secretAccessKey: 'secret',
  );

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

  Future<SyncSession> open(AppDatabase db, String deviceId) {
    return SyncSession.open(
      db: db,
      reader: remote,
      writer: remote,
      config: config,
      credentials: credentials,
      deviceId: deviceId,
      platform: 'android',
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
    );
  }

  test('opens a session, creates meta, and syncs between devices', () async {
    await deviceA.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'Session conversation', ?, ?);",
      <Object?>[
        timestamp.microsecondsSinceEpoch,
        timestamp.microsecondsSinceEpoch,
      ],
    );

    final sessionA = await open(deviceA, 'device-a');
    await sessionA.run();

    final metaBytes = remote.objects[SyncRemoteMeta.key];
    expect(metaBytes, isNotNull);
    final metaJson =
        jsonDecode(utf8.decode(metaBytes!)) as Map<String, Object?>;
    expect(metaJson['format_version'], 1);
    expect(metaJson.containsKey('salt'), isFalse);
    expect(metaJson.containsKey('password_verifier'), isFalse);

    final sessionB = await open(deviceB, 'device-b');
    await sessionB.run();

    final row = await deviceB
        .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
        .getSingle();
    expect(row.read<String>('title'), 'Session conversation');
  });

  test(
    'bootstraps a new device from the latest snapshot and pulls later ops',
    () async {
      await deviceA.customStatement(
        'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
        "VALUES ('c1', 'Session conversation', ?, ?);",
        <Object?>[
          timestamp.microsecondsSinceEpoch,
          timestamp.microsecondsSinceEpoch,
        ],
      );
      await SyncWatermarks.write(deviceA, 'device-z', 5);

      final sessionA = await open(deviceA, 'device-a');
      final uploadDir = await Directory.systemTemp.createTemp('kelivo_sess_a_');
      addTearDown(() => uploadDir.delete(recursive: true));
      await sessionA.uploadSnapshot(workDirectory: uploadDir);

      final sessionB = await open(deviceB, 'device-b');
      await deviceB.customStatement(
        'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
        "VALUES ('local-only', 'Local only', 1000, 1000);",
      );
      final downloadDir = await Directory.systemTemp.createTemp(
        'kelivo_sess_b_',
      );
      addTearDown(() => downloadDir.delete(recursive: true));
      final boot = await sessionB.bootstrapFromSnapshot(
        workDirectory: downloadDir,
      );

      expect(boot.metadata.watermarks['device-z'], 5);
      expect(await SyncWatermarks.read(deviceB, 'device-z'), 5);
      expect(await SyncCapture.readPending(deviceB), isEmpty);
      expect(
        remote.objects.keys.where(
          (key) => key.startsWith('sync/snapshots/') && key.endsWith('.json'),
        ),
        hasLength(2),
      );
      final seeded = await deviceB
          .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
          .getSingle();
      expect(seeded.read<String>('title'), 'Session conversation');

      await deviceA.customStatement(
        'INSERT INTO message_rows '
        '(id, conversation_id, role, timestamp, message_order, version, '
        "extras_json) VALUES ('m2', 'c1', 'user', ?, 0, 0, '{}');",
        <Object?>[timestamp.microsecondsSinceEpoch],
      );
      await sessionA.run();
      await sessionB.run();

      final later = await deviceB
          .customSelect("SELECT id FROM message_rows WHERE id = 'm2';")
          .get();
      expect(later, hasLength(1));
    },
  );
}
