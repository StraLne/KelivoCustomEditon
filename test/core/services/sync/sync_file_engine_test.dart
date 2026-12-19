import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/models/backup_scope.dart';
import 'package:Kelivo/core/services/sync/sync_file_engine.dart';
import 'package:Kelivo/core/services/sync/sync_file_index.dart';
import 'package:Kelivo/core/services/workspace/workspace_activity.dart';
import 'package:Kelivo/core/services/workspace/workspace_file_coordinator.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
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

final class _ConflictingRemote extends _MemoryRemote {
  int conflicts = 1;

  @override
  Future<void> put(String key, List<int> bytes) async {
    await super.put(key, bytes);
    if (key == SyncFileIndex.remoteKey && conflicts > 0) {
      conflicts -= 1;
      final decoded =
          jsonDecode(utf8.decode(objects[key]!)) as Map<String, Object?>;
      final current = SyncFileIndex.fromJson(
        Map<String, Object?>.from(decoded),
      );
      final next = current.version + 100;
      current.version = next;
      current.files['upload/other.txt'] = SyncFileIndexEntry(
        path: 'upload/other.txt',
        size: 1,
        mtimeMs: 1,
        objectKey: 'sync/files/objects/other',
        version: next,
      );
      objects[key] = utf8.encode(jsonEncode(current.toJson()));
    }
  }
}

final class _MemoryBaselineStore implements SyncFileBaselineStore {
  SyncFileBaseline? baseline;

  @override
  Future<SyncFileBaseline?> read() async => baseline;

  @override
  Future<void> write(SyncFileBaseline value) async {
    baseline = value;
  }

  @override
  Future<void> clear() async {
    baseline = null;
  }
}

