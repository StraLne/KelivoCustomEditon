import 'dart:convert';
import 'dart:io';

import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_delta_builder.dart';
import 'package:Kelivo/core/services/sync/sync_fetcher.dart';
import 'package:Kelivo/core/services/sync/sync_object_reader.dart';
import 'package:Kelivo/core/services/sync/sync_ops.dart';
import 'package:Kelivo/core/services/sync/sync_retention.dart';
import 'package:Kelivo/core/services/sync/sync_watermarks.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

final class _MemoryReader implements SyncObjectReader {
  final Map<String, List<int>> objects = <String, List<int>>{};

  @override
  Future<List<int>?> get(String key) async => objects[key];

  @override
  Future<List<SyncObjectInfo>> list(String prefix) async {
    return <SyncObjectInfo>[
      for (final entry in objects.entries)
        if (entry.key.startsWith(prefix))
          SyncObjectInfo(key: entry.key, size: entry.value.length),
    ];
  }

  @override
  Future<void> getFile(String key, File destination) async {
    final bytes = objects[key];
    if (bytes == null) throw StateError('missing');
    await destination.writeAsBytes(bytes);
  }
}

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;
  final timestamp = DateTime.utc(2026, 12, 17);

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(database);
  });

  tearDown(() => database.close());

  SyncDeltaRecord record(int seq) {
    return SyncDeltaRecord(
      seq: seq,
      tableName: 'conversation_rows',
      rowKey: '["conversation-$seq"]',
      op: 'insert',
      changedAt: timestamp.microsecondsSinceEpoch,
      row: <String, Object?>{
        'id': 'conversation-$seq',
        'title': 'Conversation $seq',
      },
    );
  }

  Future<void> putOps(
    _MemoryReader reader, {
    String deviceId = 'device-2',
    int start = 1,
    int end = 1,
    int schema = 9,
  }) async {
    final file = SyncOpsFile(
      deviceId: deviceId,
      startSeq: start,
      endSeq: end,
      dbSchemaVersion: schema,
      appVersion: '1.3.10',
      records: [record(start)],
    );
    reader.objects['sync/ops/$deviceId/$start-$end.json'] = SyncOpsCodec.encode(
      file,
    );
  }

  void putHeader(
    _MemoryReader reader, {
    String deviceId = 'device-2',
    int maxSeq = 1,
    int schema = 9,
  }) {
    final header = SyncDeviceHeader(
      deviceId: deviceId,
      platform: 'android',
      maxSeq: maxSeq,
      updatedAt: timestamp,
      appVersion: '1.3.10',
      dbSchemaVersion: schema,
    );
    reader.objects['sync/devices/$deviceId.json'] = utf8.encode(
      jsonEncode(header.toJson()),
    );
  }

  Future<SyncFetchResult> fetch(_MemoryReader reader) {
    return SyncFetcher.fetch(
      db: database,
      reader: reader,
      localDeviceId: 'device-1',
      localSchemaVersion: 9,
    );
  }

  test('downloads ops files from other devices in sequence order', () async {
    final reader = _MemoryReader();
    putHeader(reader, maxSeq: 2);
    await putOps(reader, start: 1, end: 1);
    await putOps(reader, start: 2, end: 2);

    final result = await fetch(reader);

    expect(result.files, hasLength(2));
    expect(result.files.map((file) => file.startSeq), [1, 2]);
    expect(result.files.first.records.single.seq, 1);
  });

  test('skips files at or below the local watermark', () async {
    await SyncWatermarks.write(database, 'device-2', 1);
    final reader = _MemoryReader();
    putHeader(reader, maxSeq: 2);
    await putOps(reader, start: 1, end: 1);
    await putOps(reader, start: 2, end: 2);

    final result = await fetch(reader);

    expect(result.files, hasLength(1));
    expect(result.files.single.startSeq, 2);
  });

  test('ignores the local device header', () async {
    final reader = _MemoryReader();
    putHeader(reader, deviceId: 'device-1', maxSeq: 5);
    await putOps(reader, deviceId: 'device-1', start: 1, end: 5);

    final result = await fetch(reader);

    expect(result.files, isEmpty);
  });

  test(
    'throws history expired when the pruned marker passed the watermark',
    () async {
      final reader = _MemoryReader();
      putHeader(reader, maxSeq: 2);
      await putOps(reader, start: 1, end: 2);
      reader.objects[SyncOpsRetention.markerKey] = utf8.encode(
        jsonEncode({'device-2': 2}),
      );

      await expectLater(
        fetch(reader),
        throwsA(
          isA<SyncHistoryExpiredException>().having(
            (error) => error.deviceId,
            'deviceId',
            'device-2',
          ),
        ),
      );
    },
  );

  test(
    'throws history expired when ops are missing without a marker',
    () async {
      final reader = _MemoryReader();
      putHeader(reader, maxSeq: 2);

      await expectLater(
        fetch(reader),
        throwsA(isA<SyncHistoryExpiredException>()),
      );
    },
  );

  test('refuses a device with a different database schema', () async {
    final reader = _MemoryReader();
    putHeader(reader, maxSeq: 1, schema: 10);
    await putOps(reader, schema: 10);

    await expectLater(
      fetch(reader),
      throwsA(isA<SyncSchemaMismatchException>()),
    );
  });

  test('reports a missing ops object', () async {
    final reader = _MemoryReader();
    putHeader(reader, maxSeq: 1);
    reader.objects['sync/ops/device-2/1-1.json'] = const <int>[];

    await expectLater(fetch(reader), throwsA(isA<SyncFetchException>()));
  });

  test('ignores unrecognized object names and ops beyond the header', () async {
    final reader = _MemoryReader();
    putHeader(reader, maxSeq: 1);
    reader.objects['sync/ops/device-2/not-an-ops-file.json'] = const <int>[];
    await putOps(reader, start: 2, end: 2);
    await putOps(reader, start: 1, end: 1);

    final result = await fetch(reader);

    expect(result.files, hasLength(1));
    expect(result.files.single.startSeq, 1);
  });
}
