import 'dart:io';

import '../../models/backup.dart';
import '../backup/s3_client.dart';

/// The uploader's only remote dependency. Tests use an in-memory writer.
abstract interface class SyncObjectWriter {
  Future<void> put(String key, List<int> bytes);

  /// Streams a file without buffering it in memory.
  Future<void> putFile(String key, File file);

  Future<void> delete(String key);
}

/// Writes sync objects under the configured backup prefix.
final class S3SyncObjectWriter implements SyncObjectWriter {
  const S3SyncObjectWriter({
    required this.client,
    required this.config,
    required this.basePrefix,
  });

  final S3BackupClient client;
  final S3Config config;
  final String basePrefix;

  @override
  Future<void> put(String key, List<int> bytes) {
    return client.putRawObject(config, key: '$basePrefix$key', bytes: bytes);
  }

  @override
  Future<void> putFile(String key, File file) {
    return client.putRawFile(config, key: '$basePrefix$key', file: file);
  }

  @override
  Future<void> delete(String key) {
    return client.deleteRawObject(config, key: '$basePrefix$key');
  }
}
