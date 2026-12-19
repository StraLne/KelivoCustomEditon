import '../../database/backup_portability.dart';
import '../../database/business_settings_router.dart';

/// Decides which `preference_rows` keys travel with record sync.
///
/// Device-local keys, discarded keys, entity-backed keys routed to their own
/// tables, and provider ordering rows are excluded.
final class SyncPreferencePolicy {
  SyncPreferencePolicy._();

  static bool isPortable(String key) {
    if (BackupPortability.devicePreferenceKeys.contains(key)) return false;
    final disposition = BusinessKeyRegistry.classify(key);
    return disposition != BusinessKeyDisposition.localOnly &&
        disposition != BusinessKeyDisposition.discarded &&
        disposition != BusinessKeyDisposition.entity &&
        disposition != BusinessKeyDisposition.providerOrder;
  }
}
