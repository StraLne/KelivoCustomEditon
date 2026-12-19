import 'dart:convert';

import 'package:drift/drift.dart';

import 'sync_capture.dart';
import 'sync_delta_builder.dart';
import 'sync_ops.dart';
import 'sync_positional_fields.dart';
import 'sync_preference_policy.dart';
import 'sync_tables.dart';
import 'sync_watermarks.dart';

final class SyncApplyException implements Exception {
  const SyncApplyException(this.reason, [this.detail]);

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'sync_apply_failed:$reason${detail == null ? '' : ':$detail'}';
}

final class SyncApplyResult {
  const SyncApplyResult({
    required this.appliedFiles,
    required this.appliedRecords,
    required this.affectedConversationIds,
    this.referencedAttachmentUris = const <String>{},
  });

  final int appliedFiles;
  final int appliedRecords;
  final Set<String> affectedConversationIds;
  final Set<String> referencedAttachmentUris;
}

/// Applies plaintext ops files to the live database.
///
/// One ops file is one transaction. Capture is paused for the transaction so
/// remote rows do not bounce back; a rollback restores the previous pause
/// state because the pause write is part of the same transaction.
final class SyncApplier {
  SyncApplier._();

  static const _upsertOrder = <String>[
    'conversation_rows',
    'asset_rows',
    'message_rows',
    'message_part_rows',
    'message_prompt_rows',
    'provider_artifact_rows',
    'gen_ui_surface_state_rows',
    'message_asset_rows',
    'conversation_mcp_server_rows',
    'assistant_rows',
    'provider_rows',
    'provider_group_rows',
    'mcp_server_rows',
    'world_book_rows',
    'assistant_memory_rows',
    'quick_phrase_rows',
    'search_service_rows',
    'tts_service_rows',
    'instruction_injection_rows',
    'assistant_tag_rows',
    'user_profile_field_rows',
    'memory_entry_rows',
    'preference_rows',
    'generation_topic_rows',
    'generation_batch_rows',
    'generation_item_rows',
    'extension_entity_rows',
  ];

  static const _deleteOrder = <String>[
    'message_asset_rows',
    'gen_ui_surface_state_rows',
    'provider_artifact_rows',
    'message_prompt_rows',
    'message_part_rows',
    'message_rows',
    'conversation_mcp_server_rows',
    'generation_item_rows',
    'generation_batch_rows',
    'generation_topic_rows',
    'assistant_rows',
    'provider_rows',
    'provider_group_rows',
    'mcp_server_rows',
    'world_book_rows',
    'assistant_memory_rows',
    'quick_phrase_rows',
    'search_service_rows',
    'tts_service_rows',
    'instruction_injection_rows',
    'assistant_tag_rows',
    'user_profile_field_rows',
    'memory_entry_rows',
    'preference_rows',
    'extension_entity_rows',
    'asset_rows',
    'conversation_rows',
  ];

  static final _columnsCache = <String, Set<String>>{};
  static final _identifier = RegExp(r'^[a-z_][a-z0-9_]*$');

