import 'package:Kelivo/core/database/app_database.dart';
import 'package:Kelivo/core/services/sync/sync_capture.dart';
import 'package:Kelivo/core/services/sync/sync_identity.dart';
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

  test('generates a UUID and keeps it stable across calls', () async {
    final first = await SyncIdentity.ensureDeviceId(database);
    final second = await SyncIdentity.ensureDeviceId(database);

    expect(first, second);
    expect(
      first,
      matches(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ),
      ),
    );
  });

  test('stores the id in local sync state', () async {
    final id = await SyncIdentity.ensureDeviceId(database);

    final rows = await database
        .customSelect(
          "SELECT value FROM sync_local_state WHERE key = 'device_id';",
        )
        .get();

    expect(rows, hasLength(1));
    expect(rows.single.read<String>('value'), id);
  });

  test('adopts an id that is already stored', () async {
    await database.customStatement(
      "INSERT INTO sync_local_state (key, value) VALUES ('device_id', 'fixed-id');",
    );

    expect(await SyncIdentity.ensureDeviceId(database), 'fixed-id');
  });
}
