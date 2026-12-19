import 'dart:io';

import 'package:Kelivo/core/services/sync/sync_file_scanner.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('windowsNameProblem rejects illegal and reserved names', () {
    expect(
      SyncFileScanner.windowsNameProblem(const ['upload', 'CON.txt']),
      'windows_name',
    );
    expect(
      SyncFileScanner.windowsNameProblem(const ['upload', 'bad?.txt']),
      'windows_name',
    );
    expect(
      SyncFileScanner.windowsNameProblem(const ['upload', 'trail.']),
      'windows_name',
    );
    expect(
      SyncFileScanner.windowsNameProblem(const ['upload', 'ok.txt']),
      isNull,
    );
  });

  test('caseConflictPaths keeps the first path in sorted order', () {
    expect(
      SyncFileScanner.caseConflictPaths(const ['upload/a.txt', 'upload/A.txt']),
      equals(<String>{'upload/a.txt'}),
    );
    expect(
      SyncFileScanner.caseConflictPaths(const ['upload/a.txt', 'upload/b.txt']),
      isEmpty,
    );
  });

  test(
    'measure sums selected roots without hashing and applies filters',
    () async {
      final root = await Directory.systemTemp.createTemp('kelivo_measure_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      Future<void> write(String path, String content) async {
        final file = File('${root.path}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsString(content);
      }

      await write('upload/a.txt', '12345');
      await write('upload/node_modules/skip.txt', 'skip');
      await write('sessions/s1/attachments/skip.txt', 'skip');
      await write('generations/big.bin', '0123456789ab');
      await write('generations/ok.png', '123');

      final totals = await SyncFileScanner.measure(
        root: root,
        allowedRoots: {'upload', 'generations'},
        maxFileBytes: 10,
      );

      expect(totals.totalFiles, 2);
      expect(totals.totalBytes, 8);
      expect(totals.skippedLarge, 1);
      expect(totals.byRoot['upload']?.files, 1);
      expect(totals.byRoot['upload']?.bytes, 5);
      expect(totals.byRoot['generations']?.files, 1);
      expect(totals.byRoot['generations']?.bytes, 3);
      expect(totals.bytesForRoots(['upload']), 5);
    },
  );
}
