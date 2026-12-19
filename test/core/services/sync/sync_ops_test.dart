import 'package:Kelivo/core/services/sync/sync_delta_builder.dart';
import 'package:Kelivo/core/services/sync/sync_ops.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  SyncDeltaRecord record(int index) {
    return SyncDeltaRecord(
      seq: index + 1,
      tableName: 'conversation_rows',
      rowKey: '["conversation-$index"]',
      op: index.isEven ? 'insert' : 'update',
      changedAt: 1000 + index,
      row: <String, Object?>{
        'id': 'conversation-$index',
        'title': 'Conversation $index',
      },
    );
  }

  test('ops files round-trip through JSON bytes', () {
    final file = SyncOpsFile(
      deviceId: 'device-1',
      startSeq: 1,
      endSeq: 2,
      dbSchemaVersion: 9,
      appVersion: '1.3.10',
      records: [record(0), record(1)],
    );

    final decoded = SyncOpsCodec.decode(SyncOpsCodec.encode(file));

    expect(decoded.deviceId, 'device-1');
    expect(decoded.startSeq, 1);
    expect(decoded.endSeq, 2);
    expect(decoded.records, hasLength(2));
    expect(decoded.records.first.rowKey, '["conversation-0"]');
    expect(decoded.records.first.row!['title'], 'Conversation 0');
    expect(decoded.records.last.op, 'update');
  });

  test('ops JSON stores the row key as an array, not a string', () {
    final file = SyncOpsFile(
      deviceId: 'device-1',
      startSeq: 1,
      endSeq: 1,
      dbSchemaVersion: 9,
      appVersion: '1.3.10',
      records: [record(0)],
    );

    final json = file.toJson();
    final records = json['records']! as List<Object?>;

    expect((records.single! as Map<String, Object?>)['row_key'], [
      'conversation-0',
    ]);
  });

  test('rejects an ops file from a newer sync format', () {
    final json = SyncOpsFile(
      deviceId: 'device-1',
      startSeq: 1,
      endSeq: 1,
      dbSchemaVersion: 9,
      appVersion: '1.3.10',
      records: [record(0)],
    ).toJson()..['format_version'] = SyncOpsFile.currentFormatVersion + 1;

    expect(() => SyncOpsFile.fromJson(json), throwsFormatException);
  });

  test('device headers round-trip', () {
    final header = SyncDeviceHeader(
      deviceId: 'device-1',
      platform: 'android',
      maxSeq: 42,
      updatedAt: DateTime.utc(2026, 12, 17, 12),
      appVersion: '1.3.10',
      dbSchemaVersion: 9,
    );

    final decoded = SyncDeviceHeader.fromJson(header.toJson());

    expect(decoded.deviceId, 'device-1');
    expect(decoded.maxSeq, 42);
    expect(decoded.updatedAt, DateTime.utc(2026, 12, 17, 12));
  });

  test('rejects a device header from a newer sync format', () {
    final json =
        SyncDeviceHeader(
            deviceId: 'device-1',
            platform: 'android',
            maxSeq: 1,
            updatedAt: DateTime.utc(2026, 12, 17),
            appVersion: '1.3.10',
            dbSchemaVersion: 9,
          ).toJson()
          ..['sync_format_version'] = SyncDeviceHeader.currentFormatVersion + 1;

    expect(() => SyncDeviceHeader.fromJson(json), throwsFormatException);
  });

  test('splits batches by record count', () {
    final batches = SyncOpsBatcher.split(
      [record(0), record(1), record(2)],
      maxRecords: 2,
      maxBytes: 1024 * 1024,
    );

    expect(batches.map((batch) => batch.length), [2, 1]);
  });

  test('splits batches by encoded size', () {
    final records = [
      for (var index = 0; index < 3; index++)
        SyncDeltaRecord(
          seq: index,
          tableName: 'conversation_rows',
          rowKey: '["conversation-$index"]',
          op: 'insert',
          changedAt: index,
          row: <String, Object?>{
            'id': 'conversation-$index',
            'title': 'x' * 400,
          },
        ),
    ];

    final batches = SyncOpsBatcher.split(
      records,
      maxRecords: 100,
      maxBytes: 600,
    );

    expect(batches, hasLength(3));
  });
}
