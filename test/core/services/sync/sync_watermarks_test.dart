import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_watermarks.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;

  late AppDatabase database;

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    await database.customSelect('SELECT 1;').getSingle();
    await SyncCapture.install(database);
  });

  tearDown(() => database.close());

  test('unknown devices start at zero', () async {
    expect(await SyncWatermarks.read(database, 'device-2'), 0);
  });

  test('written watermarks are read back', () async {
    await SyncWatermarks.write(database, 'device-2', 42);

    expect(await SyncWatermarks.read(database, 'device-2'), 42);
  });

  test('writing again replaces the previous watermark', () async {
    await SyncWatermarks.write(database, 'device-2', 42);
    await SyncWatermarks.write(database, 'device-2', 57);

    expect(await SyncWatermarks.read(database, 'device-2'), 57);
  });

  test('watermarks are per device', () async {
    await SyncWatermarks.write(database, 'device-2', 42);
    await SyncWatermarks.write(database, 'device-3', 7);

    expect(await SyncWatermarks.read(database, 'device-2'), 42);
    expect(await SyncWatermarks.read(database, 'device-3'), 7);
  });
}
