import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../models/backup_scope.dart';
import '../workspace/workspace_activity.dart';
import '../workspace/workspace_file_coordinator.dart';
import 'sync_file_index.dart';
import 'sync_file_scanner.dart';
import 'sync_object_reader.dart';
import 'sync_object_writer.dart';
import 'sync_recycle_bin.dart';

final class SyncFileException implements Exception {
  const SyncFileException(this.reason, [this.detail]);

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'sync_file_failed:$reason${detail == null ? '' : ':$detail'}';
}

final class SyncFileRunResult {
  const SyncFileRunResult({
    required this.pushed,
    required this.pulled,
    required this.deleted,
    required this.skipped,
    this.conflicts = 0,
    this.cancelled = false,
  });

  final int pushed;
  final int pulled;
  final int deleted;
  final int skipped;
  final int conflicts;
  final bool cancelled;

  bool get changed => pushed + pulled + deleted > 0;
}

/// Plaintext file-level sync driven by size + mtime comparison. File contents
/// are never read locally; objects are named by path,
/// mtime and the uploading device prefix so new content never overwrites old
/// objects.
final class SyncFileEngine {
  SyncFileEngine._();

  static Future<SyncFileRunResult> run({
    required SyncObjectReader reader,
    required SyncObjectWriter writer,
    required Directory contentRoot,
    required BackupScope scope,
    required String backendKey,
    required String deviceId,
    required SyncFileBaselineStore baselineStore,
    required Directory workDirectory,
    Directory? recycleBin,
    Directory? conflictCopies,
    bool windowsRules = false,
    int maxFileBytes = SyncFileScanner.maxFileBytes,
    DateTime Function()? clock,
    bool Function()? isCancelled,
  }) async {
    await workDirectory.create(recursive: true);
    var cancelled = false;
    final remoteIndex = await _readIndexOrNull(reader);
    var baseline = await baselineStore.read();
    if (baseline != null &&
        (baseline.deviceId != deviceId || baseline.backendKey != backendKey)) {
      baseline = null;
    }
    if (remoteIndex == null && baseline != null) {
      // The remote index disappeared while this device still has a baseline:
      // treat it as a remote reset and rebuild by pushing local files again.
      baseline = null;
    }
    var index = remoteIndex ?? SyncFileIndex();
    baseline ??= SyncFileBaseline(backendKey: backendKey, deviceId: deviceId);
    if (baseline.indexVersion > 0 && index.version < baseline.indexVersion) {
      throw const SyncFileException('index_rollback');
    }

    final allowedRoots = scope.assetRoots;
    final scan = await SyncFileScanner.scan(
      root: contentRoot,
      allowedRoots: allowedRoots,
      windowsRules: windowsRules,
      maxFileBytes: maxFileBytes,
    );
    final localByPath = <String, SyncFileScanEntry>{
      for (final entry in scan.files) entry.path: entry,
    };
    final skippedByPath = <String, SyncFileScanSkip>{
      for (final skip in scan.skipped) skip.path: skip,
    };
    final nowMs = (clock ?? DateTime.now)().toUtc().millisecondsSinceEpoch;
    final now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
    final bin = recycleBin == null ? null : SyncRecycleBin(recycleBin);
    if (bin != null) await bin.pruneExpired(now: now);

    bool inScope(String path) => _inScope(path, allowedRoots);

    var indexDirty = false;
    var pushed = 0;
    var pulled = 0;
    var deleted = 0;
    var conflicts = 0;
    var tempCounter = 0;
    var skippedChanged = false;
    final changedFiles = <String, SyncFileIndexEntry>{};
    final changedDeletions = <String, SyncFileDeletion>{};
    final busyWorkspaces = <String, bool>{};
    final busySkips = <String, SyncFileSkip>{};

    void markWorkspaceBusy(String path) {
      busySkips[path] = SyncFileSkip(
        path: path,
        reason: 'workspace_busy',
        atMs: nowMs,
      );
    }

    Future<bool> isWorkspaceBusy(String path) async {
      final segments = path.split('/');
      if (segments.length < 2 || segments[0] != 'workspaces') return false;
      final workspaceId = segments[1];
      final cached = busyWorkspaces[workspaceId];
      if (cached != null) {
        if (cached) markWorkspaceBusy(path);
        return cached;
      }
      final workspaceRoot = p.join(contentRoot.path, 'workspaces', workspaceId);
      final busy =
          WorkspaceActivity.isBusy(workspaceRoot) ||
          await WorkspaceFileCoordinator.isLocked(workspaceRoot);
      busyWorkspaces[workspaceId] = busy;
      if (busy) markWorkspaceBusy(path);
      return busy;
    }

    // Push local additions and modifications concurrently (4 workers).
    final pushJobs = <_FilePushJob>[];
    for (final local in scan.files) {
      if (await isWorkspaceBusy(local.path)) continue;
      final remote = index.files[local.path];
      final base = baseline.files[local.path];
      var conflict = false;
      if (remote != null) {
        if (_sameFile(
          size: local.size,
          mtimeMs: local.mtimeMs,
          otherSize: remote.size,
          otherMtimeMs: remote.mtimeMs,
        )) {
          continue;
        }
        if (base != null &&
            _sameFile(
              size: base.size,
              mtimeMs: base.mtimeMs,
              otherSize: local.size,
              otherMtimeMs: local.mtimeMs,
            )) {
          // Local unchanged while the remote changed: the pull pass updates it.
          continue;
        }
        if (base == null) {
          conflict = true;
          if (remote.mtimeMs > local.mtimeMs) {
            // Remote is newer; the pull pass keeps it and preserves local.
            continue;
          }
        }
      }
      final deletion = index.deletions[local.path];
      if (remote == null && deletion != null) {
        if (base != null &&
            _sameFile(
              size: base.size,
              mtimeMs: base.mtimeMs,
              otherSize: local.size,
              otherMtimeMs: local.mtimeMs,
            )) {
          // Remote deleted an unchanged local file; let deletion pass remove it.
          continue;
        }
      }

      final source = File(p.join(contentRoot.path, local.path));
      if (!await source.exists()) continue;
      if (conflict && remote != null && conflictCopies != null) {
        final remoteTemp = await _fetchToTemp(
          reader: reader,
          entry: remote,
          workDirectory: workDirectory,
          tempCounter: tempCounter++,
        );
        try {
          await _storeConflictCopy(
            conflictCopies,
            remote.path,
            remoteTemp,
            nowMs,
            tempCounter++,
          );
          conflicts += 1;
        } finally {
          if (await remoteTemp.exists()) await remoteTemp.delete();
        }
      }
      pushJobs.add(
        _FilePushJob(
          local: local,
          source: source,
          objectKey: _objectKey(local.path, local.mtimeMs, deviceId),
        ),
      );
    }

    var nextJob = 0;
    Object? firstPushError;
    StackTrace? firstPushErrorStack;
    Future<void> runPushWorker() async {
      while (true) {
        if (firstPushError != null) return;
        if (isCancelled?.call() == true) {
          cancelled = true;
          return;
        }
        if (nextJob >= pushJobs.length) return;
        final job = pushJobs[nextJob++];
        try {
          await writer.putFile(job.objectKey, job.source);
          final afterStat = await job.source.stat();
          if (afterStat.size != job.local.size ||
              afterStat.modified.millisecondsSinceEpoch != job.local.mtimeMs) {
            // The file changed while being uploaded; retry on the next round.
            continue;
          }
          job.completed = true;
        } catch (error, stack) {
          firstPushError ??= error;
          firstPushErrorStack ??= stack;
        }
      }
    }

    const maxConcurrentPushes = 4;
    if (pushJobs.isNotEmpty) {
      await Future.wait(<Future<void>>[
        for (var i = 0; i < maxConcurrentPushes && i < pushJobs.length; i++)
          runPushWorker(),
      ]);
    }
    if (firstPushError != null) {
      Error.throwWithStackTrace(firstPushError!, firstPushErrorStack!);
    }
    for (final job in pushJobs) {
      if (!job.completed) continue;
      index.version += 1;
      index.files[job.local.path] = SyncFileIndexEntry(
        path: job.local.path,
        size: job.local.size,
        mtimeMs: job.local.mtimeMs,
        objectKey: job.objectKey,
        version: index.version,
      );
      index.deletions.remove(job.local.path);
      index.skipped.remove(job.local.path);
      changedFiles[job.local.path] = index.files[job.local.path]!;
      changedDeletions.remove(job.local.path);
      indexDirty = true;
      pushed += 1;
    }

    // Local deletions become index deletion records (object retained).
    for (final path
        in cancelled ? const <String>[] : baseline.files.keys.toList()) {
      if (!inScope(path)) continue;
      if (localByPath.containsKey(path) || skippedByPath.containsKey(path)) {
        continue;
      }
      if (await isWorkspaceBusy(path)) continue;
      final removed = index.files.remove(path);
      if (removed != null) {
        index.version += 1;
        final deletion = SyncFileDeletion(
          path: path,
          deletedAtMs: nowMs,
          version: index.version,
          objectKey: removed.objectKey,
        );
        index.deletions[path] = deletion;
        changedDeletions[path] = deletion;
        changedFiles.remove(path);
        indexDirty = true;
        deleted += 1;
      }
    }

    // Pull remote additions and modifications.
    final remoteFiles = cancelled
        ? const <String, SyncFileIndexEntry>{}
        : Map<String, SyncFileIndexEntry>.from(index.files);
    for (final remote in remoteFiles.values) {
      if (isCancelled?.call() == true) {
        cancelled = true;
        break;
      }
      if (!inScope(remote.path)) continue;
      if (skippedByPath.containsKey(remote.path)) continue;
      if (await isWorkspaceBusy(remote.path)) continue;
      final local = localByPath[remote.path];
      if (local != null &&
          _sameFile(
            size: local.size,
            mtimeMs: local.mtimeMs,
            otherSize: remote.size,
            otherMtimeMs: remote.mtimeMs,
          )) {
        continue;
      }
      var conflict = false;
      if (local != null) {
        final base = baseline.files[remote.path];
        if (base == null) {
          if (remote.mtimeMs <= local.mtimeMs) continue;
          conflict = true;
        } else if (!_sameFile(
          size: base.size,
          mtimeMs: base.mtimeMs,
          otherSize: local.size,
          otherMtimeMs: local.mtimeMs,
        )) {
          continue;
        }
      } else if (index.deletions.containsKey(remote.path) &&
          baseline.files.containsKey(remote.path)) {
        continue;
      }

      if (conflict && conflictCopies != null) {
        final localFile = File(p.join(contentRoot.path, remote.path));
        if (await localFile.exists()) {
          await _storeConflictCopy(
            conflictCopies,
            remote.path,
            localFile,
            nowMs,
            tempCounter++,
          );
          conflicts += 1;
        }
      }

      await _download(
        reader: reader,
        entry: remote,
        contentRoot: contentRoot,
        workDirectory: workDirectory,
        tempCounter: tempCounter++,
      );
      localByPath[remote.path] = SyncFileScanEntry(
        path: remote.path,
        size: remote.size,
        mtimeMs: remote.mtimeMs,
      );
      pulled += 1;
    }

    // Apply remote deletions to unchanged local files.
    final deletions = cancelled
        ? const <String, SyncFileDeletion>{}
        : Map<String, SyncFileDeletion>.from(index.deletions);
    for (final deletion in deletions.values) {
      if (!inScope(deletion.path)) continue;
      if (await isWorkspaceBusy(deletion.path)) continue;
      final local = localByPath[deletion.path];
      if (local == null) continue;
      final base = baseline.files[deletion.path];
      if (base != null &&
          !_sameFile(
            size: base.size,
            mtimeMs: base.mtimeMs,
            otherSize: local.size,
            otherMtimeMs: local.mtimeMs,
          )) {
        continue;
      }
      final file = File(p.join(contentRoot.path, deletion.path));
      if (!await file.exists()) {
        localByPath.remove(deletion.path);
        continue;
      }
      if (bin != null) {
        await bin.move(file, deletion.path, now: now);
      } else {
        await file.delete();
      }
      localByPath.remove(deletion.path);
      deleted += 1;
    }

    // Retire deletion records after 30 days.
    final cutoff = nowMs - 30 * 24 * 60 * 60 * 1000;
    final expired = index.deletions.entries
        .where((entry) => entry.value.deletedAtMs < cutoff)
        .map((entry) => entry.key)
        .toList();
    for (final path in expired) {
      index.deletions.remove(path);
      indexDirty = true;
    }

    // Merge this scan's skipped entries into the shared index.
    final nextSkipped = Map<String, SyncFileSkip>.from(index.skipped);
    for (final local in localByPath.values) {
      nextSkipped.remove(local.path);
    }
    nextSkipped.addAll(busySkips);
    for (final skip in scan.skipped) {
      if (inScope(skip.path)) {
        nextSkipped[skip.path] = SyncFileSkip(
          path: skip.path,
          reason: skip.reason,
          atMs: nowMs,
        );
      }
    }
    if (!_sameSkipped(index.skipped, nextSkipped)) {
      index.skipped
        ..clear()
        ..addAll(nextSkipped);
      skippedChanged = true;
      indexDirty = true;
    }

    if (indexDirty) {
      var candidate = index;
      var indexWritten = false;
      for (var attempt = 0; attempt < 3; attempt++) {
        await writer.put(
          SyncFileIndex.remoteKey,
          utf8.encode(jsonEncode(candidate.toJson())),
        );
        final verifyRaw = await reader.get(SyncFileIndex.remoteKey);
        if (verifyRaw == null) {
          throw const SyncFileException('index_write');
        }
        final SyncFileIndex verified;
        try {
          final decoded = jsonDecode(utf8.decode(verifyRaw));
          if (decoded is! Map) throw const FormatException('file_index');
          verified = SyncFileIndex.fromJson(Map<String, Object?>.from(decoded));
        } on FormatException catch (error) {
          throw SyncFileException('index_write', error.toString());
        }
        if (verified.version == candidate.version) {
          index = candidate;
          indexWritten = true;
          break;
        }
        if (attempt == 2) {
          throw const SyncFileException('index_conflict');
        }
        var mergedVersion = verified.version;
        for (final entry in changedFiles.values) {
          mergedVersion += 1;
          verified.files[entry.path] = SyncFileIndexEntry(
            path: entry.path,
            size: entry.size,
            mtimeMs: entry.mtimeMs,
            objectKey: entry.objectKey,
            version: mergedVersion,
          );
          verified.deletions.remove(entry.path);
        }
        for (final deletion in changedDeletions.values) {
          mergedVersion += 1;
          verified.files.remove(deletion.path);
          verified.deletions[deletion.path] = SyncFileDeletion(
            path: deletion.path,
            deletedAtMs: deletion.deletedAtMs,
            version: mergedVersion,
            objectKey: deletion.objectKey,
          );
        }
        if (skippedChanged) {
          verified.skipped
            ..clear()
            ..addAll(nextSkipped);
        }
        verified.version = mergedVersion;
        candidate = verified;
      }
      if (!indexWritten) {
        throw const SyncFileException('index_conflict');
      }

      // Delete unreferenced objects older than 24 hours.
      final referenced = <String>{
        for (final entry in index.files.values) entry.objectKey,
        for (final deletion in index.deletions.values)
          if (deletion.objectKey != null) deletion.objectKey!,
      };
      final objects = await reader.list('sync/files/objects/');
      for (final object in objects) {
        if (referenced.contains(object.key)) continue;
        final modified = object.lastModified;
        if (modified != null &&
            nowMs - modified.millisecondsSinceEpoch < 24 * 60 * 60 * 1000) {
          continue;
        }
        try {
          await writer.delete(object.key);
        } catch (_) {
          // Best-effort cleanup; retried on the next round.
        }
      }
    }

    // Only after the index write succeeds does the baseline advance.
    final nextBaseline = <String, SyncFileBaselineEntry>{};
    for (final entry in baseline.files.entries) {
      if (!inScope(entry.key)) nextBaseline[entry.key] = entry.value;
    }
    for (final local in localByPath.values) {
      if (!inScope(local.path)) continue;
      if (busySkips.containsKey(local.path)) {
        final previous = baseline.files[local.path];
        if (previous != null) nextBaseline[local.path] = previous;
        continue;
      }
      final remote = index.files[local.path];
      if (remote != null &&
          _sameFile(
            size: remote.size,
            mtimeMs: remote.mtimeMs,
            otherSize: local.size,
            otherMtimeMs: local.mtimeMs,
          )) {
        nextBaseline[local.path] = SyncFileBaselineEntry(
          path: local.path,
          size: local.size,
          mtimeMs: local.mtimeMs,
          version: remote.version,
        );
      }
    }
    baseline.files
      ..clear()
      ..addAll(nextBaseline);
    baseline.indexVersion = index.version;
    baseline.skipped
      ..clear()
      ..addAll({
        for (final skip in index.skipped.values) skip.path: skip.reason,
      });
    await baselineStore.write(baseline);

    return SyncFileRunResult(
      pushed: pushed,
      pulled: pulled,
      deleted: deleted,
      skipped: scan.skipped.length + busySkips.length,
      conflicts: conflicts,
      cancelled: cancelled,
    );
  }

