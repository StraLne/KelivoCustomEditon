import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:wakelock_plus/wakelock_plus.dart';

import '../database/app_database.dart';
import '../models/backup.dart';
import '../services/backup/backup_activity.dart';
import '../services/backup/s3_client.dart';
import '../services/backup/s3_credential_store.dart';
import '../services/sync/sync_applier.dart';
import '../services/sync/sync_capture.dart';
import '../services/sync/sync_config.dart';
import '../services/sync/sync_engine.dart';
import '../services/sync/sync_controller.dart';
import '../services/sync/sync_file_index.dart';
import '../services/sync/sync_file_engine.dart';
import '../services/sync/sync_file_scanner.dart';
import '../services/sync/sync_file_verifier.dart';
import '../services/sync/sync_identity.dart';
import '../services/sync/sync_reset_hooks.dart';
import '../services/sync/sync_object_reader.dart';
import '../services/sync/sync_object_writer.dart';
import '../services/sync/sync_recycle_bin.dart';
import '../services/sync/sync_retention.dart';
import '../../utils/kelivo_file_uri.dart';
import '../services/sync/sync_session.dart';
import '../services/sync/sync_snapshot.dart';

/// UI-facing state for incremental sync.
class SyncProvider extends ChangeNotifier {
  static SyncProvider? _activationHost;

  /// Called by desktop window/tray hooks when the window becomes active again.
  static void notifyDesktopActivated() {
    _activationHost?.onForeground();
  }

  SyncProvider({
    required this.db,
    required this.platform,
    this.appVersion = '',
    required this.credentialStore,
    this.reader,
    this.writer,
    this.recordInterval = const Duration(seconds: 30),
    this.fileInterval = const Duration(minutes: 5),
    this.contentRoot,
    this.baselineStore,
    this.recycleBin,
    this.conflictCopies,
    this.windowsRules = false,
    this.changePollInterval = const Duration(seconds: 1),
    this.changeDebounce = const Duration(seconds: 1),
    this.onIncrementalEnabled,
    this.onApplied,
    this.wakelockController,
    DateTime Function()? clock,
  }) : clock = clock ?? DateTime.now;

  final GeneratedDatabase db;
  final String platform;
  String appVersion;
  final S3CredentialStore credentialStore;
  final SyncObjectReader? reader;
  final SyncObjectWriter? writer;
  final Duration recordInterval;
  final Duration fileInterval;
  final Directory? contentRoot;
  final SyncFileBaselineStore? baselineStore;
  final Directory? recycleBin;
  final Directory? conflictCopies;
  final bool windowsRules;
  final Duration changePollInterval;
  final Duration changeDebounce;
  final Future<void> Function()? onIncrementalEnabled;
  final void Function(Set<String>)? onApplied;
  final Future<void> Function(bool enabled)? wakelockController;
  final DateTime Function() clock;

  SyncConfig _config = const SyncConfig();
  S3Credentials? _credentials;
  bool _plaintextConsentAccepted = false;
  Set<String> _skippedPaths = const <String>{};
  String? _deviceId;
  SyncSession? _session;
  SyncController? _controller;
  StreamSubscription<SyncRunStatus>? _statusSubscription;
  Timer? _changePollTimer;
  Timer? _changeDebounceTimer;
  DateTime? _lastAutoSnapshotCheck;
  bool _deferAutoSnapshot = false;
  Timer? _deferredAutoSnapshotTimer;
  DateTime? _lastOpsCleanup;
  bool _needsFileBaselineReset = false;
  bool _hasFileBaseline = true;
  bool _fileSyncRunning = false;
  bool _fileSyncCancelled = false;
  bool _fileSyncBlocked = false;
  bool _historyExpiredReinitialized = false;
  late final Future<void> Function() _resetHook = _handleDataReplaced;
  bool _busy = false;
  String? _message;
  bool _disposed = false;

