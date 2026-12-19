import 'dart:io';

import 'package:path/path.dart' as p;

final class SyncFileScanEntry {
  const SyncFileScanEntry({
    required this.path,
    required this.size,
    required this.mtimeMs,
  });

  final String path;
  final int size;
  final int mtimeMs;
}

final class SyncFileScanSkip {
  const SyncFileScanSkip({required this.path, required this.reason});

  final String path;
  final String reason;
}

final class SyncFileRootTotals {
  const SyncFileRootTotals({required this.bytes, required this.files});

  final int bytes;
  final int files;
}

final class SyncFileScanTotals {
  const SyncFileScanTotals({
    required this.totalBytes,
    required this.totalFiles,
    required this.byRoot,
    required this.skippedLarge,
  });

  final int totalBytes;
  final int totalFiles;
  final Map<String, SyncFileRootTotals> byRoot;
  final int skippedLarge;

  int bytesForRoots(Iterable<String> roots) =>
      roots.fold(0, (sum, root) => sum + (byRoot[root]?.bytes ?? 0));

  int filesForRoots(Iterable<String> roots) =>
      roots.fold(0, (sum, root) => sum + (byRoot[root]?.files ?? 0));
}

final class SyncFileScanResult {
  const SyncFileScanResult({required this.files, required this.skipped});

  final List<SyncFileScanEntry> files;
  final List<SyncFileScanSkip> skipped;
}

/// Scans the selected asset roots under [root].
final class SyncFileScanner {
  SyncFileScanner._();

  static const maxFileBytes = 50 * 1024 * 1024;

  static const excludedDirectories = <String>{
    'node_modules',
    '.git',
    '__pycache__',
    '.venv',
    'venv',
    'build',
    'dist',
    '.dart_tool',
    'target',
  };

  static const _reservedNames = <String>{
    'CON',
    'PRN',
    'AUX',
    'NUL',
    'COM1',
    'COM2',
    'COM3',
    'COM4',
    'COM5',
    'COM6',
    'COM7',
    'COM8',
    'COM9',
    'LPT1',
    'LPT2',
    'LPT3',
    'LPT4',
    'LPT5',
    'LPT6',
    'LPT7',
    'LPT8',
    'LPT9',
  };

  static final _illegalWindowsChars = RegExp(r'[<>:"|?*\x00-\x1f]');

  /// Measures selected roots with the same filters as [scan] but without
  /// reading file contents, for the first-upload size preview.
  static Future<SyncFileScanTotals> measure({
    required Directory root,
    required Set<String> allowedRoots,
    bool windowsRules = false,
    int maxFileBytes = SyncFileScanner.maxFileBytes,
  }) async {
    final byRoot = <String, SyncFileRootTotals>{};
    var totalBytes = 0;
    var totalFiles = 0;
    var skippedLarge = 0;
    if (!await root.exists()) {
      return const SyncFileScanTotals(
        totalBytes: 0,
        totalFiles: 0,
        byRoot: <String, SyncFileRootTotals>{},
        skippedLarge: 0,
      );
    }
    for (final allowed in allowedRoots) {
      final directory = Directory(p.join(root.path, allowed));
      var rootBytes = 0;
      var rootFiles = 0;
      if (await directory.exists()) {
        await for (final entity in directory.list(
          recursive: true,
          followLinks: false,
        )) {
          final relative = p
              .relative(entity.path, from: root.path)
              .replaceAll('\\', '/');
          final segments = relative.split('/');
          if (segments.isEmpty) continue;
          if (entity is Link) continue;
          if (entity is! File) continue;
          if (segments.any(excludedDirectories.contains)) continue;
          if (segments.length >= 3 &&
              segments[0] == 'sessions' &&
              segments[2] == 'attachments') {
            continue;
          }
          if (windowsRules && windowsNameProblem(segments) != null) continue;
          final stat = await entity.stat();
          if (stat.size > maxFileBytes) {
            skippedLarge += 1;
            continue;
          }
          rootBytes += stat.size;
          rootFiles += 1;
        }
      }
      byRoot[allowed] = SyncFileRootTotals(bytes: rootBytes, files: rootFiles);
      totalBytes += rootBytes;
      totalFiles += rootFiles;
    }
    return SyncFileScanTotals(
      totalBytes: totalBytes,
      totalFiles: totalFiles,
      byRoot: Map<String, SyncFileRootTotals>.unmodifiable(byRoot),
      skippedLarge: skippedLarge,
    );
  }