  static bool _sameFile({
    required int size,
    required int mtimeMs,
    required int otherSize,
    required int otherMtimeMs,
  }) => size == otherSize && mtimeMs == otherMtimeMs;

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

  /// Downloads specific missing files referenced by applied messages without
  /// waiting for the next scheduled file round. Best-effort per path.
  static Future<int> pullPaths({
    required SyncObjectReader reader,
    required Directory contentRoot,
    required BackupScope scope,
    required Iterable<String> paths,
    required Directory workDirectory,
    bool windowsRules = false,
  }) async {
    await workDirectory.create(recursive: true);
    final index = await _readIndexOrNull(reader) ?? SyncFileIndex();
    final allowedRoots = scope.assetRoots;
    var pulled = 0;
    var tempCounter = 0;
    for (final raw in paths) {
      final path = p.posix.normalize(raw.trim().replaceAll('\\', '/'));
      if (path.isEmpty ||
          path == '.' ||
          path.startsWith('/') ||
          path == '..' ||
          path.startsWith('../')) {
        continue;
      }
      if (!_inScope(path, allowedRoots)) continue;
      if (windowsRules &&
          SyncFileScanner.windowsNameProblem(path.split('/')) != null) {
        continue;
      }
      final entry = index.files[path];
      if (entry == null) continue;
      final destination = File(p.join(contentRoot.path, path));
      if (await destination.exists()) continue;
      try {
        await _download(
          reader: reader,
          entry: entry,
          contentRoot: contentRoot,
          workDirectory: workDirectory,
          tempCounter: tempCounter++,
        );
        pulled += 1;
      } catch (_) {
        // Best-effort; the next scheduled file round retries.
      }
    }
    return pulled;
  }

