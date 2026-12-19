import 'dart:io';

import 'package:path/path.dart' as p;

final class SyncRecycleEntry {
  const SyncRecycleEntry({
    required this.id,
    required this.path,
    required this.deletedAtMs,
    required this.expiresAtMs,
    required this.size,
    required this.file,
  });

  final String id;
  final String path;
  final int deletedAtMs;
  final int expiresAtMs;
  final int size;
  final File file;

  bool isExpired(DateTime now) =>
      expiresAtMs <= now.toUtc().millisecondsSinceEpoch;
}

/// Local 14-day recycle bin for files deleted by remote sync.
final class SyncRecycleBin {
  const SyncRecycleBin(this.directory);

  static const retention = Duration(days: 14);

  final Directory directory;

  Future<void> move(File source, String relativePath, {DateTime? now}) async {
    final deletedAt = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    final target = File(p.join(directory.path, '$deletedAt', relativePath));
    await target.parent.create(recursive: true);
    try {
      await source.rename(target.path);
    } on FileSystemException {
      await source.copy(target.path);
      await source.delete();
    }
  }

  Future<List<SyncRecycleEntry>> list() async {
    if (!await directory.exists()) return const <SyncRecycleEntry>[];
    final entries = <SyncRecycleEntry>[];
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! File) continue;
      final relative = p
          .relative(entity.path, from: directory.path)
          .replaceAll('\\', '/');
      final segments = relative.split('/');
      if (segments.length < 2) continue;
      final deletedAt = int.tryParse(segments.first);
      if (deletedAt == null) continue;
      final stat = await entity.stat();
      entries.add(
        SyncRecycleEntry(
          id: relative,
          path: segments.sublist(1).join('/'),
          deletedAtMs: deletedAt,
          expiresAtMs: deletedAt + retention.inMilliseconds,
          size: stat.size,
          file: File(entity.path),
        ),
      );
    }
    entries.sort(
      (left, right) => right.deletedAtMs.compareTo(left.deletedAtMs),
    );
    return entries;
  }

  Future<bool> restore(String id, Directory contentRoot) async {
    final segments = id.split('/');
    if (segments.length < 2 ||
        segments.any((segment) => segment.isEmpty || segment == '..')) {
      return false;
    }
    final source = File(p.join(directory.path, id));
    if (!await source.exists()) return false;
    final relative = segments.sublist(1).join('/');
    final target = File(p.join(contentRoot.path, relative));
    if (await target.exists()) return false;
    await target.parent.create(recursive: true);
    try {
      await source.rename(target.path);
    } on FileSystemException {
      await source.copy(target.path);
      await source.delete();
    }
    await _cleanupEmptyParents(source.parent);
    return true;
  }

  Future<int> pruneExpired({DateTime? now}) async {
    final cutoff = (now ?? DateTime.now()).toUtc().millisecondsSinceEpoch;
    var removed = 0;
    for (final entry in await list()) {
      if (entry.expiresAtMs > cutoff) continue;
      try {
        await entry.file.delete();
        removed += 1;
      } catch (_) {
        // Best-effort cleanup.
      }
      await _cleanupEmptyParents(entry.file.parent);
    }
    return removed;
  }

  Future<void> _cleanupEmptyParents(Directory start) async {
    var current = start;
    while (p.isWithin(directory.path, current.path)) {
      if (!await current.exists()) break;
      if (await current.list().isEmpty == false) break;
      await current.delete();
      current = current.parent;
    }
  }
}
