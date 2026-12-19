import 'dart:convert';

import 'business_migration_engine.dart';
import 'business_preferences.dart';
import 'package:drift/drift.dart' show Variable;

import 'business_repository.dart';

/// Completes the one-time legacy migration before exposing business state.
///
/// Keeping this gate outside the widget tree prevents providers from observing
/// an empty database when migration, verification, or legacy cleanup fails.
final class BusinessStartupGate {
  BusinessStartupGate._();

  static Future<BusinessPreferences> migrateAndLoad({
    required BusinessRepository repository,
    required LegacyBusinessPreferences legacyPreferences,
    bool loadPreferences = true,
  }) async {
    // A failed migration must reach the startup failure screen. Exposing the
    // rolled-back database would let providers seed new default identities
    // while existing conversations still refer to the original assistants.
    await BusinessMigrationEngine(
      repository: repository,
      legacyPreferences: legacyPreferences,
    ).run();
    await _repairRawObjectSyncConfig(repository);
    final preferences = BusinessPreferences(repository);
    if (loadPreferences) await preferences.load();
    return preferences;
  }

  /// Earlier sync builds stored `sync_config_v1` as a raw JSON object instead
  /// of a JSON string scalar, which breaks preference snapshot decoding. Wrap
  /// the existing JSON text as a scalar string so startup can proceed.
  static Future<void> _repairRawObjectSyncConfig(
    BusinessRepository repository,
  ) async {
    final rows = await repository.database
        .customSelect(
          'SELECT value FROM preference_rows WHERE key = ? LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>('sync_config_v1')],
        )
        .get();
    if (rows.isEmpty) return;
    final raw = rows.single.read<String>('value');
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    await repository.database.customStatement(
      'UPDATE preference_rows SET value = ? WHERE key = ?;',
      <Object?>[jsonEncode(raw), 'sync_config_v1'],
    );
  }
}