  /// Reads the remote file index (empty when absent) for verification or
  /// whole-archive assembly.
  static Future<SyncFileIndex> readRemoteIndex(SyncObjectReader reader) async =>
      await _readIndexOrNull(reader) ?? SyncFileIndex();

  static bool isPathInScope(String path, BackupScope scope) =>
      _inScope(path, scope.assetRoots);

  static Future<SyncFileIndex?> _readIndexOrNull(
    SyncObjectReader reader,
  ) async {
    final raw = await reader.get(SyncFileIndex.remoteKey);
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(utf8.decode(raw));
      if (decoded is! Map) throw const FormatException('file_index');
      return SyncFileIndex.fromJson(Map<String, Object?>.from(decoded));
    } on FormatException catch (error) {
      throw SyncFileException('index_decode', error.toString());
    }
  }

  static Future<void> _download({
    required SyncObjectReader reader,
    required SyncFileIndexEntry entry,
    required Directory contentRoot,
    required Directory workDirectory,
    required int tempCounter,
  }) async {
    final plain = await _fetchToTemp(
      reader: reader,
      entry: entry,
      workDirectory: workDirectory,
      tempCounter: tempCounter,
    );
    try {
      final destination = File(p.join(contentRoot.path, entry.path));
      await destination.parent.create(recursive: true);
      if (await destination.exists()) await destination.delete();
      await plain.copy(destination.path);
      await destination.setLastModified(
        DateTime.fromMillisecondsSinceEpoch(entry.mtimeMs),
      );
    } finally {
      if (await plain.exists()) await plain.delete();
    }
  }

  static Future<File> _fetchToTemp({
    required SyncObjectReader reader,
    required SyncFileIndexEntry entry,
    required Directory workDirectory,
    required int tempCounter,
  }) async {
    final plain = File(
      p.join(workDirectory.path, 'fetch-$tempCounter-${entry.version}.bin'),
    );
    try {
      try {
        await reader.getFile(entry.objectKey, plain);
      } catch (error) {
        throw SyncFileException('missing_object', entry.objectKey);
      }
      if (await plain.length() != entry.size) {
        throw SyncFileException('size', entry.path);
      }
      return plain;
    } catch (_) {
      if (await plain.exists()) await plain.delete();
      rethrow;
    }
  }

  static Future<void> _storeConflictCopy(
    Directory conflictCopies,
    String path,
    File source,
    int nowMs,
    int counter,
  ) async {
    final target = File(p.join(conflictCopies.path, '$nowMs-$counter', path));
    await target.parent.create(recursive: true);
    await source.copy(target.path);
  }

  static String _objectKey(String path, int mtimeMs, String deviceId) {
    final prefix = deviceId.length > 8 ? deviceId.substring(0, 8) : deviceId;
    final candidate = 'sync/files/objects/$path.$mtimeMs.$prefix';
    if (utf8.encode(candidate).length <= 900) return candidate;
    return 'sync/files/objects/_long/$mtimeMs-$prefix-${DateTime.now().microsecondsSinceEpoch}';
  }

  static bool _sameSkipped(
    Map<String, SyncFileSkip> left,
    Map<String, SyncFileSkip> right,
  ) {
    if (left.length != right.length) return false;
    for (final entry in left.entries) {
      final other = right[entry.key];
      if (other == null || other.reason != entry.value.reason) return false;
    }
    return true;
  }
}

final class _FilePushJob {
  _FilePushJob({
    required this.local,
    required this.source,
    required this.objectKey,
  });

  final SyncFileScanEntry local;
  final File source;
  final String objectKey;
  bool completed = false;
}
