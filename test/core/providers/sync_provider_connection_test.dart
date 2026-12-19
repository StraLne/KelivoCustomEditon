import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/providers/sync_provider.dart';
import 'package:Kelivo/core/services/backup/s3_credential_store.dart';
import 'package:Kelivo/core/services/sync/sync_config.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

final class _MemorySecureStore implements SecureKeyValueStore {
  final Map<String, String> values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
  });

  tearDown(() => database.close());

  test('testConnection probes read, write, list, and delete', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final objects = <String, List<int>>{};

    server.listen((request) async {
      final segments = request.uri.pathSegments;
      final key = segments.length > 1 ? segments.sublist(1).join('/') : '';
      final isList =
          request.method == 'GET' &&
          request.uri.queryParameters['list-type'] == '2';
      if (isList) {
        final prefix = request.uri.queryParameters['prefix'] ?? '';
        final contents = objects.entries
            .where((entry) => entry.key.startsWith(prefix))
            .map(
              (entry) =>
                  '<Contents><Key>${entry.key}</Key>'
                  '<LastModified>2026-12-19T00:00:00.000Z</LastModified>'
                  '<Size>${entry.value.length}</Size></Contents>',
            )
            .join();
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType(
          'application',
          'xml',
          charset: 'utf-8',
        );
        request.response.write(
          '<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
          '<IsTruncated>false</IsTruncated>$contents</ListBucketResult>',
        );
      } else if (request.method == 'PUT') {
        final bytes = await request.fold<List<int>>(<int>[], (all, chunk) {
          all.addAll(chunk);
          return all;
        });
        objects[key] = bytes;
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.set('etag', '"probe"');
      } else if (request.method == 'GET') {
        final bytes = objects[key];
        if (bytes == null) {
          request.response.statusCode = HttpStatus.notFound;
          request.response.headers.contentType = ContentType(
            'application',
            'xml',
            charset: 'utf-8',
          );
          request.response.write(
            '<Error><Code>NoSuchKey</Code><Message>missing</Message></Error>',
          );
        } else {
          request.response.statusCode = HttpStatus.ok;
          request.response.add(bytes);
        }
      } else if (request.method == 'DELETE') {
        objects.remove(key);
        request.response.statusCode = HttpStatus.noContent;
      } else {
        request.response.statusCode = HttpStatus.methodNotAllowed;
      }
      await request.response.close();
    });

    final secureStore = _MemorySecureStore();
    final provider = SyncProvider(
      db: database,
      platform: 'android',
      appVersion: '1.3.10',
      credentialStore: S3CredentialStore(secureStore),
      changePollInterval: const Duration(hours: 1),
    );
    addTearDown(provider.dispose);
    await provider.load();
    await provider.saveConfig(
      SyncConfig(
        endpoint: 'http://${server.address.address}:${server.port}',
        region: 'us-east-1',
        bucket: 'backup-bucket',
        prefix: 'kelivo_backups',
        pathStyle: true,
        signingService: 's3',
      ),
    );
    await provider.saveCredentials(
      const S3Credentials(
        accessKeyId: 'test-access-key',
        secretAccessKey: 'test-secret-key',
      ),
    );

    final ok = await provider.testConnection();

    expect(ok, isTrue, reason: provider.message);
    expect(provider.message, 'OK');
    expect(objects.keys.any((key) => key.contains('_probe-')), isFalse);
  });
}