  SyncConfig get config => _config;
  bool get isEnabled => _config.enabled && _session != null;
  bool get hasCredentials => _credentials != null && !_credentials!.isEmpty;
  bool get plaintextConsentAccepted => _plaintextConsentAccepted;
  bool get busy => _busy;
  String? get message => _message;
  bool get needsFileBaselineReset => _needsFileBaselineReset;
  bool get fileSyncRunning => _fileSyncRunning;
  bool get fileSyncBlocked => _fileSyncBlocked;
  bool get needsInitialFileSyncGuide =>
      contentRoot != null && baselineStore != null && !_hasFileBaseline;
  bool get historyExpiredReinitialized => _historyExpiredReinitialized;
  SyncRunStatus get status => _controller?.status ?? const SyncRunStatus();

  Future<void> load() async {
    _config = await SyncConfigStore.load(db);
    _credentials = await credentialStore.read();
    _plaintextConsentAccepted = await _readPlaintextConsent();
    _deviceId = await SyncIdentity.ensureDeviceId(db);
    if (appVersion.isEmpty) {
      appVersion = (await PackageInfo.fromPlatform()).version;
    }
    final baseline = baselineStore == null ? null : await baselineStore!.read();
    _hasFileBaseline = baseline != null;
    _skippedPaths = baseline?.skipped.keys.toSet() ?? const <String>{};
    _activationHost = this;
    SyncResetHooks.onDataReplaced = _resetHook;
    _notify();
  }

  Future<void> saveConfig(SyncConfig config) async {
    _config = config;
    _fileSyncBlocked = false;
    await SyncConfigStore.save(db, config);
    _notify();
  }

  Future<void> saveCredentials(S3Credentials credentials) async {
    await credentialStore.write(credentials);
    _credentials = credentials.isEmpty ? null : credentials;
    _notify();
  }

  Future<bool> _readPlaintextConsent() async {
    try {
      final table = await db
          .customSelect(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sync_local_state' LIMIT 1;",
          )
          .get();
      if (table.isEmpty) return false;
      final rows = await db
          .customSelect(
            "SELECT value FROM sync_local_state WHERE key = 'plaintext_consent_v1' LIMIT 1;",
          )
          .get();
      return rows.isNotEmpty && rows.single.read<String>('value') == 'true';
    } catch (_) {
      return false;
    }
  }

  Future<void> acceptPlaintextConsent() async {
    await SyncCapture.installState(db);
    await db.customStatement(
      "INSERT INTO sync_local_state (key, value) VALUES ('plaintext_consent_v1', 'true') "
      'ON CONFLICT(key) DO UPDATE SET value = excluded.value;',
    );
    _plaintextConsentAccepted = true;
    _notify();
  }

  Future<void> enableIncremental() async {
    if (!await _readPlaintextConsent()) {
      throw const SyncSessionException('consent');
    }
    _plaintextConsentAccepted = true;
    if (!BackupActivity.beginSync()) {
      throw const SyncSessionException('busy');
    }
    _busy = true;
    _message = null;
    _notify();
    try {
      final credentials = await _ensureCredentials();
      if (credentials == null || credentials.isEmpty) {
        throw const SyncSessionException('credentials');
      }
      if (!_config.hasDestination) {
        throw const SyncSessionException('config');
      }

      _controller?.dispose();
      _controller = null;
      await _statusSubscription?.cancel();
      _statusSubscription = null;
      _session = null;
      _fileSyncBlocked = false;

      final deviceId = _deviceId ??= await SyncIdentity.ensureDeviceId(db);
      await SyncCapture.install(db);
      final session = await SyncSession.open(
        db: db,
        config: _config,
        credentials: credentials,
        deviceId: deviceId,
        platform: platform,
        appVersion: appVersion,
        dbSchemaVersion: AppDatabase.currentSchemaVersion,
        reader: reader,
        writer: writer,
      );
      _session = session;
      _config = _config.copyWith(enabled: true, mode: SyncMode.incremental);
      await SyncConfigStore.save(db, _config);

      final controller = SyncController(
        recordRunner: _runRecordSync,
        fileRunner: contentRoot != null && baselineStore != null
            ? _runFileSync
            : null,
        recordInterval: recordInterval,
        fileInterval: fileInterval,
        clock: clock,
      );
      _controller = controller;
      _statusSubscription = controller.statusStream.listen((_) => _notify());
      _deferAutoSnapshot = true;
      controller.start();
      await controller.runRecordsNow(trigger: SyncTrigger.resume);
      _startChangeWatcher();
      try {
        await onIncrementalEnabled?.call();
      } catch (_) {
        // Disabling whole-zip auto backup is best-effort; sync stays enabled.
      }
    } catch (error) {
      _message = error.toString();
      rethrow;
    } finally {
      _busy = false;
      BackupActivity.endSync();
      _notify();
    }
  }

