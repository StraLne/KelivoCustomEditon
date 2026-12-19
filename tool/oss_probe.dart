import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:Kelivo/core/models/backup.dart';
import 'package:Kelivo/core/services/backup/s3_client.dart';

/// A0 protocol probe. Credentials come from the environment and are never
/// printed or written anywhere.
///
/// Run through `flutter test test/tool/oss_probe_test.dart` with:
///   OSS_ENDPOINT=https://oss-cn-chengdu.aliyuncs.com
///   OSS_REGION=cn-chengdu
///   OSS_BUCKET=...
///   OSS_ACCESS_KEY_ID=...
///   OSS_ACCESS_KEY_SECRET=...
Future<int> runOssProbe() async {
  final endpoint =
      Platform.environment['OSS_ENDPOINT'] ??
      'https://oss-cn-chengdu.aliyuncs.com';
  final region = Platform.environment['OSS_REGION'] ?? 'cn-chengdu';
  final bucket = Platform.environment['OSS_BUCKET'] ?? '';
  final accessKeyId = Platform.environment['OSS_ACCESS_KEY_ID'] ?? '';
  final secretAccessKey = Platform.environment['OSS_ACCESS_KEY_SECRET'] ?? '';

  if (bucket.isEmpty || accessKeyId.isEmpty || secretAccessKey.isEmpty) {
    stderr.writeln(
      'missing OSS_BUCKET / OSS_ACCESS_KEY_ID / OSS_ACCESS_KEY_SECRET',
    );
    return 2;
  }

  var anySuccess = false;
  for (final service in const ['oss', 's3']) {
    for (final pathStyle in const [true, false]) {
      stdout.writeln(
        '\n== service=$service pathStyle=$pathStyle '
        'endpoint=$endpoint bucket=$bucket',
      );
      final config = S3Config(
        endpoint: endpoint,
        region: region,
        bucket: bucket,
        accessKeyId: accessKeyId,
        secretAccessKey: secretAccessKey,
        prefix: 'kelivo_a0_probe',
        pathStyle: pathStyle,
        signingService: service,
      );
      anySuccess |= await _probe(config);
    }
  }
  return anySuccess ? 0 : 1;
}

Future<void> main() async {
  exitCode = await runOssProbe();
}

Future<bool> _probe(S3Config config) async {
  const client = S3BackupClient();
  final suffix =
      '${DateTime.now().microsecondsSinceEpoch}-'
      '${Random.secure().nextInt(1 << 31)}';
  final key = 'kelivo_a0_probe/a0-$suffix.txt';
  final payload = utf8.encode('kelivo a0 probe $suffix');
  var putOk = false;
  var getOk = false;
  var listOk = false;
  var deleteOk = false;
  var streamOk = false;

  try {
    await client.putRawObject(config, key: key, bytes: payload);
    putOk = true;
    stdout.writeln('PUT          ok');
  } catch (error) {
    stdout.writeln('PUT          FAIL: $error');
    return false;
  }

  try {
    final downloaded = await client.getRawObject(config, key: key);
    getOk = downloaded != null && _sameBytes(downloaded, payload);
    stdout.writeln(getOk ? 'GET          ok' : 'GET          FAIL: mismatch');
  } catch (error) {
    stdout.writeln('GET          FAIL: $error');
  }

  try {
    final objects = await client.listRawObjects(
      config,
      prefix: 'kelivo_a0_probe/',
    );
    listOk = objects.any((object) => object.key.endsWith('a0-$suffix.txt'));
    stdout.writeln(
      listOk
          ? 'LIST         ok (${objects.length} objects)'
          : 'LIST         FAIL: object missing',
    );
  } catch (error) {
    stdout.writeln('LIST         FAIL: $error');
  }

  try {
    await client.putRawObject(
      config,
      key: key,
      bytes: utf8.encode('if-match-probe'),
      ifMatch: '"definitely-not-the-current-etag"',
    );
    stdout.writeln('If-Match     NOT enforced (PUT succeeded)');
  } on S3PreconditionFailedException {
    stdout.writeln('If-Match     enforced (412)');
  } catch (error) {
    stdout.writeln('If-Match     FAIL: $error');
  }

  try {
    await client.putRawObject(
      config,
      key: key,
      bytes: utf8.encode('if-none-match-probe'),
      ifNoneMatch: true,
    );
    stdout.writeln('If-None-Match NOT enforced (PUT succeeded)');
  } on S3PreconditionFailedException {
    stdout.writeln('If-None-Match enforced (412)');
  } catch (error) {
    stdout.writeln('If-None-Match FAIL: $error');
  }

  try {
    await client.deleteRawObject(config, key: key);
    deleteOk = true;
    stdout.writeln('DELETE       ok');
  } catch (error) {
    stdout.writeln('DELETE       FAIL: $error');
  }

  try {
    final afterDelete = await client.getRawObject(config, key: key);
    stdout.writeln(
      afterDelete == null
          ? 'GET missing  ok'
          : 'GET missing  FAIL: object still exists',
    );
  } catch (error) {
    stdout.writeln('GET missing  FAIL: $error');
  }

  final streamKey = 'kelivo_a0_probe/stream-$suffix.bin';
  Directory? streamDir;
  try {
    final streamBytes = List<int>.generate(64 * 1024, (index) => index % 251);
    streamDir = await Directory.systemTemp.createTemp('kelivo_a0_stream_');
    final file = File('${streamDir.path}/stream.bin');
    await file.writeAsBytes(streamBytes);
    await client.putRawFile(config, key: streamKey, file: file);
    final downloaded = await client.getRawObject(config, key: streamKey);
    streamOk = downloaded != null && _sameBytes(downloaded, streamBytes);
    stdout.writeln(
      streamOk ? 'STREAM PUT   ok' : 'STREAM PUT   FAIL: mismatch or missing',
    );
  } catch (error) {
    stdout.writeln('STREAM PUT   FAIL: $error');
  } finally {
    try {
      await client.deleteRawObject(config, key: streamKey);
    } catch (_) {
      // Best-effort cleanup of the probe object.
    }
    if (streamDir != null) {
      try {
        await streamDir.delete(recursive: true);
      } catch (_) {
        // Best-effort cleanup of the temp directory.
      }
    }
  }

  return putOk && getOk && listOk && deleteOk && streamOk;
}

bool _sameBytes(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}
