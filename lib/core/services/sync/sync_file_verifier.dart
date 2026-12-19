import 'dart:convert';
import 'dart:io';

import '../../models/backup_scope.dart';
import 'sync_file_index.dart';
import 'sync_file_scanner.dart';
import 'sync_object_reader.dart';

enum SyncFileVerifyMode { remote, local }

final class SyncFileVerifyResult {
  SyncFileVerifyResult({
    required this.mode,
    required this.checkedFiles,
    required Iterable<String> sizeMismatch,
    required Iterable<String> missing,
    required Iterable<String> extra,
  }) : sizeMismatch = List<String>.unmodifiable(sizeMismatch.toList()..sort()),
       missing = List<String>.unmodifiable(missing.toList()..sort()),
       extra = List<String>.unmodifiable(extra.toList()..sort());

  final SyncFileVerifyMode mode;
  final int checkedFiles;
  final List<String> sizeMismatch;
  final List<String> missing;
  final List<String> extra;

  bool get ok => sizeMismatch.isEmpty && missing.isEmpty && extra.isEmpty;
}

/// Verifies cloud or local incremental file data against the remote index.
///
/// Two modes:
/// - [SyncFileVerifyMode.remote]: every index entry's object must exist and
///   have the recorded byte size; unreferenced objects are extra.
/// - [SyncFileVerifyMode.local]: local files in scope are compared with the
///   index by existence and byte size; files absent from the index are extra.
final class SyncFileVerifier {
  SyncFileVerifier._();

  static Future<SyncFileVerifyResult> verifyRemote({
    required SyncObjectReader reader,
  }) async {
    final index = await _readIndex(reader);
    final objects = <String, SyncObjectInfo>{
      for (final object in await reader.list('sync/files/objects/'))
        object.key: object,
    };
    final referenced = <String>{
      for (final entry in index.files.values) entry.objectKey,
      for (final deletion in index.deletions.values)
        if (deletion.objectKey != null) deletion.objectKey!,
    };
    final sizeMismatch = <String>[];
    final missing = <String>[];
    for (final entry in index.files.values) {
      final object = objects[entry.objectKey];
      if (object == null) {
        missing.add(entry.path);
      } else if (object.size != entry.size) {
        sizeMismatch.add(entry.path);
      }
    }
    final extra = <String>[
      for (final key in objects.keys)
        if (!referenced.contains(key)) key,
    ];
    return SyncFileVerifyResult(
      mode: SyncFileVerifyMode.remote,
      checkedFiles: index.files.length,
      sizeMismatch: sizeMismatch,
      missing: missing,
      extra: extra,
    );
  }

  static Future<SyncFileVerifyResult> verifyLocal({
    required SyncObjectReader reader,
    required Directory contentRoot,
    required BackupScope scope,
    bool windowsRules = false,
    int maxFileBytes = SyncFileScanner.maxFileBytes,
  }) async {
    final index = await _readIndex(reader);
    final allowedRoots = scope.assetRoots;
    final scan = await SyncFileScanner.scan(
      root: contentRoot,
      allowedRoots: allowedRoots,
      windowsRules: windowsRules,
      maxFileBytes: maxFileBytes,
    );
    final localSizes = <String, int>{
      for (final entry in scan.files) entry.path: entry.size,
    };
    final sizeMismatch = <String>[];
    final missing = <String>[];
    var checked = 0;
    for (final entry in index.files.values) {
      if (!_inScope(entry.path, allowedRoots)) continue;
      checked += 1;
      final localSize = localSizes[entry.path];
      if (localSize == null) {
        missing.add(entry.path);
      } else if (localSize != entry.size) {
        sizeMismatch.add(entry.path);
      }
    }
    final extra = <String>[
      for (final path in localSizes.keys)
        if (!index.files.containsKey(path)) path,
    ];
    return SyncFileVerifyResult(
      mode: SyncFileVerifyMode.local,
      checkedFiles: checked,
      sizeMismatch: sizeMismatch,
      missing: missing,
      extra: extra,
    );
  }

  static bool _inScope(String path, Set<String> allowedRoots) {
    final segments = path.split('/');
    if (segments.isEmpty || !allowedRoots.contains(segments.first)) {
      return false;
    }
    if (segments.any(SyncFileScanner.excludedDirectories.contains)) {
      return false;
    }
    if (segments.length >= 3 &&
        segments[0] == 'sessions' &&
        segments[2] == 'attachments') {
      return false;
    }
    return true;
  }

  static Future<SyncFileIndex> _readIndex(SyncObjectReader reader) async {
    final raw = await reader.get(SyncFileIndex.remoteKey);
    if (raw == null) return SyncFileIndex();
    try {
      final decoded = jsonDecode(utf8.decode(raw));
      if (decoded is! Map) throw const FormatException('file_index');
      return SyncFileIndex.fromJson(Map<String, Object?>.from(decoded));
    } on FormatException {
      return SyncFileIndex();
    }
  }
}
