import 'dart:io';

import 'package:path/path.dart' as p;

import '../../database/app_database.dart';
import '../../models/backup_scope.dart';
import '../backup/data_sync.dart';
import '../backup/backup_task_progress.dart';
import '../backup/backup_cancel_token.dart';
import 'sync_file_engine.dart';
import 'sync_object_reader.dart';
import 'sync_snapshot.dart';

/// Materializes the incremental cloud dataset (latest snapshot + latest file
/// index objects) into an ordinary Kelivo whole-backup zip on a local file.
final class SyncCloudArchive {
  SyncCloudArchive._();

  static const _assetRoots = [
    'upload',
    'images',
    'avatars',
    'fonts',
    'skills',
    'workspaces',
    'sessions',
    'generations',
  ];

  static Future<File> assemble({
    required SyncObjectReader reader,
    required BackupScope scope,
    required String appVersion,
    required Directory workDirectory,
    BackupProgressSink? onProgress,
    BackupCancelToken? cancelToken,
  }) async {
    await workDirectory.create(recursive: true);
    final contentRoot = Directory(p.join(workDirectory.path, 'content'));
    await contentRoot.create(recursive: true);
    final assetRootPaths = <String, String>{};
    for (final root in _assetRoots) {
      final directory = Directory(p.join(contentRoot.path, root));
      await directory.create(recursive: true);
      assetRootPaths[root] = directory.path;
    }

    final index = await SyncFileEngine.readRemoteIndex(reader);
    final paths = <String>[
      for (final path in index.files.keys)
        if (SyncFileEngine.isPathInScope(path, scope)) path,
    ];
    await SyncFileEngine.pullPaths(
      reader: reader,
      contentRoot: contentRoot,
      scope: scope,
      paths: paths,
      workDirectory: Directory(p.join(workDirectory.path, 'pull')),
    );

    final snapshotDirectory = Directory(p.join(workDirectory.path, 'snapshot'));
    await snapshotDirectory.create(recursive: true);
    final download = await SyncSnapshot.downloadLatest(
      reader: reader,
      workDirectory: snapshotDirectory,
      localSchemaVersion: AppDatabase.currentSchemaVersion,
    );
    try {
      final archive = await DataSync.assembleSnapshotArchive(
        snapshotFile: download.databaseFile,
        assetRootPaths: assetRootPaths,
        appVersion: appVersion,
        scope: scope,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
      return archive.file;
    } finally {
      for (final suffix in const <String>['', '-wal', '-shm', '-journal']) {
        final file = File('${download.databaseFile.path}$suffix');
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {
          // Best-effort cleanup of the downloaded snapshot.
        }
      }
    }
  }
}
