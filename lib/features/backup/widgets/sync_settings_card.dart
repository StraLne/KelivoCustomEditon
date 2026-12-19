import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/models/backup.dart';
import '../../../core/providers/sync_provider.dart';
import '../../../core/services/sync/sync_config.dart';
import '../../../core/services/sync/sync_file_scanner.dart';
import '../../../core/services/sync/sync_file_verifier.dart';
import '../../../core/services/backup/s3_credential_store.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_switch.dart';
import '../../../shared/widgets/ios_text_button.dart';
import '../../../shared/widgets/section_card.dart';
import 'backup_category_labels.dart';
import 'sync_recycle_bin_dialog.dart';

/// Incremental-sync controls layered on top of the saved S3/OSS destination.
class SyncSettingsCard extends StatefulWidget {
  const SyncSettingsCard({super.key, required this.destination});

  final S3Config destination;

  @override
  State<SyncSettingsCard> createState() => _SyncSettingsCardState();
}

class _SyncSettingsCardState extends State<SyncSettingsCard> {
  static const _fileCategories = <BackupCategory>[
    BackupCategory.files,
    BackupCategory.creations,
    BackupCategory.skills,
    BackupCategory.workspaces,
  ];

  static const _categoryRoots = <BackupCategory, List<String>>{
    BackupCategory.files: ['upload', 'images', 'avatars', 'fonts', 'sessions'],
    BackupCategory.creations: ['generations'],
    BackupCategory.skills: ['skills'],
    BackupCategory.workspaces: ['workspaces'],
  };

  String? _message;

  Future<void> _toggleFileCategory(
    SyncProvider sync,
    BackupCategory category,
    bool enabled,
  ) async {
    final scope = sync.config.fileScope.withCategory(category, enabled);
    await sync.saveConfig(sync.config.copyWith(fileScope: scope));
  }

  Future<bool> _saveDestination(SyncProvider sync) async {
    final l10n = AppLocalizations.of(context)!;
    final destination = widget.destination;
    if (destination.endpoint.trim().isEmpty ||
        destination.bucket.trim().isEmpty) {
      setState(() => _message = l10n.backupPageSyncNeedsDestination);
      return false;
    }
    final isOss = destination.endpoint.toLowerCase().contains('aliyuncs.com');
    await sync.saveConfig(
      SyncConfig(
        endpoint: destination.endpoint.trim(),
        region: destination.region.trim(),
        bucket: destination.bucket.trim(),
        prefix: destination.prefix.trim().isEmpty
            ? 'kelivo_backups'
            : destination.prefix.trim(),
        pathStyle: isOss ? false : destination.pathStyle,
        signingService: isOss ? 'oss' : destination.signingService,
        mode: SyncMode.incremental,
        fileScope: sync.config.fileScope,
      ),
    );
    await sync.saveCredentials(
      S3Credentials(
        accessKeyId: destination.accessKeyId.trim(),
        secretAccessKey: destination.secretAccessKey,
        sessionToken: destination.sessionToken,
      ),
    );
    return true;
  }

