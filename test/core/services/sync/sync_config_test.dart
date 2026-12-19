import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/database/backup_portability.dart';
import 'package:Kelivo/core/database/business_repository.dart';
import 'package:Kelivo/core/database/business_settings_router.dart';
import 'package:Kelivo/core/models/backup_scope.dart';
import 'package:Kelivo/core/services/sync/sync_config.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
  });

  tearDown(() => database.close());

  test('returns defaults when nothing is stored', () async {
    final config = await SyncConfigStore.load(database);

    expect(config.endpoint, isEmpty);
    expect(config.bucket, isEmpty);
    expect(config.pathStyle, isFalse);
    expect(config.mode, SyncMode.wholeZip);
    expect(config.enabled, isFalse);
  });

  test('round-trips a configuration', () async {
    const config = SyncConfig(
      endpoint: 'https://oss-cn-chengdu.aliyuncs.com',
      region: 'cn-chengdu',
      bucket: 'kelivo-bucket',
      prefix: 'kelivo_backups',
      pathStyle: false,
      mode: SyncMode.incremental,
      enabled: true,
    );

    await SyncConfigStore.save(database, config);
    final loaded = await SyncConfigStore.load(database);

    expect(loaded.endpoint, config.endpoint);
    expect(loaded.region, config.region);
    expect(loaded.bucket, config.bucket);
    expect(loaded.prefix, config.prefix);
    expect(loaded.mode, SyncMode.incremental);
    expect(loaded.enabled, isTrue);
  });

  test('replaces an existing configuration', () async {
    await SyncConfigStore.save(database, const SyncConfig(bucket: 'first'));
    await SyncConfigStore.save(database, const SyncConfig(bucket: 'second'));

    expect((await SyncConfigStore.load(database)).bucket, 'second');
  });

  test('falls back to defaults for corrupted JSON', () async {
    await database.customStatement(
      'INSERT INTO preference_rows (key, value, updated_at) '
      "VALUES ('sync_config_v1', '{broken', 1);",
    );

    final config = await SyncConfigStore.load(database);

    expect(config.bucket, isEmpty);
  });

  test('saves a preference value BusinessRepository can decode', () async {
    await SyncConfigStore.save(
      database,
      const SyncConfig(endpoint: 'https://oss.example', bucket: 'bucket'),
    );

    final snapshot = await BusinessRepository(database).preferenceSnapshot();
    expect(snapshot['sync_config_v1'], isA<String>());
    expect(snapshot['sync_config_v1'] as String, contains('oss.example'));
    expect((await SyncConfigStore.load(database)).bucket, 'bucket');
  });

  test('round-trips the file category scope', () async {
    const config = SyncConfig(
      fileScope: BackupScope(
        excluded: {BackupCategory.skills, BackupCategory.workspaces},
      ),
    );

    await SyncConfigStore.save(database, config);
    final loaded = await SyncConfigStore.load(database);

    expect(loaded.fileScope.includes(BackupCategory.files), isTrue);
    expect(loaded.fileScope.includes(BackupCategory.creations), isTrue);
    expect(loaded.fileScope.includes(BackupCategory.skills), isFalse);
    expect(loaded.fileScope.includes(BackupCategory.workspaces), isFalse);
  });

  test('keeps the config out of backups and synced preferences', () {
    expect(
      BusinessKeyRegistry.classify(SyncConfigStore.key),
      BusinessKeyDisposition.localOnly,
    );
    expect(
      BackupPortability.devicePreferenceKeys,
      contains(SyncConfigStore.key),
    );
  });
}