  /// Scans selected roots without reading file contents: change detection is
  /// based on size and mtime only.
  static Future<SyncFileScanResult> scan({
    required Directory root,
    required Set<String> allowedRoots,
    bool windowsRules = false,
    int maxFileBytes = SyncFileScanner.maxFileBytes,
  }) async {
    if (!await root.exists()) {
      return const SyncFileScanResult(
        files: <SyncFileScanEntry>[],
        skipped: <SyncFileScanSkip>[],
      );
    }

    final files = <SyncFileScanEntry>[];
    final skipped = <SyncFileScanSkip>[];

    for (final allowed in allowedRoots) {
      final directory = Directory(p.join(root.path, allowed));
      if (!await directory.exists()) continue;

      await for (final entity in directory.list(
        recursive: true,
        followLinks: false,
      )) {
        final relative = p
            .relative(entity.path, from: root.path)
            .replaceAll('\\', '/');
        final segments = relative.split('/');
        if (segments.isEmpty) continue;

        if (entity is Link) {
          skipped.add(SyncFileScanSkip(path: relative, reason: 'symlink'));
          continue;
        }
        if (entity is! File) continue;
        if (segments.any(excludedDirectories.contains)) continue;
        if (segments.length >= 3 &&
            segments[0] == 'sessions' &&
            segments[2] == 'attachments') {
          continue;
        }
        if (windowsRules) {
          final reason = windowsNameProblem(segments);
          if (reason != null) {
            skipped.add(SyncFileScanSkip(path: relative, reason: reason));
            continue;
          }
        }

        final stat = await entity.stat();
        if (stat.size > maxFileBytes) {
          skipped.add(SyncFileScanSkip(path: relative, reason: 'too_large'));
          continue;
        }
        files.add(
          SyncFileScanEntry(
            path: relative,
            size: stat.size,
            mtimeMs: stat.modified.millisecondsSinceEpoch,
          ),
        );
      }
    }

    if (windowsRules) {
      final conflicts = caseConflictPaths(files.map((entry) => entry.path));
      if (conflicts.isNotEmpty) {
        files.removeWhere((entry) {
          if (!conflicts.contains(entry.path)) return false;
          skipped.add(
            SyncFileScanSkip(path: entry.path, reason: 'case_conflict'),
          );
          return true;
        });
      }
    }

    files.sort((left, right) => left.path.compareTo(right.path));
    skipped.sort((left, right) => left.path.compareTo(right.path));
    return SyncFileScanResult(files: files, skipped: skipped);
  }

  /// Paths that collide case-insensitively; the first in sorted order wins.
  static Set<String> caseConflictPaths(Iterable<String> paths) {
    final ordered = paths.toList()..sort();
    final seen = <String>{};
    final conflicts = <String>{};
    for (final path in ordered) {
      if (!seen.add(path.toLowerCase())) conflicts.add(path);
    }
    return conflicts;
  }

  static String? windowsNameProblem(List<String> segments) {
    for (final segment in segments) {
      if (segment.isEmpty) return 'windows_name';
      if (_illegalWindowsChars.hasMatch(segment)) return 'windows_name';
      if (segment.endsWith(' ') || segment.endsWith('.')) {
        return 'windows_name';
      }
      final base = segment.split('.').first.toUpperCase();
      if (_reservedNames.contains(base)) return 'windows_name';
    }
    return null;
  }
}
