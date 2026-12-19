import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/oss_probe.dart';

void main() {
  final hasCredentials =
      (Platform.environment['OSS_BUCKET'] ?? '').isNotEmpty &&
      (Platform.environment['OSS_ACCESS_KEY_ID'] ?? '').isNotEmpty &&
      (Platform.environment['OSS_ACCESS_KEY_SECRET'] ?? '').isNotEmpty;

  test('A0 OSS protocol probe', () async {
    expect(await runOssProbe(), 0);
  }, skip: hasCredentials ? false : 'OSS credentials not set');
}
