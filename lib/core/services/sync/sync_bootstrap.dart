import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';

import '../../database/app_database.dart';
import 'sync_applier.dart';
import 'sync_delta_builder.dart';
import 'sync_ops.dart';
import 'sync_positional_fields.dart';
import 'sync_tables.dart';

final class SyncBootstrapException implements Exception {
  const SyncBootstrapException(this.reason);

  final String reason;

  @override
  String toString() => 'sync_bootstrap_failed:$reason';
}

/// First-enable merge for two devices that both already have data.
///
/// The snapshot is read as a stream of `insert` records and fed through the
/// same applier as incremental ops, so there is only one merge semantics. Rows
/// older than the local copy are ignored by LWW; snapshot-only rows are added.
final class SyncBootstrap {
  SyncBootstrap._();

  static Future<SyncApplyResult> mergeSnapshotFile({
    required GeneratedDatabase db,
    required File snapshotFile,
    required String appVersion,
    required int dbSchemaVersion,
    void Function(Set<String> conversationIds)? onApplied,
  }) async {
    final AppDatabase snapshotDb;
    try {
      snapshotDb = AppDatabase.open(file: snapshotFile);
      await snapshotDb.customSelect('SELECT 1;').getSingle();
    } catch (_) {
      throw const SyncBootstrapException('snapshot_schema');
    }

    final records = <SyncDeltaRecord>[];
    try {
      for (final entry in syncTableSpecs.entries) {
        final spec = entry.value;
        final order = spec.keyColumns.map((column) => '"$column"').join(', ');
        final rows = await snapshotDb
            .customSelect('SELECT * FROM "${entry.key}" ORDER BY $order;')
            .get();
        for (final row in rows) {
          final data = Map<String, Object?>.from(row.data);
          if (entry.key == 'conversation_rows') {
            await SyncPositionalFields.encode(snapshotDb, data);
          }
          final key = <Object?>[
            for (final column in spec.keyColumns) data[column],
          ];
          if (key.any((value) => value == null)) continue;
          records.add(
            SyncDeltaRecord(
              seq: records.length,
              tableName: entry.key,
              rowKey: jsonEncode(key),
              op: 'insert',
              changedAt: 0,
              row: data,
            ),
          );
        }
      }
    } finally {
      await snapshotDb.close();
    }

    if (records.isEmpty) {
      return const SyncApplyResult(
        appliedFiles: 0,
        appliedRecords: 0,
        affectedConversationIds: <String>{},
      );
    }

    return SyncApplier.apply(
      db: db,
      files: <SyncOpsFile>[
        SyncOpsFile(
          deviceId: '__snapshot__',
          startSeq: 0,
          endSeq: records.length - 1,
          dbSchemaVersion: dbSchemaVersion,
          appVersion: appVersion,
          records: records,
        ),
      ],
      onApplied: onApplied,
      writeWatermarks: false,
    );
  }
}
