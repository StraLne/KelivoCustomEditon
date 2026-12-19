import 'package:drift/drift.dart';

/// Translates conversation position fields to anchor message IDs on the wire.
///
/// `truncate_index`, `last_summarized_message_count` and
/// `last_memory_extracted_order` are local positions in message order. Remote
/// devices may have a different order, so events carry the ID of the message
/// at that position instead; [SyncApplier] converts them back using the local
/// `message_order`.
final class SyncPositionalFields {
  SyncPositionalFields._();

  static const truncateIndex = 'truncate_index';
  static const summarizedCount = 'last_summarized_message_count';
  static const memoryOrder = 'last_memory_extracted_order';

  static const fields = <String>[truncateIndex, summarizedCount, memoryOrder];

  /// Rewrites [row]'s integer position fields to anchor message IDs.
  ///
  /// Fields whose anchor cannot be resolved are removed so the receiving side
  /// keeps its local value.
  static Future<void> encode(
    GeneratedDatabase db,
    Map<String, Object?> row,
  ) async {
    final conversationId = row['id'];
    if (conversationId is! String || conversationId.isEmpty) return;
    if (!fields.any(row.containsKey)) return;
    final messages = await db
        .customSelect(
          'SELECT id, message_order FROM message_rows '
          'WHERE conversation_id = ? ORDER BY message_order, id;',
          variables: <Variable<Object>>[Variable<String>(conversationId)],
        )
        .get();
    final ids = <String>[for (final message in messages) message.read('id')];
    final orderToId = <int, String>{};
    for (final message in messages) {
      orderToId.putIfAbsent(
        message.read<int>('message_order'),
        () => message.read<String>('id'),
      );
    }

    void encodeTruncate() {
      final value = row[truncateIndex];
      if (value is! int) return;
      if (value < 0) {
        row[truncateIndex] = -1;
      } else if (value < ids.length) {
        row[truncateIndex] = ids[value];
      } else {
        row.remove(truncateIndex);
      }
    }

    void encodeSummarized() {
      final value = row[summarizedCount];
      if (value is! int) return;
      if (value <= 0) {
        row[summarizedCount] = 0;
      } else if (value <= ids.length) {
        row[summarizedCount] = ids[value - 1];
      } else {
        row.remove(summarizedCount);
      }
    }

    void encodeMemoryOrder() {
      final value = row[memoryOrder];
      if (value is! int) return;
      if (value < 0) {
        row[memoryOrder] = -1;
      } else {
        final anchor = orderToId[value];
        if (anchor == null) {
          row.remove(memoryOrder);
        } else {
          row[memoryOrder] = anchor;
        }
      }
    }

    if (row.containsKey(truncateIndex)) encodeTruncate();
    if (row.containsKey(summarizedCount)) encodeSummarized();
    if (row.containsKey(memoryOrder)) encodeMemoryOrder();
  }
}
