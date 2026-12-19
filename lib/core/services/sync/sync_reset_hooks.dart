/// Process-wide hook invoked after a live restore or import replaced data.
///
/// The sync provider registers a handler that clears the file-sync baseline so
/// the next file round re-enters first-enable instead of trusting stale
/// baselines. Kept tiny to avoid a dependency from backup code into provider code.
final class SyncResetHooks {
  SyncResetHooks._();

  static Future<void> Function()? onDataReplaced;

  static Future<void> notifyDataReplaced() async {
    await onDataReplaced?.call();
  }
}
