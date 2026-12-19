import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/models/backup.dart';
import 'package:Kelivo/core/services/backup/s3_client.dart';
import 'package:flutter_test/flutter_test.dart';

S3Config _config(HttpServer server) {
  return S3Config(
    endpoint: 'http://${server.address.address}:${server.port}',
    region: 'cn-hangzhou',
    bucket: 'backup-bucket',
    accessKeyId: 'test-access-key',
    secretAccessKey: 'test-secret-key',
    prefix: 'kelivo_backups',
    pathStyle: true,
  );
}

String _listXml(List<String> keys) =>
    '''<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
  <IsTruncated>false</IsTruncated>
${keys.map((key) => '''  <Contents>
    <Key>$key</Key>
    <LastModified>2026-12-17T10:00:00.000Z</LastModified>
    <Size>12</Size>
    <ETag>"etag-$key"</ETag>
  </Contents>''').join('\n')}
</ListBucketResult>''';

void main() {
  group('S3 raw objects', () {
    test('PUT writes the key without touching the backup manifest', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final paths = <String>[];
      String? ifMatch;
      List<int>? body;
      server.listen((request) async {
        paths.add(request.uri.path);
        ifMatch = request.headers.value('if-match');
        body = await request.fold<List<int>>(<int>[], (all, chunk) {
          all.addAll(chunk);
          return all;
        });
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.set('etag', '"uploaded-etag"');
        await request.response.close();
      });

      final etag = await const S3BackupClient().putRawObject(
        _config(server),
        key: 'kelivo_backups/sync/ops/device-1/1-2.kenc',
        bytes: utf8.encode('payload'),
        ifMatch: '"base-etag"',
      );

      expect(paths, [
        '/backup-bucket/kelivo_backups/sync/ops/device-1/1-2.kenc',
      ]);
      expect(ifMatch, '"base-etag"');
      expect(body, utf8.encode('payload'));
      expect(etag, '"uploaded-etag"');
    });

    test('PUT with If-None-Match sends the wildcard', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String? ifNoneMatch;
      server.listen((request) async {
        ifNoneMatch = request.headers.value('if-none-match');
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
      });

      await const S3BackupClient().putRawObject(
        _config(server),
        key: 'kelivo_backups/sync/files/index.json',
        bytes: const [1, 2, 3],
        ifNoneMatch: true,
      );

      expect(ifNoneMatch, '*');
    });

    test('PUT maps 412 to a precondition failure', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        await request.drain<void>();
        request.response.statusCode = HttpStatus.preconditionFailed;
        await request.response.close();
      });

      expect(
        () => const S3BackupClient().putRawObject(
          _config(server),
          key: 'kelivo_backups/sync/files/index.json',
          bytes: const [1],
          ifMatch: '"stale"',
        ),
        throwsA(isA<S3PreconditionFailedException>()),
      );
    });

    test('GET returns bytes for an existing key', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        request.response.statusCode = HttpStatus.ok;
        request.response.add(utf8.encode('stored'));
        await request.response.close();
      });

      final bytes = await const S3BackupClient().getRawObject(
        _config(server),
        key: 'kelivo_backups/sync/devices/device-1.json',
      );

      expect(bytes, utf8.encode('stored'));
    });

    test('GET returns null for a missing key', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((request) async {
        request.response.statusCode = HttpStatus.notFound;
        request.response.write(
          '<Error><Code>NoSuchKey</Code><Message>missing</Message></Error>',
        );
        await request.response.close();
      });

      expect(
        await const S3BackupClient().getRawObject(
          _config(server),
          key: 'kelivo_backups/sync/devices/missing.json',
        ),
        isNull,
      );
    });

    test('DELETE removes a raw key without touching the manifest', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final paths = <String>[];
      final methods = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        methods.add(request.method);
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      });

      await const S3BackupClient().deleteRawObject(
        _config(server),
        key: 'kelivo_backups/sync/ops/device-1/1-2.kenc',
      );

      expect(paths, [
        '/backup-bucket/kelivo_backups/sync/ops/device-1/1-2.kenc',
      ]);
      expect(methods, ['DELETE']);
    });

    test('streams a file with UNSIGNED-PAYLOAD', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String? payloadHash;
      List<int>? body;
      server.listen((request) async {
        payloadHash = request.headers.value('x-amz-content-sha256');
        body = await request.fold<List<int>>(<int>[], (all, chunk) {
          all.addAll(chunk);
          return all;
        });
        request.response.statusCode = HttpStatus.ok;
        await request.response.close();
      });

      final file = File(
        '${Directory.systemTemp.path}/kelivo_raw_stream_probe.bin',
      );
      await file.writeAsBytes(List<int>.generate(4096, (index) => index % 251));
      addTearDown(() => file.delete());

      await const S3BackupClient().putRawFile(
        _config(server),
        key: 'kelivo_backups/sync/files/sample.kenc',
        file: file,
      );

      expect(payloadHash, 'UNSIGNED-PAYLOAD');
      expect(body, List<int>.generate(4096, (index) => index % 251));
    });

    test('LIST returns arbitrary keys under the prefix', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      String? requestedPrefix;
      server.listen((request) async {
        requestedPrefix = request.uri.queryParameters['prefix'];
        request.response.statusCode = HttpStatus.ok;
        request.response.headers.contentType = ContentType(
          'application',
          'xml',
          charset: 'utf-8',
        );
        request.response.write(
          _listXml(const [
            'kelivo_backups/sync/devices/device-1.json',
            'kelivo_backups/sync/ops/device-1/1-2.kenc',
          ]),
        );
        await request.response.close();
      });

      final objects = await const S3BackupClient().listRawObjects(
        _config(server),
        prefix: 'kelivo_backups/sync/',
      );

      expect(requestedPrefix, 'kelivo_backups/sync/');
      expect(objects.map((object) => object.key), [
        'kelivo_backups/sync/devices/device-1.json',
        'kelivo_backups/sync/ops/device-1/1-2.kenc',
      ]);
      expect(objects.first.size, 12);
      expect(objects.first.lastModified, isNotNull);
    });
  });
}