  static Future<SyncApplyResult> apply({
    required GeneratedDatabase db,
    required List<SyncOpsFile> files,
    void Function(Set<String> conversationIds)? onApplied,
    bool writeWatermarks = true,
  }) async {
    var appliedFiles = 0;
    var appliedRecords = 0;
    final affected = <String>{};
    final referencedAttachmentUris = <String>{};

    for (final file in files) {
      _validateFile(file);
      final wasPaused = await SyncCapture.isPaused(db);
      final fileAffected = await db.transaction(() async {
        await SyncCapture.setPaused(db, true);
        final localAffected = <String>{};
        final forceOrder = <String>{};
        final forceMcp = <String>{};
        final assetMap = await _assetIdMap(db, file.records);
        final pendingConversationAnchors = <String, Map<String, Object?>>{};

        for (final record in file.records.where(
          (record) =>
              record.tableName == 'tombstone_rows' && record.op != 'delete',
        )) {
          final applied = await _applyRecord(
            db,
            record,
            assetMap,
            localAffected,
            forceOrder,
            forceMcp,
            pendingConversationAnchors,
          );
          if (applied) {
            await _applyTombstoneEffect(db, record, localAffected);
          }
        }

        for (final table in _upsertOrder) {
          for (final record in file.records.where(
            (record) =>
                record.tableName == table &&
                record.op != 'delete' &&
                table != 'tombstone_rows',
          )) {
            final applied = await _applyRecord(
              db,
              record,
              assetMap,
              localAffected,
              forceOrder,
              forceMcp,
              pendingConversationAnchors,
            );
            if (applied) {
              _collectAttachmentUri(record, referencedAttachmentUris);
            }
          }
        }

        for (final table in _deleteOrder) {
          for (final record in file.records.where(
            (record) => record.tableName == table && record.op == 'delete',
          )) {
            await _applyDelete(db, record, localAffected);
          }
        }

        for (final conversationId in <String>{
          ...localAffected,
          ...forceOrder,
          ...forceMcp,
        }) {
          await _normalizeMessageOrder(
            db,
            conversationId,
            forceTimestampOrder: forceOrder.contains(conversationId),
          );
          await _normalizeMcpOrdinals(
            db,
            conversationId,
            force: forceMcp.contains(conversationId),
          );
        }
        await _applyConversationAnchors(db, pendingConversationAnchors);

        if (writeWatermarks) {
          await SyncWatermarks.write(db, file.deviceId, file.endSeq);
        }
        await SyncCapture.setPaused(db, wasPaused);
        return localAffected;
      });

      appliedFiles += 1;
      appliedRecords += file.records.length;
      affected.addAll(fileAffected);
    }

    if (onApplied != null && affected.isNotEmpty) {
      onApplied(Set<String>.unmodifiable(affected));
    }
    return SyncApplyResult(
      appliedFiles: appliedFiles,
      appliedRecords: appliedRecords,
      affectedConversationIds: Set<String>.unmodifiable(affected),
      referencedAttachmentUris: Set<String>.unmodifiable(
        referencedAttachmentUris,
      ),
    );
  }

