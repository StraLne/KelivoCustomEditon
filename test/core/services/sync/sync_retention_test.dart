import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_object_writer.dart';
import 'package:Kelivo/core/services/sync/sync_retention.dart';
import 'package:flutter_test/flutter_test.dart';

final class _MemoryRemote implements SyncObjectReader, SyncObjectWriter {
  final Map<String, List<int>> objects = <String, List<int>>{};
  final Map<String, DateTime?> modified = <String, DateTime?>{};
  final List<String> deleted = <String>[];

  @override
  Future<List<int>?> get(String key) async => objects[key];

  @override
  Future<List<SyncObjectInfo>> list(String prefix) async {
    return <SyncObjectInfo>[
      for (final entry in objects.entries)
        if (entry.key.startsWith(prefix))
          SyncObjectInfo(
            key: entry.key,
            size: entry.value.length,
            lastModified: modified[entry.key],
          ),
    ];
  }

  @override
  Future<void> getFile(String key, File destination) async {
    final bytes = objects[key];
    if (bytes == null) throw StateError('missing');
    await destination.writeAsBytes(bytes);
  }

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
    deleted.add(key);
  }
}

void main() {
  final now = DateTime.utc(2026, 12, 19);
  final old = now.subtract(const Duration(days: 31));
  final recent = now.subtract(const Duration(days: 2));

  test('prunes expired ops and records the pruned-through marker', () async {
    final remote = _MemoryRemote();
    remote.objects['sync/ops/device-a/1-5.json'] = [1];
    remote.modified['sync/ops/device-a/1-5.json'] = old;
    remote.objects['sync/ops/device-a/6-10.json'] = [2];
    remote.modified['sync/ops/device-a/6-10.json'] = recent;
    remote.objects['sync/ops/device-b/1-2.json'] = [3];
    remote.modified['sync/ops/device-b/1-2.json'] = old;

    final deleted = await SyncOpsRetention.prune(
      reader: remote,
      writer: remote,
      now: now,
    );

    expect(deleted, 2);
    expect(remote.objects.containsKey('sync/ops/device-a/1-5.json'), isFalse);
    expect(remote.objects.containsKey('sync/ops/device-b/1-2.json'), isFalse);
    expect(remote.objects.containsKey('sync/ops/device-a/6-10.json'), isTrue);
    final marker = jsonDecode(
      utf8.decode(remote.objects[SyncOpsRetention.markerKey]!),
    );
    expect(marker, {'device-a': 5, 'device-b': 2});
    expect(remote.deleted, isNot(contains(SyncOpsRetention.markerKey)));
  });

  test(
    'keeps objects without a modification time and never lowers marker',
    () async {
      final remote = _MemoryRemote();
      await remote.put(
        SyncOpsRetention.markerKey,
        utf8.encode(jsonEncode({'device-a': 9})),
      );
      remote.objects['sync/ops/device-a/1-4.json'] = [1];
      remote.modified['sync/ops/device-a/1-4.json'] = old;
      remote.objects['sync/ops/device-c/1-1.json'] = [2];
      remote.modified['sync/ops/device-c/1-1.json'] = null;

      await SyncOpsRetention.prune(reader: remote, writer: remote, now: now);

      expect(remote.objects.containsKey('sync/ops/device-c/1-1.json'), isTrue);
      final marker = jsonDecode(
        utf8.decode(remote.objects[SyncOpsRetention.markerKey]!),
      );
      expect(marker, {'device-a': 9});
    },
  );

  test('returns zero without writing a marker when nothing expired', () async {
    final remote = _MemoryRemote();
    remote.objects['sync/ops/device-a/1-1.json'] = [1];
    remote.modified['sync/ops/device-a/1-1.json'] = recent;

    final deleted = await SyncOpsRetention.prune(
      reader: remote,
      writer: remote,
      now: now,
    );

    expect(deleted, 0);
    expect(remote.objects.containsKey(SyncOpsRetention.markerKey), isFalse);
  });
}
