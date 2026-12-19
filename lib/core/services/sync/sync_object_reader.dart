import 'dart:io';

import '../../models/backup.dart';
import '../backup/s3_client.dart';

final class SyncObjectInfo {
  const SyncObjectInfo({
    required this.key,
    required this.size,
    this.lastModified,
  });

  final String key;
  final int size;
  final DateTime? lastModified;
}

/// The fetcher's only remote dependency. Keys are relative to the sync root.
abstract interface class SyncObjectReader {
  Future<List<int>?> get(String key);

  Future<List<SyncObjectInfo>> list(String prefix);

  /// Streams an object into [destination]. Throws when the object is missing.
  Future<void> getFile(String key, File destination);
}

/// Reads sync objects under the configured backup prefix.
final class S3SyncObjectReader implements SyncObjectReader {
  const S3SyncObjectReader({
    required this.client,
    required this.config,
    required this.basePrefix,
  });

  final S3BackupClient client;
  final S3Config config;
  final String basePrefix;

  @override
  Future<List<int>?> get(String key) {
    return client.getRawObject(config, key: '$basePrefix$key');
  }

  @override
  Future<List<SyncObjectInfo>> list(String prefix) async {
    final objects = await client.listRawObjects(
      config,
      prefix: '$basePrefix$prefix',
    );
    return <SyncObjectInfo>[
      for (final object in objects)
        SyncObjectInfo(
          key: object.key.startsWith(basePrefix)
              ? object.key.substring(basePrefix.length)
              : object.key,
          size: object.size,
          lastModified: object.lastModified,
        ),
    ];
  }

  @override
  Future<void> getFile(String key, File destination) {
    return client.downloadToFile(
      config,
      key: '$basePrefix$key',
      destination: destination,
    );
  }
}