  static void _collectAttachmentUri(SyncDeltaRecord record, Set<String> uris) {
    if (record.tableName != 'message_part_rows') return;
    final row = record.row;
    if (row == null) return;
    final kind = row['kind'];
    if (kind != 'image' && kind != 'file') return;
    final payload = row['payload'];
    if (payload is! String) return;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map) {
        final uri = decoded['uri'];
        if (uri is String && uri.startsWith('kelivo-file://')) {
          uris.add(uri);
        }
      }
    } on FormatException {
      // Malformed parts are preserved as-is; nothing to pre-fetch.
    }
  }

  static void _validateFile(SyncOpsFile file) {
    if (file.deviceId.isEmpty || file.startSeq > file.endSeq) {
      throw const SyncApplyException('invalid_file');
    }
    for (final record in file.records) {
      if (!syncTableSpecs.containsKey(record.tableName)) {
        throw SyncApplyException('unknown_table', record.tableName);
      }
      if (record.seq < file.startSeq || record.seq > file.endSeq) {
        throw SyncApplyException('record_seq', '${record.seq}');
      }
      if (record.op != 'insert' &&
          record.op != 'update' &&
          record.op != 'delete') {
        throw SyncApplyException('record_op', record.op);
      }
    }
  }

  static Future<Map<String, String>> _assetIdMap(
    GeneratedDatabase db,
    List<SyncDeltaRecord> records,
  ) async {
    final map = <String, String>{};
    for (final record in records) {
      if (record.tableName != 'asset_rows' || record.op == 'delete') {
        continue;
      }
      final row = record.row;
      final remoteId = row?['id'];
      final contentHash = row?['content_hash'];
      if (remoteId is! String || contentHash is! String) continue;
      if (contentHash.isEmpty) continue;
      final local = await db
          .customSelect(
            'SELECT id FROM asset_rows WHERE content_hash = ? LIMIT 1;',
            variables: <Variable<Object>>[Variable<String>(contentHash)],
          )
          .getSingleOrNull();
      if (local == null) continue;
      final localId = local.read<String>('id');
      if (localId != remoteId) map[remoteId] = localId;
    }
    return map;
  }

  static Future<bool> _applyRecord(
    GeneratedDatabase db,
    SyncDeltaRecord record,
    Map<String, String> assetMap,
    Set<String> affected,
    Set<String> forceOrder,
    Set<String> forceMcp,
    Map<String, Map<String, Object?>> pendingAnchors,
  ) async {
    final spec = syncTableSpecs[record.tableName];
    if (spec == null) {
      throw SyncApplyException('unknown_table', record.tableName);
    }
    final rawRow = record.row;
    if (rawRow == null) {
      throw SyncApplyException('missing_row', record.tableName);
    }
    final key = _decodeKey(record.rowKey);
    if (key.length != spec.keyColumns.length) {
      throw SyncApplyException('row_key', record.rowKey);
    }
    for (var index = 0; index < key.length; index++) {
      final column = spec.keyColumns[index];
      if (!rawRow.containsKey(column) || rawRow[column] != key[index]) {
        throw SyncApplyException(
          'row_key_mismatch',
          '${record.tableName}.$column',
        );
      }
    }

    final remote = Map<String, Object?>.from(rawRow);
    if (record.tableName == 'asset_rows') {
      final remoteId = remote['id'];
      final mapped = remoteId is String ? assetMap[remoteId] : null;
      if (mapped != null) remote['id'] = mapped;
    } else if (record.tableName == 'message_asset_rows') {
      final assetId = remote['asset_id'];
      final mapped = assetId is String ? assetMap[assetId] : null;
      if (mapped != null) remote['asset_id'] = mapped;
    }

    Map<String, Object?>? conversationAnchors;
    if (record.tableName == 'conversation_rows') {
      conversationAnchors = _takeConversationAnchors(remote);
    }
    await _validateColumns(db, record.tableName, remote);
    for (final column in spec.skipOnApply) {
      remote.remove(column);
    }
    final keyValues = <Object?>[
      for (final column in spec.keyColumns) remote[column],
    ];
    if (keyValues.any((value) => value == null)) {
      throw SyncApplyException('row_key', record.rowKey);
    }

    final remoteTs = _timestamp(remote, spec) ?? record.changedAt;

    if (await _isBlocked(db, record.tableName, remote, remoteTs)) {
      return false;
    }

    final local = await _readLocal(db, record.tableName, spec, keyValues);
    if (local != null) {
      final localTs = _timestamp(local, spec);
      if (localTs != null && remoteTs <= localTs) return false;
    }

    if (record.tableName == 'message_rows') {
      await _resolveMessageOrderCollision(
        db,
        remote,
        local,
        remoteTs,
        forceOrder,
      );
      await _resolveVersionCollision(db, remote, local, remoteTs);
    } else if (record.tableName == 'conversation_mcp_server_rows') {
      await _resolveMcpCollision(db, remote, local, forceMcp);
    }

    await _upsert(db, record.tableName, spec, remote);
    if (conversationAnchors != null) {
      final conversationId = remote['id'];
      if (conversationId is String) {
        pendingAnchors
            .putIfAbsent(conversationId, () => <String, Object?>{})
            .addAll(conversationAnchors);
      }
    }
    _registerAffected(record.tableName, remote, affected);
    return true;
  }

  static Map<String, Object?>? _takeConversationAnchors(
    Map<String, Object?> remote,
  ) {
    Map<String, Object?>? anchors;
    for (final column in SyncPositionalFields.fields) {
      if (!remote.containsKey(column)) continue;
      final value = remote.remove(column);
      if (value == null) continue;
      (anchors ??= <String, Object?>{})[column] = value;
    }
    return anchors;
  }

  /// Resolves conversation position anchors against the final local message
  /// order. Unresolvable anchors are left out of the update so the local value
  /// (or column default on insert) is preserved.
  static Future<void> _applyConversationAnchors(
    GeneratedDatabase db,
    Map<String, Map<String, Object?>> pending,
  ) async {
    for (final entry in pending.entries) {
      final conversationId = entry.key;
      final anchors = entry.value;
      if (anchors.isEmpty) continue;
      final messages = await db
          .customSelect(
            'SELECT id, message_order FROM message_rows '
            'WHERE conversation_id = ? ORDER BY message_order, id;',
            variables: <Variable<Object>>[Variable<String>(conversationId)],
          )
          .get();
      final ids = <String>[for (final row in messages) row.read('id')];
      final orders = <String, int>{
        for (final row in messages)
          row.read<String>('id'): row.read<int>('message_order'),
      };
      final updates = <String, int>{};
      for (final fieldEntry in anchors.entries) {
        final column = fieldEntry.key;
        final value = fieldEntry.value;
        int? resolved;
        if (column == SyncPositionalFields.truncateIndex) {
          if (value == -1) {
            resolved = -1;
          } else if (value is String) {
            final index = ids.indexOf(value);
            if (index >= 0) resolved = index;
          }
        } else if (column == SyncPositionalFields.summarizedCount) {
          if (value == 0) {
            resolved = 0;
          } else if (value is String) {
            final index = ids.indexOf(value);
            if (index >= 0) resolved = index + 1;
          }
        } else if (column == SyncPositionalFields.memoryOrder) {
          if (value == -1) {
            resolved = -1;
          } else if (value is String) {
            resolved = orders[value];
          }
        }
        if (resolved != null) updates[column] = resolved;
      }
      if (updates.isEmpty) continue;
      final assignments = updates.keys
          .map((column) => '"$column" = ?')
          .join(', ');
      await db.customStatement(
        'UPDATE conversation_rows SET $assignments WHERE id = ?;',
        <Object?>[...updates.values, conversationId],
      );
    }
  }

  static Future<void> _resolveMessageOrderCollision(
    GeneratedDatabase db,
    Map<String, Object?> remote,
    Map<String, Object?>? local,
    int remoteTs,
    Set<String> forceOrder,
  ) async {
    final conversationId = remote['conversation_id'];
    final messageId = remote['id'];
    final order = remote['message_order'];
    if (conversationId is! String || order is! int) return;
    final occupied = await _occupied(
      db,
      table: 'message_rows',
      whereColumns: const ['conversation_id', 'message_order'],
      whereValues: <Object?>[conversationId, order],
      otherColumn: 'id',
    );
    if (occupied == null || occupied == messageId) return;
    final maxOrder = await _maxInt(
      db,
      table: 'message_rows',
      column: 'message_order',
      whereColumns: const ['conversation_id'],
      whereValues: <Object?>[conversationId],
    );
    remote['message_order'] = (maxOrder ?? -1) + 1;
    forceOrder.add(conversationId);
  }

  static Future<void> _resolveVersionCollision(
    GeneratedDatabase db,
    Map<String, Object?> remote,
    Map<String, Object?>? local,
    int remoteTs,
  ) async {
    final conversationId = remote['conversation_id'];
    final groupId = remote['group_id'];
    final version = remote['version'];
    final messageId = remote['id'];
    if (conversationId is! String || groupId is! String || version is! int) {
      return;
    }
    final occupied = await _occupied(
      db,
      table: 'message_rows',
      whereColumns: const ['conversation_id', 'group_id', 'version'],
      whereValues: <Object?>[conversationId, groupId, version],
      otherColumn: 'id',
    );
    if (occupied == null || occupied == messageId) return;

    final maxVersion = await _maxInt(
      db,
      table: 'message_rows',
      column: 'version',
      whereColumns: const ['conversation_id', 'group_id'],
      whereValues: <Object?>[conversationId, groupId],
    );
    final nextVersion = (maxVersion ?? -1) + 1;
    final occupant = await _readLocal(
      db,
      'message_rows',
      syncTableSpecs['message_rows']!,
      <Object?>[occupied],
    );
    final occupantTs = occupant == null
        ? null
        : _timestamp(occupant, syncTableSpecs['message_rows']!);
    if (occupantTs == null || remoteTs > occupantTs) {
      remote['version'] = nextVersion;
    } else {
      // The incoming revision is older; it keeps the contested version and the
      // local occupant moves. With more than two colliding revisions this is
      // the documented pairwise approximation.
      await db.customStatement(
        'UPDATE message_rows SET version = ? WHERE id = ?;',
        <Object?>[nextVersion, occupied],
      );
    }
  }

  static Future<void> _resolveMcpCollision(
    GeneratedDatabase db,
    Map<String, Object?> remote,
    Map<String, Object?>? local,
    Set<String> forceMcp,
  ) async {
    final conversationId = remote['conversation_id'];
    final ordinal = remote['ordinal'];
    final serverId = remote['server_id'];
    if (conversationId is! String || ordinal is! int) return;
    final occupied = await _occupied(
      db,
      table: 'conversation_mcp_server_rows',
      whereColumns: const ['conversation_id', 'ordinal'],
      whereValues: <Object?>[conversationId, ordinal],
      otherColumn: 'server_id',
    );
    if (occupied == null || occupied == serverId) return;
    final maxOrdinal = await _maxInt(
      db,
      table: 'conversation_mcp_server_rows',
      column: 'ordinal',
      whereColumns: const ['conversation_id'],
      whereValues: <Object?>[conversationId],
    );
    remote['ordinal'] = (maxOrdinal ?? -1) + 1;
    forceMcp.add(conversationId);
  }

  static Future<void> _applyTombstoneEffect(
    GeneratedDatabase db,
    SyncDeltaRecord record,
    Set<String> affected,
  ) async {
    final row = record.row;
    if (row == null) return;
    final scope = row['scope'];
    final entityId = row['entity_id'];
    final deletedAt = row['deleted_at'];
    if (scope is! String || entityId is! String || deletedAt is! int) {
      return;
    }

    if (scope == 'conversation') {
      final spec = syncTableSpecs['conversation_rows']!;
      final local = await _readLocal(db, 'conversation_rows', spec, <Object?>[
        entityId,
      ]);
      if (local == null) return;
      final localTs = _timestamp(local, spec);
      if (localTs != null && localTs > deletedAt) {
        await SyncCapture.enqueue(
          db,
          tableName: 'conversation_rows',
          rowKey: jsonEncode(<Object?>[entityId]),
          op: 'insert',
        );
        return;
      }
      await _delete(db, 'conversation_rows', spec.keyColumns, <Object?>[
        entityId,
      ]);
      affected.add(entityId);
      return;
    }

    if (scope == 'message') {
      final spec = syncTableSpecs['message_rows']!;
      final local = await _readLocal(db, 'message_rows', spec, <Object?>[
        entityId,
      ]);
      if (local == null) return;
      final localTs = _timestamp(local, spec);
      if (localTs != null && localTs > deletedAt) {
        await SyncCapture.enqueue(
          db,
          tableName: 'message_rows',
          rowKey: jsonEncode(<Object?>[entityId]),
          op: 'insert',
        );
        return;
      }
      final conversationId = local['conversation_id'];
      await _delete(db, 'message_rows', spec.keyColumns, <Object?>[entityId]);
      if (conversationId is String) affected.add(conversationId);
    }
  }

  static Future<void> _applyDelete(
    GeneratedDatabase db,
    SyncDeltaRecord record,
    Set<String> affected,
  ) async {
    final spec = syncTableSpecs[record.tableName];
    if (spec == null) {
      throw SyncApplyException('unknown_table', record.tableName);
    }
    final key = _decodeKey(record.rowKey);
    if (key.length != spec.keyColumns.length) {
      throw SyncApplyException('row_key', record.rowKey);
    }
    final local = await _readLocal(db, record.tableName, spec, key);
    if (local == null) return;
    final localTs = _timestamp(local, spec);
    if (localTs != null && localTs > record.changedAt) {
      await SyncCapture.enqueue(
        db,
        tableName: record.tableName,
        rowKey: record.rowKey,
        op: 'insert',
      );
      return;
    }

    _registerDeleted(record.tableName, local, key, affected);
    await _delete(db, record.tableName, spec.keyColumns, key);
  }

  static Future<void> _normalizeMessageOrder(
    GeneratedDatabase db,
    String conversationId, {
    required bool forceTimestampOrder,
  }) async {
    final rows = forceTimestampOrder
        ? await db
              .customSelect(
                'SELECT id FROM message_rows WHERE conversation_id = ? '
                'ORDER BY timestamp, id;',
                variables: <Variable<Object>>[Variable<String>(conversationId)],
              )
              .get()
        : await _messageRowsWithDuplicateOrder(db, conversationId);
    if (rows.isEmpty) return;
    final ids = <String>[for (final row in rows) row.read<String>('id')];
    if (ids.length < 2) return;
    await _rewriteMessageOrders(db, conversationId, ids);
  }

  static Future<List<QueryRow>> _messageRowsWithDuplicateOrder(
    GeneratedDatabase db,
    String conversationId,
  ) async {
    final duplicate = await db
        .customSelect(
          'SELECT 1 FROM message_rows WHERE conversation_id = ? '
          'GROUP BY message_order HAVING COUNT(*) > 1 LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .getSingleOrNull();
    if (duplicate == null) return const <QueryRow>[];
    return db
        .customSelect(
          'SELECT id FROM message_rows WHERE conversation_id = ? '
          'ORDER BY message_order, timestamp, id;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .get();
  }

  static Future<void> _rewriteMessageOrders(
    GeneratedDatabase db,
    String conversationId,
    List<String> ids,
  ) async {
    final maxRow = await db
        .customSelect(
          'SELECT COALESCE(MAX(message_order), -1) AS m FROM message_rows '
          'WHERE conversation_id = ?;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .getSingle();
    final maxOrder = maxRow.read<int>('m');
    final offset = maxOrder + ids.length + 1;
    await db.customStatement(
      'UPDATE message_rows SET message_order = message_order + ? '
      'WHERE conversation_id = ?;',
      <Object?>[offset, conversationId],
    );
    for (var index = 0; index < ids.length; index++) {
      await db.customStatement(
        'UPDATE message_rows SET message_order = ? WHERE id = ?;',
        <Object?>[index, ids[index]],
      );
    }
  }

  static Future<void> _normalizeMcpOrdinals(
    GeneratedDatabase db,
    String conversationId, {
    required bool force,
  }) async {
    final duplicate = await db
        .customSelect(
          'SELECT 1 FROM conversation_mcp_server_rows '
          'WHERE conversation_id = ? '
          'GROUP BY ordinal HAVING COUNT(*) > 1 LIMIT 1;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .getSingleOrNull();
    if (duplicate == null && !force) return;

    final rows = await db
        .customSelect(
          'SELECT server_id FROM conversation_mcp_server_rows '
          'WHERE conversation_id = ? ORDER BY server_id;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .get();
    if (rows.isEmpty) return;
    final maxRow = await db
        .customSelect(
          'SELECT COALESCE(MAX(ordinal), -1) AS m '
          'FROM conversation_mcp_server_rows WHERE conversation_id = ?;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .getSingle();
    final offset = maxRow.read<int>('m') + rows.length + 1;
    await db.customStatement(
      'UPDATE conversation_mcp_server_rows SET ordinal = ordinal + ? '
      'WHERE conversation_id = ?;',
      <Object?>[offset, conversationId],
    );
    for (var index = 0; index < rows.length; index++) {
      await db.customStatement(
        'UPDATE conversation_mcp_server_rows SET ordinal = ? '
        'WHERE conversation_id = ? AND server_id = ?;',
        <Object?>[index, conversationId, rows[index].read<String>('server_id')],
      );
    }
  }

  static Future<bool> _isBlocked(
    GeneratedDatabase db,
    String table,
    Map<String, Object?> row,
    int remoteTs,
  ) async {
    switch (table) {
      case 'conversation_rows':
        final id = row['id'];
        return id is String &&
            await _blockedByTombstone(db, 'conversation', id, remoteTs);
      case 'message_rows':
        final conversationId = row['conversation_id'];
        final id = row['id'];
        if (conversationId is! String || id is! String) return true;
        if (await _blockedByTombstone(
          db,
          'conversation',
          conversationId,
          remoteTs,
        )) {
          return true;
        }
        if (await _blockedByTombstone(db, 'message', id, remoteTs)) {
          return true;
        }
        return !await _exists(
          db,
          table: 'conversation_rows',
          column: 'id',
          value: conversationId,
        );
      case 'message_part_rows':
      case 'message_prompt_rows':
      case 'provider_artifact_rows':
      case 'gen_ui_surface_state_rows':
        final revisionId = row['revision_id'];
        return revisionId is! String ||
            !await _exists(
              db,
              table: 'message_rows',
              column: 'id',
              value: revisionId,
            );
      case 'message_asset_rows':
        final revisionId = row['revision_id'];
        final assetId = row['asset_id'];
        if (revisionId is! String ||
            !await _exists(
              db,
              table: 'message_rows',
              column: 'id',
              value: revisionId,
            )) {
          return true;
        }
        return assetId is! String ||
            !await _exists(
              db,
              table: 'asset_rows',
              column: 'id',
              value: assetId,
            );
      case 'conversation_mcp_server_rows':
        final conversationId = row['conversation_id'];
        return conversationId is! String ||
            !await _exists(
              db,
              table: 'conversation_rows',
              column: 'id',
              value: conversationId,
            );
      case 'preference_rows':
        final key = row['key'];
        return key is! String || !SyncPreferencePolicy.isPortable(key);
      case 'extension_entity_rows':
        final kind = row['kind'];
        if (kind == 'workspace') {
          final payload = row['payload'];
          if (payload is String) {
            try {
              final decoded = jsonDecode(payload);
              if (decoded is Map && decoded['kind'] == 'linked') return true;
            } on FormatException {
              // Malformed payloads are handled by their owning feature.
            }
          }
        }
        return false;
      case 'generation_batch_rows':
        final topicId = row['topic_id'];
        if (topicId == null) return false;
        return topicId is! String ||
            !await _exists(
              db,
              table: 'generation_topic_rows',
              column: 'id',
              value: topicId,
            );
      case 'generation_item_rows':
        final batchId = row['batch_id'];
        return batchId is! String ||
            !await _exists(
              db,
              table: 'generation_batch_rows',
              column: 'id',
              value: batchId,
            );
      default:
        return false;
    }
  }

  static Future<bool> _blockedByTombstone(
    GeneratedDatabase db,
    String scope,
    String entityId,
    int remoteTs,
  ) async {
    final row = await db
        .customSelect(
          'SELECT deleted_at FROM tombstone_rows '
          'WHERE scope = ? AND entity_id = ? LIMIT 1;',
          variables: <Variable<Object>>[
            Variable<String>(scope),
            Variable<String>(entityId),
          ],
        )
        .getSingleOrNull();
    return row != null && row.read<int>('deleted_at') >= remoteTs;
  }

  static void _registerAffected(
    String table,
    Map<String, Object?> row,
    Set<String> affected,
  ) {
    switch (table) {
      case 'conversation_rows':
        final id = row['id'];
        if (id is String) affected.add(id);
      case 'message_rows':
      case 'message_part_rows':
      case 'conversation_mcp_server_rows':
        final id = row['conversation_id'];
        if (id is String) affected.add(id);
    }
  }

  static void _registerDeleted(
    String table,
    Map<String, Object?> local,
    List<Object?> key,
    Set<String> affected,
  ) {
    switch (table) {
      case 'conversation_rows':
        final id = key.first;
        if (id is String) affected.add(id);
      case 'message_rows':
      case 'message_part_rows':
      case 'conversation_mcp_server_rows':
        final id = local['conversation_id'];
        if (id is String) affected.add(id);
    }
  }

  static Future<Map<String, Object?>?> _readLocal(
    GeneratedDatabase db,
    String table,
    SyncTableSpec spec,
    List<Object?> keyValues,
  ) async {
    final where = spec.keyColumns
        .map((column) => '${_quote(column)} = ?')
        .join(' AND ');
    final rows = await db
        .customSelect(
          'SELECT * FROM ${_quote(table)} WHERE $where LIMIT 1;',
          variables: <Variable<Object>>[
            for (final value in keyValues) _variable(value),
          ],
        )
        .get();
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.single.data);
  }

  static Future<void> _upsert(
    GeneratedDatabase db,
    String table,
    SyncTableSpec spec,
    Map<String, Object?> row,
  ) async {
    final columns = row.keys.toList(growable: false);
    final quotedColumns = columns.map(_quote).join(', ');
    final placeholders = List<String>.filled(columns.length, '?').join(', ');
    final conflict = spec.keyColumns.map(_quote).join(', ');
    final updates = columns
        .where((column) => !spec.keyColumns.contains(column))
        .map((column) => '${_quote(column)} = excluded.${_quote(column)}')
        .join(', ');
    final sql = updates.isEmpty
        ? 'INSERT INTO ${_quote(table)} ($quotedColumns) VALUES '
              '($placeholders) ON CONFLICT($conflict) DO NOTHING;'
        : 'INSERT INTO ${_quote(table)} ($quotedColumns) VALUES '
              '($placeholders) ON CONFLICT($conflict) DO UPDATE SET $updates;';
    await db.customStatement(sql, <Object?>[
      for (final column in columns) row[column],
    ]);
  }

  static Future<void> _delete(
    GeneratedDatabase db,
    String table,
    List<String> keyColumns,
    List<Object?> keyValues,
  ) async {
    final where = keyColumns
        .map((column) => '${_quote(column)} = ?')
        .join(' AND ');
    await db.customStatement(
      'DELETE FROM ${_quote(table)} WHERE $where;',
      <Object?>[...keyValues],
    );
  }

  static Future<void> _validateColumns(
    GeneratedDatabase db,
    String table,
    Map<String, Object?> row,
  ) async {
    final allowed = _columnsCache[table] ??= await _columnsOf(db, table);
    for (final column in row.keys) {
      if (!_identifier.hasMatch(column) || !allowed.contains(column)) {
        throw SyncApplyException('unknown_column', '$table.$column');
      }
    }
  }

  static Future<Set<String>> _columnsOf(
    GeneratedDatabase db,
    String table,
  ) async {
    final rows = await db
        .customSelect('PRAGMA table_info(${_quote(table)});')
        .get();
    return <String>{for (final row in rows) row.read<String>('name')};
  }

  static Future<String?> _occupied(
    GeneratedDatabase db, {
    required String table,
    required List<String> whereColumns,
    required List<Object?> whereValues,
    required String otherColumn,
  }) async {
    final where = whereColumns
        .map((column) => '${_quote(column)} = ?')
        .join(' AND ');
    final rows = await db
        .customSelect(
          'SELECT ${_quote(otherColumn)} AS value FROM ${_quote(table)} '
          'WHERE $where LIMIT 1;',
          variables: <Variable<Object>>[
            for (final value in whereValues) _variable(value),
          ],
        )
        .get();
    return rows.isEmpty ? null : rows.single.read<String>('value');
  }

  static Future<int?> _maxInt(
    GeneratedDatabase db, {
    required String table,
    required String column,
    required List<String> whereColumns,
    required List<Object?> whereValues,
  }) async {
    final where = whereColumns
        .map((name) => '${_quote(name)} = ?')
        .join(' AND ');
    final rows = await db
        .customSelect(
          'SELECT MAX(${_quote(column)}) AS value FROM ${_quote(table)} '
          'WHERE $where;',
          variables: <Variable<Object>>[
            for (final value in whereValues) _variable(value),
          ],
        )
        .getSingle();
    return rows.read<int?>('value');
  }

  static Future<bool> _exists(
    GeneratedDatabase db, {
    required String table,
    required String column,
    required Object? value,
  }) async {
    final rows = await db
        .customSelect(
          'SELECT 1 FROM ${_quote(table)} WHERE ${_quote(column)} = ? LIMIT 1;',
          variables: <Variable<Object>>[_variable(value)],
        )
        .get();
    return rows.isNotEmpty;
  }

  static int? _timestamp(Map<String, Object?> row, SyncTableSpec spec) {
    for (final column in spec.timestampColumns) {
      final value = row[column];
      if (value is int) return value;
    }
    return null;
  }

  static List<Object?> _decodeKey(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! List) {
      throw SyncApplyException('row_key', raw);
    }
    return decoded;
  }

  static Variable<Object> _variable(Object? value) {
    if (value is String) return Variable<String>(value);
    if (value is int) return Variable<int>(value);
    if (value is double) return Variable<double>(value);
    throw SyncApplyException('unsupported_value', '$value');
  }

  static String _quote(String identifier) =>
      '"${identifier.replaceAll('"', '""')}"';
}