  Future<void> _toggle(SyncProvider sync, bool enabled) async {
    setState(() => _message = null);
    if (!enabled) {
      await sync.disable();
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    try {
      if (!await _saveDestination(sync)) return;
      if (sync.needsInitialFileSyncGuide) {
        final proceed = await _confirmInitialUpload(sync);
        if (!proceed || !mounted) return;
      }
      if (!await _ensurePlaintextConsent(sync)) return;
      await _runWithBlockingProgress(
        sync.enableIncremental,
        l10n.backupPageSyncProgressEnabling,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = error.toString());
    }
  }

  Future<bool> _confirmInitialUpload(SyncProvider sync) async {
    if (!mounted) return false;
    final proceed = await showDialog<bool>(
      context: context,
      builder: (_) => _InitialUploadDialog(
        totalsFuture: sync.measureInitialFiles(),
        databaseBytesFuture: sync.measureDatabaseBytes(),
        scope: sync.config.fileScope,
        categoryRoots: _categoryRoots,
      ),
    );
    return proceed == true;
  }

  Future<T> _runWithBlockingProgress<T>(
    Future<T> Function() action,
    String label,
  ) async {
    if (!mounted) return action();
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      barrierColor: Colors.black54,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          content: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 16),
              Expanded(child: Text(label)),
            ],
          ),
        ),
      ),
    );
    navigator.push(route);
    await Future<void>.delayed(Duration.zero);
    try {
      return await action();
    } finally {
      if (route.isActive) navigator.removeRoute(route);
    }
  }

  Future<void> _bootstrap(SyncProvider sync) async {
    setState(() => _message = null);
    final l10n = AppLocalizations.of(context)!;
    try {
      if (!await _saveDestination(sync)) return;
      if (!await _ensurePlaintextConsent(sync)) return;
      await _runWithBlockingProgress(
        sync.bootstrapFromSnapshot,
        l10n.backupPageSyncProgressImporting,
      );
      if (!mounted) return;
      setState(() => _message = l10n.backupPageSyncSnapshotImported);
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = error.toString());
    }
  }

  Future<bool> _ensurePlaintextConsent(SyncProvider sync) async {
    if (sync.plaintextConsentAccepted) return true;
    if (!mounted) return false;
    final l10n = AppLocalizations.of(context)!;
    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.backupPageSyncPlaintextConsentTitle),
        content: SizedBox(
          width: 420,
          child: Text(l10n.backupPageSyncPlaintextConsentBody),
        ),
        actions: [
          IosTextButton(
            label: l10n.backupPageSyncFirstUploadCancel,
            onPressed: () => Navigator.of(ctx).pop(false),
          ),
          IosTextButton(
            label: l10n.backupPageSyncPlaintextConsentConfirm,
            onPressed: () => Navigator.of(ctx).pop(true),
          ),
        ],
      ),
    );
    if (accepted != true) return false;
    await sync.acceptPlaintextConsent();
    return true;
  }

  Future<void> _verifyFiles(SyncProvider sync) async {
    setState(() => _message = null);
    final l10n = AppLocalizations.of(context)!;
    final mode = await showDialog<SyncFileVerifyMode>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.backupPageSyncVerify),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n.backupPageSyncVerifyHint),
            const SizedBox(height: 12),
            IosTextButton(
              label: l10n.backupPageSyncVerifyRemote,
              onPressed: () => Navigator.of(ctx).pop(SyncFileVerifyMode.remote),
            ),
            IosTextButton(
              label: l10n.backupPageSyncVerifyLocal,
              onPressed: () => Navigator.of(ctx).pop(SyncFileVerifyMode.local),
            ),
          ],
        ),
        actions: [
          IosTextButton(
            label: l10n.backupPageSyncFirstUploadCancel,
            onPressed: () => Navigator.of(ctx).pop(),
          ),
        ],
      ),
    );
    if (mode == null || !mounted) return;
    try {
      final result = await _runWithBlockingProgress(
        () => sync.verifyFiles(mode),
        l10n.backupPageSyncVerifyRunning,
      );
      if (!mounted) return;
      if (result == null) {
        setState(() => _message = l10n.backupPageSyncVerifyNeedsSession);
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (ctx) => _SyncVerifyResultDialog(result: result),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = error.toString());
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _message = null);
    try {
      await action();
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = error.toString());
    }
  }

  Future<void> _uploadBaseline(SyncProvider sync) async {
    final l10n = AppLocalizations.of(context)!;
    await _run(() async {
      final metadata = await sync.uploadSnapshot();
      if (!mounted) return;
      setState(
        () => _message = metadata == null
            ? l10n.backupPageSyncNeedsDestination
            : l10n.backupPageSyncBaselineUploaded,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final sync = context.watch<SyncProvider>();
    final cs = Theme.of(context).colorScheme;
    final lastRun = sync.status.lastRunAt;
    final message = _message ?? sync.message;

    return SectionCard(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.backupPageIncrementalSync,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              l10n.backupPageIncrementalSyncHint,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.65),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              l10n.backupPageSyncFileCategories,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.6),
              ),
            ),
            for (final category in _fileCategories)
              Row(
                children: [
                  Icon(
                    category.icon,
                    size: 16,
                    color: cs.onSurface.withValues(alpha: 0.7),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      category.label(l10n),
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                  IosSwitch(
                    value: sync.config.fileScope.includes(category),
                    onChanged: sync.busy
                        ? null
                        : (value) => unawaited(
                            _toggleFileCategory(sync, category, value),
                          ),
                  ),
                ],
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.backupPageSyncEnable,
                    style: TextStyle(
                      fontSize: 14,
                      color: cs.onSurface.withValues(alpha: 0.85),
                    ),
                  ),
                ),
                IosSwitch(
                  value: sync.isEnabled,
                  onChanged: sync.busy ? null : (value) => _toggle(sync, value),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              sync.isEnabled
                  ? l10n.backupPageSyncEnabled
                  : l10n.backupPageSyncDisabled,
              style: TextStyle(
                fontSize: 12,
                color: sync.isEnabled
                    ? cs.primary
                    : cs.onSurface.withValues(alpha: 0.55),
              ),
            ),
            if (lastRun != null) ...[
              const SizedBox(height: 4),
              Text(
                l10n.backupPageSyncLastRun(
                  MaterialLocalizations.of(context).formatTimeOfDay(
                    TimeOfDay.fromDateTime(lastRun.toLocal()),
                    alwaysUse24HourFormat: true,
                  ),
                ),
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurface.withValues(alpha: 0.55),
                ),
              ),
            ],
            if (sync.busy || sync.fileSyncRunning) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
            if (sync.fileSyncRunning) ...[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: IosTextButton(
                  label: l10n.backupPageSyncCancelFileSync,
                  onPressed: () {
                    sync.cancelFileSync();
                    setState(
                      () => _message = l10n.backupPageSyncFileSyncCancelled,
                    );
                  },
                ),
              ),
            ],
            if (sync.isEnabled) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  IosTextButton(
                    label: l10n.backupPageSyncNow,
                    onPressed: sync.busy ? null : () => _run(sync.syncNow),
                  ),
                  const SizedBox(width: 4),
                  IosTextButton(
                    label: l10n.backupPageSyncUploadBaseline,
                    onPressed: sync.busy ? null : () => _uploadBaseline(sync),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: IosTextButton(
                  label: l10n.backupPageSyncRestoreSnapshot,
                  onPressed: sync.busy ? null : () => _bootstrap(sync),
                ),
              ),
            ],
            if (sync.isEnabled) ...[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: IosTextButton(
                  label: l10n.backupPageSyncVerify,
                  onPressed: sync.busy ? null : () => _verifyFiles(sync),
                ),
              ),
            ],
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerLeft,
              child: IosTextButton(
                label: l10n.backupPageSyncRecycleBin,
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => const SyncRecycleBinDialog(),
                ),
              ),
            ),
            if (sync.fileSyncBlocked) ...[
              const SizedBox(height: 8),
              Text(
                l10n.backupPageSyncFileIndexRollback,
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ] else if (sync.status.lastError != null &&
                message != sync.status.lastError.toString()) ...[
              const SizedBox(height: 8),
              Text(
                l10n.backupPageSyncLastError(sync.status.lastError.toString()),
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ],
            if (sync.needsFileBaselineReset) ...[
              const SizedBox(height: 8),
              Text(
                l10n.backupPageSyncFileBaselineReset,
                style: TextStyle(
                  fontSize: 12,
                  color: cs.onSurface.withValues(alpha: 0.7),
                ),
              ),
            ],
            if (sync.historyExpiredReinitialized) ...[
              const SizedBox(height: 4),
              Text(
                l10n.backupPageSyncHistoryReinitialized,
                style: TextStyle(fontSize: 12, color: cs.primary),
              ),
            ],
            if (message != null && message.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(message, style: TextStyle(fontSize: 12, color: cs.error)),
            ],
          ],
        ),
      ),
    );
  }
}

