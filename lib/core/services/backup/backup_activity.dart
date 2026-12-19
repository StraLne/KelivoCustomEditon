/// Process-wide count shared by operations that access backup and restore data.
final class BackupActivity {
  BackupActivity._();

  static int _depth = 0;
  static int _syncDepth = 0;
  static bool externalActive = false;

  /// Whether any backup-class task is running right now.
  static bool get isActive => _depth > 0;

  /// Whether any incremental-sync lane is running right now.
  static bool get syncActive => _syncDepth > 0;

  /// True while a backup, restore, export, import or sync is in flight.
  static bool get anyActive => _depth > 0 || externalActive || _syncDepth > 0;

  /// Claims a sync lane unless a backup/restore/export/import is active.
  static bool beginSync() {
    if (_depth > 0 || externalActive) return false;
    _syncDepth += 1;
    return true;
  }

  static void endSync() {
    if (_syncDepth > 0) _syncDepth -= 1;
  }

  static void begin() => _depth += 1;

  static void end() {
    if (_depth > 0) _depth -= 1;
  }

  /// Test-only: drops any depth a failed test left behind.
  static void debugReset() {
    _depth = 0;
    _syncDepth = 0;
    externalActive = false;
  }
}
