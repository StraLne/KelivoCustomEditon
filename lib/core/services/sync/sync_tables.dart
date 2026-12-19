/// The record-sync table registry for A1.
///
/// Table names come from this fixed map, never from remote input. Column names
/// are additionally checked against the live `PRAGMA table_info` before any SQL
/// is built.
final class SyncTableSpec {
  const SyncTableSpec({
    required this.keyColumns,
    this.timestampColumns = const <String>[],
    this.skipOnApply = const <String>{},
  });

  final List<String> keyColumns;
  final List<String> timestampColumns;
  final Set<String> skipOnApply;
}

const syncTableSpecs = <String, SyncTableSpec>{
  'conversation_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'message_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at', 'timestamp'],
  ),
  'message_part_rows': SyncTableSpec(
    keyColumns: ['revision_id', 'ordinal'],
    timestampColumns: ['updated_at'],
    skipOnApply: {'part_id'},
  ),
  'message_prompt_rows': SyncTableSpec(
    keyColumns: ['revision_id'],
    timestampColumns: ['created_at'],
  ),
  'provider_artifact_rows': SyncTableSpec(
    keyColumns: ['revision_id', 'kind'],
    timestampColumns: ['updated_at'],
  ),
  'gen_ui_surface_state_rows': SyncTableSpec(
    keyColumns: ['revision_id', 'surface_key'],
    timestampColumns: ['updated_at'],
  ),
  'asset_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['last_referenced_at', 'created_at'],
  ),
  'message_asset_rows': SyncTableSpec(
    keyColumns: ['revision_id', 'asset_id', 'kind'],
  ),
  'conversation_mcp_server_rows': SyncTableSpec(
    keyColumns: ['conversation_id', 'server_id'],
  ),
  'tombstone_rows': SyncTableSpec(
    keyColumns: ['scope', 'entity_id'],
    timestampColumns: ['deleted_at'],
  ),
  'assistant_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'provider_rows': SyncTableSpec(
    keyColumns: ['provider_key'],
    timestampColumns: ['updated_at'],
  ),
  'provider_group_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'mcp_server_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'world_book_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'assistant_memory_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'quick_phrase_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'search_service_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'tts_service_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'instruction_injection_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'assistant_tag_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'user_profile_field_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'memory_entry_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'preference_rows': SyncTableSpec(
    keyColumns: ['key'],
    timestampColumns: ['updated_at'],
  ),
  'generation_topic_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['updated_at'],
  ),
  'generation_batch_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['finished_at', 'started_at', 'created_at'],
  ),
  'generation_item_rows': SyncTableSpec(
    keyColumns: ['id'],
    timestampColumns: ['created_at'],
  ),
  'extension_entity_rows': SyncTableSpec(
    keyColumns: ['kind', 'id'],
    timestampColumns: ['updated_at'],
  ),
};