  Future<SyncBootstrapResult?> bootstrapFromSnapshot({
    Directory? workDirectory,
  }) async {
    if (!await _readPlaintextConsent()) {
      throw const SyncSessionException('consent');
    }
    _plaintextConsentAccepted = true;
    if (!BackupActivity.beginSync()) {
      throw const SyncSessionException('busy');
    }
    _busy = true;
    _message = null;
    _notify();
    try {
      final credentials = await _ensureCredentials();
      if (credentials == null || credentials.isEmpty) {
        throw const SyncSessionException('credentials');
      }
      if (!_config.hasDestination) {
        throw const SyncSessionException('config');
      }

      final deviceId = _deviceId ??= await SyncIdentity.ensureDeviceId(db);
      await SyncCapture.install(db);
      final session = await SyncSession.open(
        db: db,
        config: _config,
        credentials: credentials,
        deviceId: deviceId,
        platform: platform,
        appVersion: appVersion,
        dbSchemaVersion: AppDatabase.currentSchemaVersion,
        reader: reader,
        writer: writer,
      );

      final working =
          workDirectory ??
          await Directory.systemTemp.createTemp('kelivo_sync_bootstrap_');
      final SyncBootstrapResult result;
      try {
        result = await session.bootstrapFromSnapshot(
          workDirectory: working,
          onApplied: onApplied,
        );
      } finally {
        if (workDirectory == null) {
          try {
            await working.delete(recursive: true);
          } catch (_) {
            // Best-effort cleanup of the temporary snapshot directory.
          }
        }
      }

      _controller?.dispose();
      await _statusSubscription?.cancel();
      _statusSubscription = null;
      _session = session;
      _config = _config.copyWith(enabled: true, mode: SyncMode.incremental);
      await SyncConfigStore.save(db, _config);

      final controller = SyncController(
        recordRunner: _runRecordSync,
        fileRunner: contentRoot != null && baselineStore != null
            ? _runFileSync
            : null,
        recordInterval: recordInterval,
        fileInterval: fileInterval,
        clock: clock,
      );
      _controller = controller;
      _statusSubscription = controller.statusStream.listen((_) => _notify());
      _deferAutoSnapshot = true;
      controller.start();
      await controller.runRecordsNow(trigger: SyncTrigger.resume);
      _startChangeWatcher();
      try {
        await onIncrementalEnabled?.call();
      } catch (_) {
        // Disabling whole-zip auto backup is best-effort; sync stays enabled.
      }
      return result;
    } catch (error) {
      _message = error.toString();
      rethrow;
    } finally {
      _busy = false;
      BackupActivity.endSync();
      _notify();
    }
  }

  Future<void> disable() async {
    _deferredAutoSnapshotTimer?.cancel();
    _deferredAutoSnapshotTimer = null;
    _deferAutoSnapshot = false;
    _stopChangeWatcher();
    _controller?.dispose();
    _controller = null;
    await _statusSubscription?.cancel();
    _statusSubscription = null;
    _session = null;
    _config = _config.copyWith(enabled: false);
    await SyncConfigStore.save(db, _config);
    _notify();
  }

  Future<void> syncNow() async {
    await _controller?.runNow(force: true);
  }

