import 'dart:io';

import 'package:Kelivo/core/models/backup_scope.dart';
import 'package:Kelivo/core/services/sync/sync_file_engine.dart';
import 'package:Kelivo/core/services/sync/sync_file_index.dart';
import 'package:Kelivo/core/services/sync/sync_file_verifier.dart';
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
  late Directory root;
  late Directory content;
  late _MemoryRemote remote;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kelivo_verify_');
    content = Directory('${root.path}/content');
    await Directory('${content.path}/upload').create(recursive: true);
    await File('${content.path}/upload/a.txt').writeAsString('hello');
    await File('${content.path}/upload/b.txt').writeAsString('world');
    remote = _MemoryRemote();
    await SyncFileEngine.run(
      reader: remote,
      writer: remote,
      contentRoot: content,
      scope: const BackupScope(),
      backendKey: 'backend',
      deviceId: 'device-a',
      baselineStore: _MemoryBaselineStore(),
      workDirectory: Directory('${root.path}/push'),
    );
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('reports ok for matching remote and local data', () async {
    final remoteResult = await SyncFileVerifier.verifyRemote(reader: remote);
    final localResult = await SyncFileVerifier.verifyLocal(
      reader: remote,
      contentRoot: content,
      scope: const BackupScope(),
    );

    expect(remoteResult.ok, isTrue);
    expect(remoteResult.checkedFiles, 2);
    expect(localResult.ok, isTrue);
    expect(localResult.checkedFiles, 2);
  });

  test(
    'remote mode reports size mismatch, missing and extra objects',
    () async {
      final index = await SyncFileEngine.readRemoteIndex(remote);
      final a = index.files['upload/a.txt']!;
      final b = index.files['upload/b.txt']!;
      remote.objects[a.objectKey] = [1];
      remote.objects.remove(b.objectKey);
      remote.objects['sync/files/objects/upload/extra'] = [4];

      final result = await SyncFileVerifier.verifyRemote(reader: remote);

      expect(result.sizeMismatch, ['upload/a.txt']);
      expect(result.missing, ['upload/b.txt']);
      expect(result.extra, ['sync/files/objects/upload/extra']);
    },
  );

  test('local mode reports size mismatch, missing and extra files', () async {
    await File('${content.path}/upload/a.txt').writeAsString('changed!');
    await File('${content.path}/upload/b.txt').delete();
    await Directory('${content.path}/images').create(recursive: true);
    await File('${content.path}/images/extra.png').writeAsString('extra');

    final result = await SyncFileVerifier.verifyLocal(
      reader: remote,
      contentRoot: content,
      scope: const BackupScope(),
    );

    expect(result.sizeMismatch, ['upload/a.txt']);
    expect(result.missing, ['upload/b.txt']);
    expect(result.extra, contains('images/extra.png'));
  });
}
