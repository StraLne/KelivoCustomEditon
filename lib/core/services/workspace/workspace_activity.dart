import 'dart:io';

import 'package:path/path.dart' as p;

/// Directories currently in use by a terminal or a running sandbox command.
///
/// File sync consults this registry before pushing or overwriting workspace
/// files so it never races an active shell or tool run.
final class WorkspaceActivity {
  WorkspaceActivity._();

  static final Map<String, int> _active = <String, int>{};

  static void begin(String path) {
    final key = _normalize(path);
    _active[key] = (_active[key] ?? 0) + 1;
  }

  static void end(String path) {
    final key = _normalize(path);
    final next = (_active[key] ?? 0) - 1;
    if (next <= 0) {
      _active.remove(key);
    } else {
      _active[key] = next;
    }
  }

  /// Whether [path] or any ancestor/descendant is in active use.
  static bool isBusy(String path) {
    if (_active.isEmpty) return false;
    final key = _normalize(path);
    for (final active in _active.keys) {
      if (active == key || p.isWithin(active, key) || p.isWithin(key, active)) {
        return true;
      }
    }
    return false;
  }

  static String _normalize(String path) {
    final absolute = p.normalize(p.absolute(path));
    // Case-insensitive volumes must not get independent keys for aliases.
    if (Platform.isWindows || Platform.isMacOS || Platform.isIOS) {
      return absolute.toLowerCase();
    }
    return absolute;
  }

  /// Test-only: drops any active holder a failed test left behind.
  static void debugReset() => _active.clear();
}