String _formatFileSize(int bytes) {
  const kb = 1024;
  const mb = kb * 1024;
  const gb = mb * 1024;
  if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
  if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(2)} MB';
  if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(1)} KB';
  return '$bytes B';
}

class _InitialUploadDialog extends StatelessWidget {
  const _InitialUploadDialog({
    required this.totalsFuture,
    required this.databaseBytesFuture,
    required this.scope,
    required this.categoryRoots,
  });

  final Future<SyncFileScanTotals?> totalsFuture;
  final Future<int> databaseBytesFuture;
  final BackupScope scope;
  final Map<BackupCategory, List<String>> categoryRoots;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(l10n.backupPageSyncFirstUploadTitle),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.backupPageSyncFirstUploadBody,
                style: TextStyle(
                  fontSize: 13,
                  color: cs.onSurface.withValues(alpha: 0.75),
                ),
              ),
              const SizedBox(height: 12),
              FutureBuilder<SyncFileScanTotals?>(
                future: totalsFuture,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return Row(
                      children: [
                        const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        const SizedBox(width: 8),
                        Text(l10n.backupPageSyncFirstUploadCalculating),
                      ],
                    );
                  }
                  final totals = snapshot.data;
                  if (totals == null) {
                    return const SizedBox.shrink();
                  }
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        l10n.backupPageSyncFirstUploadTotal(
                          totals.totalFiles,
                          _formatFileSize(totals.totalBytes),
                        ),
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      FutureBuilder<int>(
                        future: databaseBytesFuture,
                        builder: (context, dbSnapshot) {
                          final bytes = dbSnapshot.data ?? 0;
                          if (dbSnapshot.connectionState !=
                                  ConnectionState.done ||
                              bytes <= 0) {
                            return const SizedBox.shrink();
                          }
                          return Text(
                            l10n.backupPageSyncFirstUploadDatabase(
                              _formatFileSize(bytes),
                            ),
                            style: const TextStyle(fontSize: 12),
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                      for (final category in categoryRoots.keys)
                        if (scope.includes(category))
                          Padding(
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Row(
                              children: [
                                Icon(category.icon, size: 16),
                                const SizedBox(width: 8),
                                Expanded(child: Text(category.label(l10n))),
                                Text(
                                  l10n.backupPageSyncFirstUploadTotal(
                                    totals.filesForRoots(
                                      categoryRoots[category]!,
                                    ),
                                    _formatFileSize(
                                      totals.bytesForRoots(
                                        categoryRoots[category]!,
                                      ),
                                    ),
                                  ),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ],
                            ),
                          ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
      actions: [
        IosTextButton(
          label: l10n.backupPageSyncFirstUploadCancel,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        IosTextButton(
          label: l10n.backupPageSyncFirstUploadContinue,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
  }
}

class _SyncVerifyResultDialog extends StatelessWidget {
  const _SyncVerifyResultDialog({required this.result});

  final SyncFileVerifyResult result;

  Widget _section(String title, List<String> items) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 2),
          for (final item in items.take(50))
            Text(item, style: const TextStyle(fontSize: 12)),
          if (items.length > 50)
            Text(
              '… +${items.length - 50}',
              style: const TextStyle(fontSize: 12),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(l10n.backupPageSyncVerifyResultTitle),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(l10n.backupPageSyncVerifyChecked(result.checkedFiles)),
              const SizedBox(height: 8),
              if (result.ok)
                Text(
                  l10n.backupPageSyncVerifyOk,
                  style: TextStyle(color: cs.primary),
                )
              else ...[
                _section(
                  l10n.backupPageSyncVerifySizeMismatch(
                    result.sizeMismatch.length,
                  ),
                  result.sizeMismatch,
                ),
                _section(
                  l10n.backupPageSyncVerifyMissing(result.missing.length),
                  result.missing,
                ),
                _section(
                  l10n.backupPageSyncVerifyExtra(result.extra.length),
                  result.extra,
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        IosTextButton(
          label: l10n.backupPageSyncFirstUploadContinue,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
