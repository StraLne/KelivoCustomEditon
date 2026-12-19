import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/providers/sync_provider.dart';
import 'package:Kelivo/core/services/backup/backup_activity.dart';
import 'package:Kelivo/core/services/backup/s3_credential_store.dart';
import 'package:Kelivo/core/services/sync/sync_config.dart';
import 'package:Kelivo/core/services/sync/sync_file_index.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:Kelivo/core/services/sync/sync_reset_hooks.dart';
import 'package:Kelivo/core/services/sync/sync_retention.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeSecureStore implements SecureKeyValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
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
    remote = _MemoryRemote();
  });

  tearDown(() async {
    await deviceA.close();
    await deviceB.close();
  });

  Future<SyncProvider> buildProvider(
    AppDatabase db,
    _FakeSecureStore secureStore, {
    Directory? contentRoot,
    SyncFileBaselineStore? baselineStore,
    Directory? recycleBin,
    Duration changePollInterval = const Duration(hours: 1),
    Duration changeDebounce = const Duration(seconds: 1),
    Future<void> Function()? onIncrementalEnabled,
    Future<void> Function(bool enabled)? wakelockController,
  }) async {
    final provider = SyncProvider(
      db: db,
      platform: 'android',
      appVersion: '1.3.10',
      credentialStore: S3CredentialStore(secureStore),
      reader: remote,
      writer: remote,
      recordInterval: const Duration(hours: 1),
      fileInterval: const Duration(hours: 1),
      contentRoot: contentRoot,
      baselineStore: baselineStore,
      recycleBin: recycleBin,
      changePollInterval: changePollInterval,
      changeDebounce: changeDebounce,
      onIncrementalEnabled: onIncrementalEnabled,
      wakelockController: wakelockController,
    );
    addTearDown(provider.dispose);
    await provider.load();
    await provider.saveConfig(config);
    await provider.saveCredentials(credentials);
    await provider.acceptPlaintextConsent();
    return provider;
  }

  test('enables incremental sync and converges two devices', () async {
    final secureA = _FakeSecureStore();
    final secureB = _FakeSecureStore();

    final providerA = await buildProvider(deviceA, secureA);
    await providerA.enableIncremental();
    expect(providerA.isEnabled, isTrue);

    await deviceA.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'Provider conversation', ?, ?);",
      <Object?>[
        timestamp.microsecondsSinceEpoch,
        timestamp.microsecondsSinceEpoch,
      ],
    );
    await providerA.syncNow();

    final providerB = await buildProvider(deviceB, secureB);
    await providerB.enableIncremental();
    await providerB.syncNow();

    final row = await deviceB
        .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
        .getSingle();
    expect(row.read<String>('title'), 'Provider conversation');
    expect(providerB.isEnabled, isTrue);

    await providerB.disable();
    expect(providerB.isEnabled, isFalse);
  });

  test('syncs a file between two devices through the provider', () async {
    final root = await Directory.systemTemp.createTemp(
      'kelivo_provider_files_',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final contentA = Directory('${root.path}/a');
    final contentB = Directory('${root.path}/b');
    await Directory('${contentA.path}/upload').create(recursive: true);
    await Directory('${contentB.path}/upload').create(recursive: true);

    final providerA = await buildProvider(
      deviceA,
      _FakeSecureStore(),
      contentRoot: contentA,
      baselineStore: FileSyncBaselineStore(File('${root.path}/baseA.json')),
    );
    await providerA.enableIncremental();
    await File('${contentA.path}/upload/a.txt').writeAsString('file from A');
    await providerA.syncNow();

    final providerB = await buildProvider(
      deviceB,
      _FakeSecureStore(),
      contentRoot: contentB,
      baselineStore: FileSyncBaselineStore(File('${root.path}/baseB.json')),
      recycleBin: Directory('${root.path}/recycle_b'),
    );
    await providerB.enableIncremental();
    await providerB.syncNow();

    expect(
      await File('${contentB.path}/upload/a.txt').readAsString(),
      'file from A',
    );
  });

  test('reports a file skipped by file sync', () async {
    final store = _MemoryBaselineStore()
      ..value = SyncFileBaseline(
        backendKey: 'test',
        deviceId: 'device-b',
        skipped: const {'upload/big.bin': 'too_large'},
      );
    final provider = await buildProvider(
      deviceB,
      _FakeSecureStore(),
      baselineStore: store,
    );

    expect(provider.isFileSkipped('kelivo-file:///upload/big.bin'), isTrue);
    expect(provider.isFileSkipped('/upload/other.bin'), isFalse);
  });

  test('uploads local changes shortly after they are captured', () async {
    final provider = await buildProvider(
      deviceA,
      _FakeSecureStore(),
      changePollInterval: const Duration(milliseconds: 20),
      changeDebounce: const Duration(milliseconds: 20),
    );
    await provider.enableIncremental();

    await deviceA.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('fast', 'Fast upload', ?, ?);",
      <Object?>[
        timestamp.microsecondsSinceEpoch,
        timestamp.microsecondsSinceEpoch,
      ],
    );
    await Future<void>.delayed(const Duration(milliseconds: 400));

    expect(
      remote.objects.keys.any((key) => key.startsWith('sync/devices/')),
      isTrue,
    );
  });

  test('notifies when incremental sync is enabled', () async {
    var calls = 0;
    final provider = await buildProvider(
      deviceA,
      _FakeSecureStore(),
      onIncrementalEnabled: () async {
        calls += 1;
      },
    );

    await provider.enableIncremental();

    expect(calls, 1);
  });

  test('bootstraps a new device from a remote snapshot', () async {
    final providerA = await buildProvider(deviceA, _FakeSecureStore());
    await providerA.enableIncremental();
    await deviceA.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('c1', 'Snapshot provider', ?, ?);",
      <Object?>[
        timestamp.microsecondsSinceEpoch,
        timestamp.microsecondsSinceEpoch,
      ],
    );
    await providerA.syncNow();
    final work = await Directory.systemTemp.createTemp('kelivo_provider_snap_');
    addTearDown(() => work.delete(recursive: true));
    await providerA.uploadSnapshot(workDirectory: work);

    final providerB = await buildProvider(deviceB, _FakeSecureStore());
    final result = await providerB.bootstrapFromSnapshot();

    expect(result, isNotNull);
    final row = await deviceB
        .customSelect("SELECT title FROM conversation_rows WHERE id = 'c1';")
        .getSingle();
    expect(row.read<String>('title'), 'Snapshot provider');
    expect(providerB.isEnabled, isTrue);
  });

  test('clears the file baseline after data is replaced', () async {
    final root = await Directory.systemTemp.createTemp(
      'kelivo_provider_reset_',
    );
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final content = Directory('${root.path}/content');
    await Directory('${content.path}/upload').create(recursive: true);
    final store = _MemoryBaselineStore()
      ..value = SyncFileBaseline(
        backendKey: 'old',
        deviceId: 'device-a',
        files: const {},
      );
    final provider = await buildProvider(
      deviceA,
      _FakeSecureStore(),
      contentRoot: content,
      baselineStore: store,
    );
    await provider.enableIncremental();

    await SyncResetHooks.notifyDataReplaced();

    expect(provider.needsFileBaselineReset, isTrue);
    expect(store.value, isNull);

    await File('${content.path}/upload/restored.txt').writeAsString('restored');
    await provider.syncNow();
    expect(provider.needsFileBaselineReset, isFalse);
    expect(store.value?.files.containsKey('upload/restored.txt'), isTrue);
    expect(
      remote.objects.keys.any((key) => key.startsWith('sync/files/')),
      isTrue,
    );
  });

  test('skips record sync while backup activity is active', () async {
    final provider = await buildProvider(deviceA, _FakeSecureStore());
    await provider.enableIncremental();
    remote.objects.clear();

    await deviceA.customStatement(
      'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
      "VALUES ('blocked', 'Blocked change', ?, ?);",
      <Object?>[
        timestamp.microsecondsSinceEpoch,
        timestamp.microsecondsSinceEpoch,
      ],
    );
    BackupActivity.begin();
    try {
      await provider.syncNow();
      expect(
        remote.objects.keys.any((key) => key.startsWith('sync/devices/')),
        isFalse,
      );
    } finally {
      BackupActivity.end();
    }
    await provider.syncNow();
    expect(
      remote.objects.keys.any((key) => key.startsWith('sync/devices/')),
      isTrue,
    );
  });

  test(
    're-initializes from the latest snapshot when local history expired',
    () async {
      final providerA = await buildProvider(deviceA, _FakeSecureStore());
      await providerA.enableIncremental();
      await deviceA.customStatement(
        'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
        "VALUES ('old', 'Expired history', ?, ?);",
        <Object?>[
          timestamp.microsecondsSinceEpoch,
          timestamp.microsecondsSinceEpoch,
        ],
      );
      await providerA.syncNow();
      final work = await Directory.systemTemp.createTemp(
        'kelivo_provider_exp_',
      );
      addTearDown(() => work.delete(recursive: true));
      await providerA.uploadSnapshot(workDirectory: work);

      final headerKey = remote.objects.keys.firstWhere(
        (key) => key.startsWith('sync/devices/'),
      );
      final header = jsonDecode(utf8.decode(remote.objects[headerKey]!)) as Map;
      final remoteDeviceId = header['device_id'] as String;
      remote.objects[SyncOpsRetention.markerKey] = utf8.encode(
        jsonEncode({remoteDeviceId: header['max_seq']}),
      );
      remote.objects.removeWhere(
        (key, _) => key.startsWith('sync/ops/$remoteDeviceId/'),
      );

      final providerB = await buildProvider(deviceB, _FakeSecureStore());
      await providerB.enableIncremental();

      expect(providerB.historyExpiredReinitialized, isTrue);
      final row = await deviceB
          .customSelect("SELECT title FROM conversation_rows WHERE id = 'old';")
          .getSingle();
      expect(row.read<String>('title'), 'Expired history');
    },
  );

  test(
    'pulls a missing attachment immediately after applying messages',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kelivo_provider_att_',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final contentA = Directory('${root.path}/a');
      final contentB = Directory('${root.path}/b');
      await Directory('${contentA.path}/upload').create(recursive: true);
      await Directory('${contentB.path}/upload').create(recursive: true);

      final providerA = await buildProvider(
        deviceA,
        _FakeSecureStore(),
        contentRoot: contentA,
        baselineStore: FileSyncBaselineStore(File('${root.path}/baseA.json')),
      );
      await providerA.enableIncremental();
      await File('${contentA.path}/upload/a.png').writeAsString('image bytes');
      final micros = timestamp.microsecondsSinceEpoch;
      await deviceA.customStatement(
        'INSERT INTO conversation_rows (id, title, created_at, updated_at) '
        "VALUES ('c1', 'Attachment', ?, ?);",
        <Object?>[micros, micros],
      );
      await deviceA.customStatement(
        'INSERT INTO message_rows '
        '(id, conversation_id, role, timestamp, message_order, version, '
        "extras_json) VALUES ('m1', 'c1', 'user', ?, 0, 0, '{}');",
        <Object?>[micros],
      );
      await deviceA.customStatement(
        'INSERT INTO message_part_rows '
        '(conversation_id, revision_id, ordinal, kind, payload, created_at, '
        "updated_at) VALUES ('c1', 'm1', 0, 'image', ?, ?, ?);",
        <Object?>['{"uri":"kelivo-file:///upload/a.png"}', micros, micros],
      );
      await providerA.syncNow();

      final providerB = await buildProvider(
        deviceB,
        _FakeSecureStore(),
        contentRoot: contentB,
        baselineStore: FileSyncBaselineStore(File('${root.path}/baseB.json')),
      );
      await providerB.enableIncremental();

      expect(
        await File('${contentB.path}/upload/a.png').readAsString(),
        'image bytes',
      );
    },
  );

  test(
    'guides the first file upload and holds the wakelock while running',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'kelivo_provider_guide_',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final content = Directory('${root.path}/content');
      await Directory('${content.path}/upload').create(recursive: true);
      await File('${content.path}/upload/a.txt').writeAsString('hello');
      final wakeEvents = <bool>[];
      final provider = await buildProvider(
        deviceA,
        _FakeSecureStore(),
        contentRoot: content,
        baselineStore: FileSyncBaselineStore(File('${root.path}/base.json')),
        wakelockController: (enabled) async => wakeEvents.add(enabled),
      );
      expect(provider.needsInitialFileSyncGuide, isTrue);
      final totals = await provider.measureInitialFiles();
      expect(totals?.totalFiles, 1);
      expect(totals?.totalBytes, 5);
      expect(await provider.measureDatabaseBytes(), greaterThan(0));

      await provider.enableIncremental();
      await provider.syncNow();

      expect(wakeEvents, [true, false]);
      expect(provider.needsInitialFileSyncGuide, isFalse);
    },
  );
}
