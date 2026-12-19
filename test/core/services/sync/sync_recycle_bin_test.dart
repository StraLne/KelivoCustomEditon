import 'dart:io';

import 'package:Kelivo/core/services/sync/sync_recycle_bin.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late Directory content;
  late SyncRecycleBin bin;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kelivo_recycle_');
    content = Directory('${root.path}/content');
    await Directory('${content.path}/upload').create(recursive: true);
    bin = SyncRecycleBin(Directory('${root.path}/recycle'));
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('moves a deleted file into the bin and lists it', () async {
    final file = File('${content.path}/upload/a.txt');
    await file.writeAsString('hello');
    final now = DateTime.utc(2026, 12, 19, 12);

    await bin.move(file, 'upload/a.txt', now: now);

    expect(await file.exists(), isFalse);
    final entries = await bin.list();
    expect(entries, hasLength(1));
    expect(entries.single.path, 'upload/a.txt');
    expect(entries.single.size, 5);
    expect(
      entries.single.expiresAtMs,
      now.millisecondsSinceEpoch + SyncRecycleBin.retention.inMilliseconds,
    );
  });

  test('restores a deleted file to its original path', () async {
    final file = File('${content.path}/upload/a.txt');
    await file.writeAsString('hello');
    await bin.move(file, 'upload/a.txt', now: DateTime.utc(2026, 12, 19));
    final entry = (await bin.list()).single;

    final restored = await bin.restore(entry.id, content);

    expect(restored, isTrue);
    expect(await File('${content.path}/upload/a.txt').readAsString(), 'hello');
    expect(await bin.list(), isEmpty);
  });

  test('refuses to overwrite an existing destination on restore', () async {
    final file = File('${content.path}/upload/a.txt');
    await file.writeAsString('old');
    await bin.move(file, 'upload/a.txt', now: DateTime.utc(2026, 12, 19));
    await File('${content.path}/upload/a.txt').writeAsString('new');
    final entry = (await bin.list()).single;

    final restored = await bin.restore(entry.id, content);

    expect(restored, isFalse);
    expect(await File('${content.path}/upload/a.txt').readAsString(), 'new');
  });

  test('prunes entries older than 14 days', () async {
    final file = File('${content.path}/upload/a.txt');
    await file.writeAsString('hello');
    final deletedAt = DateTime.utc(2026, 12, 1);
    await bin.move(file, 'upload/a.txt', now: deletedAt);

    expect(
      await bin.pruneExpired(now: deletedAt.add(const Duration(days: 13))),
      0,
    );
    expect(await bin.list(), hasLength(1));

    expect(
      await bin.pruneExpired(now: deletedAt.add(const Duration(days: 15))),
      1,
    );
    expect(await bin.list(), isEmpty);
  });
}
