import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:Kelivo/core/models/backup.dart';
import 'package:Kelivo/core/services/backup/s3_client.dart';

S3Config _config(HttpServer server, {String signingService = 's3'}) {
  return S3Config(
    endpoint: 'http://${server.address.address}:${server.port}',
    region: 'cn-hangzhou',
    bucket: 'backup-bucket',
    accessKeyId: 'test-access-key',
    secretAccessKey: 'test-secret-key',
    prefix: 'kelivo_backups',
    pathStyle: true,
    signingService: signingService,
  );
}

Future<String> _authorizationFor(String signingService) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() async {
    await server.close(force: true);
  });

  String? authorization;
  server.listen((request) async {
    authorization = request.headers.value(HttpHeaders.authorizationHeader);
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  });

  await const S3BackupClient().test(
    _config(server, signingService: signingService),
  );

  final captured = authorization;
  if (captured == null) {
    throw StateError('no Authorization header was sent');
  }
  return captured;
}

void main() {
  group('S3 signing service', () {
    test('uses oss in the SigV4 credential scope when configured', () async {
      final authorization = await _authorizationFor('oss');

      expect(authorization, contains('/cn-hangzhou/oss/aws4_request'));
    });

    test('defaults to s3 in the SigV4 credential scope', () async {
      const config = S3Config();

      expect(config.signingService, 's3');
      expect(
        await _authorizationFor(config.signingService),
        contains('/cn-hangzhou/s3/aws4_request'),
      );
    });

    test('aliyun OSS preset uses virtual-host addressing and oss signing', () {
      final config = S3Config.aliyunOss(
        endpoint: 'https://oss-cn-chengdu.aliyuncs.com',
        region: 'cn-chengdu',
        bucket: 'kelivo-bucket',
        accessKeyId: 'id',
        secretAccessKey: 'secret',
      );

      expect(config.pathStyle, isFalse);
      expect(config.signingService, 'oss');
      expect(config.prefix, const S3Config().prefix);
    });

    test('round-trips the signing service through JSON', () {
      const config = S3Config(signingService: 'oss');

      final decoded = S3Config.fromJson(config.toJson());

      expect(decoded.signingService, 'oss');
    });
  });

  test('refuses a plain HTTP endpoint before sending a request', () async {
    const client = S3BackupClient();
    await expectLater(
      client.test(
        const S3Config(
          endpoint: 'http://oss.example.com',
          region: 'us-east-1',
          bucket: 'bucket',
          accessKeyId: 'id',
          secretAccessKey: 'secret',
        ),
      ),
      throwsA(
        predicate((error) => error.toString().contains('must use HTTPS')),
      ),
    );
  });
}