  void onForeground() {
    final controller = _controller;
    if (controller == null) return;
    final wasForeground = controller.isForeground;
    controller.start();
    if (wasForeground) {
      unawaited(controller.runNow(trigger: SyncTrigger.resume));
    }
    _startChangeWatcher();
  }

  void onBackground() {
    _stopChangeWatcher();
    _controller?.stop();
  }

  void _startChangeWatcher() {
    _changePollTimer?.cancel();
    if (changePollInterval <= Duration.zero || _session == null) return;
    _changePollTimer = Timer.periodic(changePollInterval, (_) {
      unawaited(_checkForLocalChanges());
    });
  }

  void _stopChangeWatcher() {
    _changePollTimer?.cancel();
    _changePollTimer = null;
    _changeDebounceTimer?.cancel();
    _changeDebounceTimer = null;
  }

  Future<void> _checkForLocalChanges() async {
    final session = _session;
    final controller = _controller;
    if (session == null || controller == null || !controller.isForeground) {
      return;
    }
    final bool pending;
    try {
      pending = await SyncCapture.hasPending(db);
    } catch (_) {
      return;
    }
    if (!pending) return;
    if (_changeDebounceTimer?.isActive ?? false) return;
    _changeDebounceTimer = Timer(changeDebounce, () {
      _changeDebounceTimer = null;
      final current = _controller;
      if (current != null && current.isForeground) {
        unawaited(current.runRecordsNow(trigger: SyncTrigger.immediate));
      }
    });
  }

  Future<bool> testConnection() async {
    _busy = true;
    _message = null;
    _notify();
    try {
      final s3 = await _s3Config();
      if (s3 == null) {
        throw const SyncSessionException('config');
      }
      await _probeCapabilities(s3);
      _message = 'OK';
      return true;
    } catch (error) {
      _message = error.toString();
      return false;
    } finally {
      _busy = false;
      _notify();
    }
  }

  static Future<void> _probeCapabilities(S3Config cfg) async {
    const client = S3BackupClient();
    // Read/list through the existing manifest check.
    await client.test(cfg);
    final base = _normalizedPrefix(cfg.prefix);
    final key =
        '${base}sync/_probe-${DateTime.now().microsecondsSinceEpoch}.txt';
    final payload = utf8.encode('kelivo sync probe');
    var uploaded = false;
    try {
      await client.putRawObject(cfg, key: key, bytes: payload);
      uploaded = true;
      final readBack = await client.getRawObject(cfg, key: key);
      if (readBack == null || !_sameBytes(readBack, payload)) {
        throw Exception('S3 probe read-back mismatch');
      }
      final listed = await client.listRawObjects(cfg, prefix: '${base}sync/');
      if (!listed.any((object) => object.key == key)) {
        throw Exception('S3 probe object missing from listing');
      }
      await client.deleteRawObject(cfg, key: key);
      uploaded = false;
      if (await client.getRawObject(cfg, key: key) != null) {
        throw Exception('S3 probe delete did not remove the object');
      }
    } finally {
      if (uploaded) {
        try {
          await client.deleteRawObject(cfg, key: key);
        } catch (_) {
          // Best-effort cleanup of the probe object.
        }
      }
    }
  }

  static String _normalizedPrefix(String prefix) {
    var value = prefix.trim().replaceAll(RegExp(r'^/+'), '');
    if (value.isEmpty) return '';
    if (!value.endsWith('/')) value = '$value/';
    return value;
  }