void main() {
  late Directory root;
  late Directory contentA;
  late Directory contentB;
  late Directory recycleB;
  late _MemoryRemote remote;
  late _MemoryBaselineStore baselineA;
  late _MemoryBaselineStore baselineB;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kelivo_file_sync_');
    contentA = Directory('${root.path}/a/content');
    contentB = Directory('${root.path}/b/content');
    recycleB = Directory('${root.path}/b/recycle');
    await Directory('${contentA.path}/upload').create(recursive: true);
    await Directory('${contentB.path}/upload').create(recursive: true);
    remote = _MemoryRemote();
    baselineA = _MemoryBaselineStore();
    baselineB = _MemoryBaselineStore();
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<SyncFileRunResult> run(
    Directory content,
    Directory work,
    _MemoryBaselineStore baseline,
    String deviceId, {
    Directory? recycle,
    Directory? conflictCopies,
    BackupScope scope = const BackupScope(),
    bool windowsRules = false,
    int maxFileBytes = 50 * 1024 * 1024,
    DateTime Function()? clock,
    bool Function()? isCancelled,
  }) {
    return SyncFileEngine.run(
      reader: remote,
      writer: remote,
      contentRoot: content,
      scope: scope,
      backendKey: 'test-backend',
      deviceId: deviceId,
      baselineStore: baseline,
      workDirectory: work,
      recycleBin: recycle,
      conflictCopies: conflictCopies,
      windowsRules: windowsRules,
      maxFileBytes: maxFileBytes,
      clock: clock,
      isCancelled: isCancelled,
    );
  }

  Future<void> write(Directory content, String relative, String text) async {
    final file = File('${content.path}/$relative');
    await file.parent.create(recursive: true);
    await file.writeAsString(text);
  }

  test('skips files of a workspace in active use and resumes later', () async {
    await write(contentA, 'workspaces/w1/note.txt', 'hello');
    final workspaceDir = Directory('${contentA.path}/workspaces/w1');
    WorkspaceActivity.begin(workspaceDir.path);
    try {
      final busy = await run(
        contentA,
        Directory('${root.path}/workA1'),
        baselineA,
        'device-a',
      );
      expect(busy.pushed, 0);
      expect(busy.skipped, 1);
      expect(
        baselineA.baseline?.skipped['workspaces/w1/note.txt'],
        'workspace_busy',
      );
    } finally {
      WorkspaceActivity.end(workspaceDir.path);
    }

    final free = await run(
      contentA,
      Directory('${root.path}/workA2'),
      baselineA,
      'device-a',
    );
    expect(free.pushed, 1);
    expect(baselineA.baseline?.skipped, isEmpty);
  });

  test('skips workspace files while the directory lock is held', () async {
    await write(contentA, 'workspaces/w1/note.txt', 'hello');
    final workspaceDir = Directory('${contentA.path}/workspaces/w1');
    final gate = Completer<void>();
    final held = WorkspaceFileCoordinator.run(
      workspaceDir.path,
      () => gate.future,
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    try {
      final busy = await run(
        contentA,
        Directory('${root.path}/workA3'),
        baselineA,
        'device-a',
      );
      expect(busy.pushed, 0);
      expect(busy.skipped, 1);
    } finally {
      gate.complete();
      await held;
    }
  });

  test('pushes a file on A and pulls it on B', () async {
    await write(contentA, 'upload/a.txt', 'hello');

    final push = await run(
      contentA,
      Directory('${root.path}/workA'),
      baselineA,
      'device-a',
    );
    expect(push.pushed, 1);

    final pull = await run(
      contentB,
      Directory('${root.path}/workB'),
      baselineB,
      'device-b',
    );
    expect(pull.pulled, 1);
    expect(await File('${contentB.path}/upload/a.txt').readAsString(), 'hello');
  });

  test('propagates an update from B back to A', () async {
    await write(contentA, 'upload/a.txt', 'hello');
    await run(contentA, Directory('${root.path}/workA'), baselineA, 'device-a');
    await run(contentB, Directory('${root.path}/workB'), baselineB, 'device-b');

    await write(contentB, 'upload/a.txt', 'updated');
    final push = await run(
      contentB,
      Directory('${root.path}/workB'),
      baselineB,
      'device-b',
    );
    expect(push.pushed, 1);

    final pull = await run(
      contentA,
      Directory('${root.path}/workA'),
      baselineA,
      'device-a',
    );
    expect(pull.pulled, 1);
    expect(
      await File('${contentA.path}/upload/a.txt').readAsString(),
      'updated',
    );
  });

  test(
    'propagates a deletion and moves the other side to the recycle bin',
    () async {
      await write(contentA, 'upload/a.txt', 'hello');
      await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
      );
      await run(
        contentB,
        Directory('${root.path}/workB'),
        baselineB,
        'device-b',
      );

      await File('${contentA.path}/upload/a.txt').delete();
      final deleteA = await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
      );
      expect(deleteA.deleted, 1);

      final deleteB = await run(
        contentB,
        Directory('${root.path}/workB'),
        baselineB,
        'device-b',
        recycle: recycleB,
      );
      expect(deleteB.deleted, 1);
      expect(await File('${contentB.path}/upload/a.txt').exists(), isFalse);
      final recycled = await recycleB
          .list(recursive: true)
          .where((entity) => entity is File)
          .toList();
      expect(recycled, isNotEmpty);
    },
  );

  test(
    'skips excluded directories, oversized files, and session copies',
    () async {
      await write(contentA, 'upload/small.txt', 'ok');
      await write(contentA, 'upload/big.bin', 'x' * 100);
      await write(contentA, 'upload/node_modules/x.txt', 'ignored');
      await write(contentA, 'sessions/s1/attachments/x.txt', 'ignored');
      await write(contentA, 'sessions/s1/outputs/result.txt', 'kept');

      final result = await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
        maxFileBytes: 10,
      );

      expect(result.pushed, 2);
      expect(result.skipped, 1);
      final objects = remote.objects.keys.where(
        (object) => object.contains('/objects/'),
      );
      expect(objects.any((object) => object.contains('node_modules')), isFalse);
      expect(objects.any((object) => object.contains('attachments')), isFalse);
      expect(baselineA.baseline?.skipped['upload/big.bin'], 'too_large');
    },
  );

  test(
    'merges and retries when the remote index changed concurrently',
    () async {
      remote = _ConflictingRemote();
      await write(contentA, 'upload/a.txt', 'hello');

      final result = await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
      );

      expect(result.pushed, 1);
      final index = SyncFileIndex.fromJson(
        Map<String, Object?>.from(
          jsonDecode(utf8.decode(remote.objects[SyncFileIndex.remoteKey]!))
              as Map,
        ),
      );
      expect(
        index.files.keys,
        containsAll(<String>['upload/a.txt', 'upload/other.txt']),
      );
    },
  );

  test(
    'keeps deletion-referenced objects and cleans expired orphans',
    () async {
      await write(contentA, 'upload/a.txt', 'hello');
      await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
      );
      expect(
        remote.objects.keys.where(
          (object) => object.startsWith('sync/files/objects/'),
        ),
        isNotEmpty,
      );

      final deletedAt = DateTime.utc(2026, 12, 19);
      await File('${contentA.path}/upload/a.txt').delete();
      await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
        clock: () => deletedAt,
      );
      expect(
        remote.objects.keys.where(
          (object) => object.startsWith('sync/files/objects/'),
        ),
        isNotEmpty,
      );

      await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
        clock: () => deletedAt.add(const Duration(days: 31)),
      );
      expect(
        remote.objects.keys.where(
          (object) => object.startsWith('sync/files/objects/'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'first-enable conflict keeps the newer local file and saves the remote one',
    () async {
      final conflicts = Directory('${root.path}/conflicts');
      await write(contentB, 'upload/a.txt', 'remote older');
      await File(
        '${contentB.path}/upload/a.txt',
      ).setLastModified(DateTime.utc(2026, 12, 19, 10));
      await run(
        contentB,
        Directory('${root.path}/workB'),
        baselineB,
        'device-b',
      );

      await write(contentA, 'upload/a.txt', 'local newer');
      await File(
        '${contentA.path}/upload/a.txt',
      ).setLastModified(DateTime.utc(2026, 12, 19, 11));
      final result = await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
        conflictCopies: conflicts,
      );

      expect(result.conflicts, 1);
      expect(
        await File('${contentA.path}/upload/a.txt').readAsString(),
        'local newer',
      );
      final saved = (await conflicts.list(recursive: true).toList())
          .whereType<File>()
          .toList();
      expect(
        saved.any((file) => file.readAsStringSync() == 'remote older'),
        isTrue,
      );
    },
  );

  test(
    'first-enable conflict pulls the newer remote file and saves the local one',
    () async {
      final conflicts = Directory('${root.path}/conflicts');
      await write(contentB, 'upload/a.txt', 'remote newer');
      await File(
        '${contentB.path}/upload/a.txt',
      ).setLastModified(DateTime.utc(2026, 12, 19, 12));
      await run(
        contentB,
        Directory('${root.path}/workB'),
        baselineB,
        'device-b',
      );

      await write(contentA, 'upload/a.txt', 'local older');
      await File(
        '${contentA.path}/upload/a.txt',
      ).setLastModified(DateTime.utc(2026, 12, 19, 10));
      final result = await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
        conflictCopies: conflicts,
      );

      expect(result.conflicts, 1);
      expect(
        await File('${contentA.path}/upload/a.txt').readAsString(),
        'remote newer',
      );
      final saved = (await conflicts.list(recursive: true).toList())
          .whereType<File>()
          .toList();
      expect(
        saved.any((file) => file.readAsStringSync() == 'local older'),
        isTrue,
      );
    },
  );

  test('pullPaths downloads a missing referenced file immediately', () async {
    await write(contentA, 'upload/a.png', 'image bytes');
    await run(contentA, Directory('${root.path}/workA'), baselineA, 'device-a');
    final existing = File('${contentB.path}/upload/keep.png');
    await existing.writeAsString('keep');

    final pulled = await SyncFileEngine.pullPaths(
      reader: remote,
      contentRoot: contentB,
      scope: const BackupScope(),
      paths: ['upload/a.png', 'upload/keep.png', 'upload/unknown.png'],
      workDirectory: Directory('${root.path}/workPull'),
    );

    expect(pulled, 1);
    expect(
      await File('${contentB.path}/upload/a.png').readAsString(),
      'image bytes',
    );
    expect(await existing.readAsString(), 'keep');
  });

  test('cancel stops pushing and the next round resumes', () async {
    await write(contentA, 'upload/a.txt', 'one');
    await write(contentA, 'upload/b.txt', 'two');
    var checks = 0;
    final cancelled = await run(
      contentA,
      Directory('${root.path}/workCancel1'),
      baselineA,
      'device-a',
      isCancelled: () {
        checks += 1;
        return checks > 1;
      },
    );
    expect(cancelled.cancelled, isTrue);
    expect(cancelled.pushed, 1);
    expect(baselineA.baseline?.files.keys, ['upload/a.txt']);

    final resumed = await run(
      contentA,
      Directory('${root.path}/workCancel2'),
      baselineA,
      'device-a',
    );
    expect(resumed.cancelled, isFalse);
    expect(resumed.pushed, 1);
    expect(
      baselineA.baseline?.files.keys,
      unorderedEquals(['upload/a.txt', 'upload/b.txt']),
    );
  });

  test('only scans the selected file categories', () async {
    await write(contentA, 'upload/a.txt', 'ok');
    await write(contentA, 'generations/b.png', 'png');

    final result = await run(
      contentA,
      Directory('${root.path}/workA'),
      baselineA,
      'device-a',
      scope: const BackupScope(excluded: {BackupCategory.creations}),
    );

    expect(result.pushed, 1);
    final objects = remote.objects.keys.where(
      (object) => object.contains('/objects/'),
    );
    expect(objects.any((object) => object.contains('upload/a.txt')), isTrue);
    expect(objects.any((object) => object.contains('generations/')), isFalse);
  });

  test(
    'rebuilds the remote index when it is missing but a baseline exists',
    () async {
      baselineA.baseline = SyncFileBaseline(
        backendKey: 'test-backend',
        deviceId: 'device-a',
        indexVersion: 5,
      );
      await write(contentA, 'upload/a.txt', 'hello');

      final result = await run(
        contentA,
        Directory('${root.path}/workA'),
        baselineA,
        'device-a',
      );

      expect(result.pushed, 1);
      expect(remote.objects.containsKey(SyncFileIndex.remoteKey), isTrue);
      expect(baselineA.baseline?.indexVersion, 1);
    },
  );

  test(
    'stops when the remote index is older than the local baseline',
    () async {
      baselineA.baseline = SyncFileBaseline(
        backendKey: 'test-backend',
        deviceId: 'device-a',
        indexVersion: 5,
      );
      remote.objects[SyncFileIndex.remoteKey] = utf8.encode(
        jsonEncode(SyncFileIndex(version: 1).toJson()),
      );
      await write(contentA, 'upload/a.txt', 'hello');

      await expectLater(
        run(contentA, Directory('${root.path}/workA'), baselineA, 'device-a'),
        throwsA(
          isA<SyncFileException>().having(
            (error) => error.reason,
            'reason',
            'index_rollback',
          ),
        ),
      );
    },
  );

  test('a second run with no changes pushes nothing', () async {
    await write(contentA, 'upload/a.txt', 'hello');
    await run(contentA, Directory('${root.path}/workA'), baselineA, 'device-a');

    final again = await run(
      contentA,
      Directory('${root.path}/workA'),
      baselineA,
      'device-a',
    );

    expect(again.pushed, 0);
    expect(again.pulled, 0);
    expect(again.deleted, 0);
  });
}
