import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/models/backup_scope.dart';
import 'package:Kelivo/core/services/backup/data_sync.dart';
import 'package:Kelivo/core/services/backup/s3_credential_store.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_cloud_archive.dart';
import 'package:Kelivo/core/services/sync/sync_config.dart';
import 'package:Kelivo/core/services/sync/sync_file_engine.dart';
import 'package:Kelivo/core/services/sync/sync_file_index.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:Kelivo/core/services/sync/sync_session.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getApplicationCachePath() async => '$root/cache';

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp';
}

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

final class _MemoryBaselineStore implements SyncFileBaselineStore {
  SyncFileBaseline? value;

  @override
  Future<SyncFileBaseline?> read() async => value;

  @override
  Future<void> write(SyncFileBaseline baseline) async {
    value = baseline;
  }

  @override
  Future<void> clear() async {
    value = null;
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kelivo_cloud_archive_');
    PathProviderPlatform.instance = _FakePathProvider(root.path);
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test(
    'assembles cloud snapshot and files into a whole-backup zip',
    skip: Platform.environment['NIX_SKIP_SODIUM_BUILD_HOOKS'] == '1'
        ? 'requires libsodium native assets'
        : false,
    () async {
      final db = AppDatabase(
        NativeDatabase.memory(setup: AppDatabase.installSearchFunctions),
      );
      addTearDown(db.close);
      await SyncCapture.install(db);
      final timestamp = DateTime.utc(2026, 12, 19);
      await db.customStatement(
        'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
        "VALUES ('c1', 'Cloud archive', ?, ?);",
        <Object?>[
          timestamp.microsecondsSinceEpoch,
          timestamp.microsecondsSinceEpoch,
        ],
      );
      final remote = _MemoryRemote();
      final session = await SyncSession.open(
        db: db,
        config: const SyncConfig(
          endpoint: 'https://oss-cn-chengdu.aliyuncs.com',
          region: 'cn-chengdu',
          bucket: 'bucket',
          prefix: 'kelivo_backups',
          pathStyle: false,
          signingService: 'oss',
          mode: SyncMode.incremental,
          enabled: true,
        ),
        credentials: const S3Credentials(
          accessKeyId: 'id',
          secretAccessKey: 'secret',
        ),
        deviceId: 'device-a',
        platform: 'android',
        appVersion: '1.3.10',
        dbSchemaVersion: AppDatabase.currentSchemaVersion,
        reader: remote,
        writer: remote,
      );
      await session.run();
      await session.uploadSnapshot(
        workDirectory: Directory('${root.path}/snapshot'),
      );
      final content = Directory('${root.path}/content');
      await Directory('${content.path}/upload').create(recursive: true);
      await File('${content.path}/upload/a.txt').writeAsString('hello');
      await SyncFileEngine.run(
        reader: session.reader,
        writer: session.writer,
        contentRoot: content,
        scope: const BackupScope(),
        backendKey: session.backendKey,
        deviceId: 'device-a',
        baselineStore: _MemoryBaselineStore(),
        workDirectory: Directory('${root.path}/push'),
      );

      final archiveFile = await SyncCloudArchive.assemble(
        reader: session.reader,
        scope: const BackupScope(),
        appVersion: '1.3.10+1',
        workDirectory: Directory('${root.path}/assemble'),
      );
      try {
        final archive = ZipDecoder().decodeBytes(
          await archiveFile.readAsBytes(),
        );
        final names = archive.files.map((entry) => entry.name).toSet();
        expect(names, contains('manifest.json'));
        expect(names, contains('settings.json'));
        expect(names, contains('database/kelivo.db'));
        expect(names, contains('upload/a.txt'));
        final manifest =
            jsonDecode(
                  utf8.decode(archive.findFile('manifest.json')!.readBytes()!),
                )
                as Map<String, dynamic>;
        expect(manifest['format'], 'kelivo-backup');
        expect(manifest['formatVersion'], 3);
        expect(
          utf8.decode(archive.findFile('upload/a.txt')!.readBytes()!),
          'hello',
        );
      } finally {
        await DataSync.cleanupTemporaryBackupFile(archiveFile);
      }
    },
  );
}
