import 'dart:convert';

import 'package:drift/drift.dart';

import 'sync_capture.dart';
import 'sync_positional_fields.dart';
import 'sync_preference_policy.dart';

/// One full-row operation ready for a plaintext JSON ops file.
final class SyncDeltaRecord {
  const SyncDeltaRecord({
    required this.seq,
    required this.tableName,
    required this.rowKey,
    required this.op,
    required this.changedAt,
    this.row,
  });

  final int seq;
  final String tableName;
  final String rowKey;
  final String op;
  final int changedAt;
  final Map<String, Object?>? row;
}

/// Reads the current row for each pending change.
///
/// The change log only stores table and natural key. Pushing reads the live
/// row so streaming updates collapse to their final content, and a row that
/// no longer exists becomes a delete.
final class SyncDeltaBuilder {
  SyncDeltaBuilder._();

  static const _specs = <String, _TableSpec>{
    'conversation_rows': _TableSpec(['id']),
    'message_rows': _TableSpec(['id']),
    'message_part_rows': _TableSpec(
      ['revision_id', 'ordinal'],
      localOnlyColumns: {'part_id'},
    ),
    'message_prompt_rows': _TableSpec(['revision_id']),
    'provider_artifact_rows': _TableSpec(['revision_id', 'kind']),
    'gen_ui_surface_state_rows': _TableSpec(['revision_id', 'surface_key']),
    'asset_rows': _TableSpec(['id']),
    'message_asset_rows': _TableSpec(['revision_id', 'asset_id', 'kind']),
    'conversation_mcp_server_rows': _TableSpec([
      'conversation_id',
      'server_id',
    ]),
    'tombstone_rows': _TableSpec(['scope', 'entity_id']),
    'assistant_rows': _TableSpec(['id']),
    'provider_rows': _TableSpec(['provider_key']),
    'provider_group_rows': _TableSpec(['id']),
    'mcp_server_rows': _TableSpec(['id']),
    'world_book_rows': _TableSpec(['id']),
    'assistant_memory_rows': _TableSpec(['id']),
    'quick_phrase_rows': _TableSpec(['id']),
    'search_service_rows': _TableSpec(['id']),
    'tts_service_rows': _TableSpec(['id']),
    'instruction_injection_rows': _TableSpec(['id']),
    'assistant_tag_rows': _TableSpec(['id']),
    'user_profile_field_rows': _TableSpec(['id']),
    'memory_entry_rows': _TableSpec(['id']),
    'preference_rows': _TableSpec(['key']),
    'generation_topic_rows': _TableSpec(['id']),
    'generation_batch_rows': _TableSpec(['id']),
    'generation_item_rows': _TableSpec(['id']),
    'extension_entity_rows': _TableSpec(['kind', 'id']),
  };

  static Future<List<SyncDeltaRecord>> build(
    GeneratedDatabase db,
    List<SyncChangeRecord> changes,
  ) async {
    final result = <SyncDeltaRecord>[];
    for (final change in changes) {
      if (change.tableName == 'preference_rows') {
        final key = _preferenceKey(change.rowKey);
        if (key == null || !SyncPreferencePolicy.isPortable(key)) {
          continue;
        }
      }
      final spec = _specs[change.tableName];
      if (spec == null) {
        throw StateError('sync_table_unknown:${change.tableName}');
      }
      final key = _decodeKey(change.rowKey);
      if (key.length != spec.keyColumns.length) {
        throw StateError('sync_row_key:${change.tableName}');
      }
      final where = spec.keyColumns
          .map((column) => '$column = ?')
          .join(' AND ');
      final rows = await db
          .customSelect(
            'SELECT * FROM ${change.tableName} WHERE $where LIMIT 1;',
            variables: [for (final value in key) _variable(value)],
          )
          .get();

      Map<String, Object?>? row;
      if (rows.isNotEmpty) {
        row = Map<String, Object?>.from(rows.single.data)
          ..removeWhere((column, _) => spec.localOnlyColumns.contains(column));
        if (change.tableName == 'conversation_rows') {
          await SyncPositionalFields.encode(db, row);
        }
      }
      final op = row == null
          ? 'delete'
          : change.op == 'delete'
          ? 'insert'
          : change.op;

      result.add(
        SyncDeltaRecord(
          seq: change.seq,
          tableName: change.tableName,
          rowKey: change.rowKey,
          op: op,
          changedAt: change.changedAt,
          row: row,
        ),
      );
    }
    return result;
  }

  static String? _preferenceKey(String raw) {
    final key = _decodeKey(raw);
    return key.length == 1 && key.first is String ? key.first as String : null;
  }

  static List<Object?> _decodeKey(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw StateError('sync_row_key:$raw');
    }
    return decoded;
  }

  static Variable<Object> _variable(Object? value) {
    if (value is int) return Variable<int>(value);
    if (value is String) return Variable<String>(value);
    throw StateError('sync_row_key_value:$value');
  }
}

final class _TableSpec {
  const _TableSpec(this.keyColumns, {this.localOnlyColumns = const <String>{}});

  final List<String> keyColumns;
  final Set<String> localOnlyColumns;
}