  static bool _sameBytes(List<int> left, List<int> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  Future<SyncSnapshotMetadata?> uploadSnapshot({
    Directory? workDirectory,
  }) async {
    final session = _session;
    if (session == null) return null;
    if (!BackupActivity.beginSync()) {
      throw const SyncSessionException('busy');
    }
    final working =
        workDirectory ??
        await Directory.systemTemp.createTemp('kelivo_sync_snapshot_');
    try {
      final metadata = await session.uploadSnapshot(workDirectory: working);
      await SyncSnapshot.prune(reader: session.reader, writer: session.writer);
      return metadata;
    } finally {
      BackupActivity.endSync();
      if (workDirectory == null) {
        await working.delete(recursive: true);
      }
    }
  }

  Future<SyncSnapshotDownload?> downloadSnapshot({
    Directory? workDirectory,
  }) async {
    final session = _session;
    if (session == null) return null;
    return session.downloadSnapshot(
      workDirectory:
          workDirectory ??
          await Directory.systemTemp.createTemp('kelivo_sync_snapshot_'),
    );
  }

  SyncRecycleBin? get recycleBinStore =>
      recycleBin == null ? null : SyncRecycleBin(recycleBin!);

  Future<SyncFileVerifyResult?> verifyFiles(SyncFileVerifyMode mode) async {
    final session = _session;
    if (session == null) return null;
    if (!BackupActivity.beginSync()) {
      throw const SyncSessionException('busy');
    }
    _busy = true;
    _message = null;
    _notify();
    try {
      if (mode == SyncFileVerifyMode.remote) {
        return await SyncFileVerifier.verifyRemote(reader: session.reader);
      }
      final root = contentRoot;
      if (root == null) return null;
      return await SyncFileVerifier.verifyLocal(
        reader: session.reader,
        contentRoot: root,
        scope: _config.fileScope,
        windowsRules: windowsRules,
      );
    } finally {
      _busy = false;
      BackupActivity.endSync();
      _notify();
    }
  }

  Future<List<SyncRecycleEntry>> listRecycleBin() async {
    final bin = recycleBinStore;
    if (bin == null) return const <SyncRecycleEntry>[];
    return bin.list();
  }

  Future<bool> restoreFromRecycleBin(String id) async {
    final bin = recycleBinStore;
    final root = contentRoot;
    if (bin == null || root == null) return false;
    final restored = await bin.restore(id, root);
    if (restored) {
      final controller = _controller;
      if (controller != null) {
        unawaited(controller.runNow(trigger: SyncTrigger.immediate));
      }
    }
    return restored;
  }

  Future<void> resumeIfEnabled() async {
    if (!_config.enabled) return;
    try {
      await enableIncremental();
    } catch (error) {
      _message = error.toString();
      _notify();
    }
  }

  Future<void> _runRecordSync() async {
    final session = _session;
    if (session == null) return;
    if (!BackupActivity.beginSync()) return;
    try {
      SyncEngineResult result;
      try {
        result = await session.run(onApplied: onApplied);
      } on SyncHistoryExpiredException {
        if (_historyExpiredReinitialized) rethrow;
        await _reinitializeAfterHistoryExpired(session);
        result = await session.run(onApplied: onApplied);
      }
      await _pullMissingAttachments(session, result.apply);
      await _maybePruneOps(session);
      if (_deferAutoSnapshot) {
        _deferAutoSnapshot = false;
        _scheduleDeferredAutoSnapshot(session);
      } else {
        await _maybeAutoSnapshot(session);
      }
    } finally {
      BackupActivity.endSync();
    }
  }

  void _scheduleDeferredAutoSnapshot(SyncSession session) {
    _deferredAutoSnapshotTimer?.cancel();
    _deferredAutoSnapshotTimer = Timer(const Duration(milliseconds: 1500), () {
      _deferredAutoSnapshotTimer = null;
      unawaited(_runDeferredAutoSnapshot(session));
    });
  }

  Future<void> _runDeferredAutoSnapshot(SyncSession session) async {
    if (_disposed || _session != session) return;
    if (!BackupActivity.beginSync()) return;
    try {
      await _maybeAutoSnapshot(session);
    } finally {
      BackupActivity.endSync();
    }
  }

  /// Downloads attachment files referenced by freshly applied messages right
  /// away instead of waiting for the next five-minute file round.
  Future<void> _pullMissingAttachments(
    SyncSession session,
    SyncApplyResult applied,
  ) async {
    final root = contentRoot;
    if (root == null || baselineStore == null) return;
    if (applied.referencedAttachmentUris.isEmpty) return;
    final missing = <String>{};
    for (final uri in applied.referencedAttachmentUris) {
      final segments = KelivoFileUri.decodeToSegments(uri);
      if (segments == null) continue;
      final file = File(p.joinAll(<String>[root.path, ...segments]));
      if (await file.exists()) continue;
      missing.add(segments.join('/'));
    }
    if (missing.isEmpty) return;
    final work = await Directory.systemTemp.createTemp('kelivo_sync_pull_');
    try {
      final pulled = await session.pullFiles(
        paths: missing,
        contentRoot: root,
        scope: _config.fileScope,
        workDirectory: work,
        windowsRules: windowsRules,
      );
      if (pulled > 0 && applied.affectedConversationIds.isNotEmpty) {
        onApplied?.call(
          Set<String>.unmodifiable(applied.affectedConversationIds),
        );
      }
    } catch (_) {
      // Best-effort; the scheduled file round still picks these up.
    } finally {
      try {
        await work.delete(recursive: true);
      } catch (_) {
        // Best-effort cleanup.
      }
    }
  }

  Future<void> _reinitializeAfterHistoryExpired(SyncSession session) async {
    final work = await Directory.systemTemp.createTemp('kelivo_sync_history_');
    try {
      await session.bootstrapFromSnapshot(
        workDirectory: work,
        onApplied: onApplied,
      );
      _historyExpiredReinitialized = true;
      _notify();
    } finally {
      try {
        await work.delete(recursive: true);
      } catch (_) {
        // Best-effort cleanup.
      }
    }
  }

  Future<void> _maybePruneOps(SyncSession session) async {
    final now = clock();
    final last = _lastOpsCleanup;
    if (last != null && now.difference(last) < const Duration(hours: 24)) {
      return;
    }
    _lastOpsCleanup = now;
    try {
      await SyncOpsRetention.prune(
        reader: session.reader,
        writer: session.writer,
        now: now,
      );
    } catch (_) {
      // Retention cleanup is best-effort and retried on the next round.
    }
  }

  Future<void> _maybeAutoSnapshot(SyncSession session) async {
    final now = clock();
    final last = _lastAutoSnapshotCheck;
    if (last != null && now.difference(last) < const Duration(hours: 1)) {
      return;
    }
    _lastAutoSnapshotCheck = now;
    final work = await Directory.systemTemp.createTemp(
      'kelivo_sync_auto_snapshot_',
    );
    try {
      await session.maybeUploadSnapshot(workDirectory: work, now: now);
    } catch (_) {
      // Baseline snapshot failure does not fail record sync; retried later.
    } finally {
      try {
        await work.delete(recursive: true);
      } catch (_) {
        // Best-effort cleanup.
      }
    }
  }

  Future<int> measureDatabaseBytes() async {
    try {
      final pageCountRow = await db
          .customSelect('PRAGMA page_count;')
          .getSingle();
      final pageSizeRow = await db
          .customSelect('PRAGMA page_size;')
          .getSingle();
      final pageCount = pageCountRow.data.values.firstOrNull;
      final pageSize = pageSizeRow.data.values.firstOrNull;
      if (pageCount is num && pageSize is num) {
        return pageCount.toInt() * pageSize.toInt();
      }
    } catch (_) {
      // Measurement is informational; ignore query failures.
    }
    return 0;
  }

  Future<SyncFileScanTotals?> measureInitialFiles() async {
    final root = contentRoot;
    if (root == null) return null;
    return SyncFileScanner.measure(
      root: root,
      allowedRoots: _config.fileScope.assetRoots,
      windowsRules: windowsRules,
    );
  }

  void cancelFileSync() {
    if (!_fileSyncRunning) return;
    _fileSyncCancelled = true;
    _notify();
  }

  Future<void> _setSyncWakelock(bool enabled) async {
    final custom = wakelockController;
    if (custom != null) {
      await custom(enabled);
      return;
    }
    if (Platform.environment['FLUTTER_TEST'] == 'true') return;
    if (!Platform.isAndroid && !Platform.isIOS) return;
    try {
      if (enabled) {
        await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (_) {
      // Best-effort; a missing platform wakelock does not stop the transfer.
    }
  }

  Future<void> _runFileSync() async {
    final session = _session;
    final root = contentRoot;
    final store = baselineStore;
    if (session == null || root == null || store == null) return;
    if (_fileSyncBlocked) return;
    if (!BackupActivity.beginSync()) return;
    final resetPending = _needsFileBaselineReset;
    final firstRun = !_hasFileBaseline;
    _fileSyncRunning = true;
    _fileSyncCancelled = false;
    var holdingWakelock = false;
    if (firstRun) {
      holdingWakelock = true;
      await _setSyncWakelock(true);
    }
    _notify();
    final work = await Directory.systemTemp.createTemp('kelivo_sync_files_');
    try {
      try {
        await session.runFiles(
          contentRoot: root,
          scope: _config.fileScope,
          baselineStore: store,
          workDirectory: work,
          recycleBin: recycleBin,
          conflictCopies: conflictCopies,
          windowsRules: windowsRules,
          isCancelled: () => _fileSyncCancelled,
        );
        if (resetPending) _needsFileBaselineReset = false;
      } on SyncFileException catch (error) {
        if (error.reason == 'index_rollback') {
          _fileSyncBlocked = true;
          _message = error.toString();
          _notify();
        }
        rethrow;
      }
    } finally {
      try {
        final baseline = await store.read();
        _hasFileBaseline = baseline != null;
        _skippedPaths = baseline?.skipped.keys.toSet() ?? const <String>{};
      } catch (_) {
        // Keep the previous skipped set if the baseline cannot be read.
      }
      try {
        await work.delete(recursive: true);
      } catch (_) {
        // Best-effort cleanup of the temporary file-sync directory.
      }
      _fileSyncRunning = false;
      _fileSyncCancelled = false;
      if (holdingWakelock) await _setSyncWakelock(false);
      BackupActivity.endSync();
      _notify();
    }
  }

  bool isFileSkipped(String uriOrPath) {
    var path = uriOrPath.trim();
    if (path.startsWith('kelivo-file://')) {
      path = Uri.parse(path).path;
    }
    path = path.replaceAll('\\', '/');
    while (path.startsWith('/')) {
      path = path.substring(1);
    }
    return _skippedPaths.contains(path);
  }

  Future<void> _handleDataReplaced() async {
    _needsFileBaselineReset = true;
    _hasFileBaseline = false;
    _skippedPaths = const <String>{};
    final store = baselineStore;
    if (store != null) {
      try {
        await store.clear();
      } catch (_) {
        // The next file round still re-initializes if the baseline is stale.
      }
    }
    _notify();
  }

  Future<S3Credentials?> _ensureCredentials() async {
    var credentials = _credentials;
    if (credentials == null || credentials.isEmpty) {
      try {
        credentials = await credentialStore.read();
      } catch (_) {
        return credentials;
      }
      _credentials = credentials;
    }
    return credentials;
  }

  Future<S3Config?> _s3Config() async {
    final credentials = await _ensureCredentials();
    if (credentials == null || credentials.isEmpty || !_config.hasDestination) {
      return null;
    }
    return S3Config(
      endpoint: _config.endpoint,
      region: _config.region,
      bucket: _config.bucket,
      accessKeyId: credentials.accessKeyId,
      secretAccessKey: credentials.secretAccessKey,
      sessionToken: credentials.sessionToken,
      prefix: _config.prefix,
      pathStyle: _config.pathStyle,
      signingService: _config.signingService,
    );
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _deferredAutoSnapshotTimer?.cancel();
    _deferredAutoSnapshotTimer = null;
    if (identical(_activationHost, this)) _activationHost = null;
    if (SyncResetHooks.onDataReplaced == _resetHook) {
      SyncResetHooks.onDataReplaced = null;
    }
    _stopChangeWatcher();
    _statusSubscription?.cancel();
    _controller?.dispose();
    _controller = null;
    super.dispose();
  }
}
