import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../core/providers/sync_provider.dart';
import '../../../core/services/sync/sync_recycle_bin.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/ios_text_button.dart';

class SyncRecycleBinDialog extends StatefulWidget {
  const SyncRecycleBinDialog({super.key});

  @override
  State<SyncRecycleBinDialog> createState() => _SyncRecycleBinDialogState();
}

class _SyncRecycleBinDialogState extends State<SyncRecycleBinDialog> {
  Future<List<SyncRecycleEntry>>? _future;
  String? _message;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    setState(() {
      _future = context.read<SyncProvider>().listRecycleBin();
    });
  }

  Future<void> _restore(SyncRecycleEntry entry) async {
    final l10n = AppLocalizations.of(context)!;
    final restored = await context.read<SyncProvider>().restoreFromRecycleBin(
      entry.id,
    );
    if (!mounted) return;
    if (restored) {
      setState(() {
        _message = null;
        _future = context.read<SyncProvider>().listRecycleBin();
      });
    } else {
      setState(() => _message = l10n.backupPageSyncRecycleBinRestoreFailed);
    }
  }

  static String _formatDate(int ms) {
    final date = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} '
        '${two(date.hour)}:${two(date.minute)}';
  }

  static int _remainingDays(SyncRecycleEntry entry) {
    final remaining = entry.expiresAtMs - DateTime.now().millisecondsSinceEpoch;
    if (remaining <= 0) return 0;
    return (remaining / Duration.millisecondsPerDay).ceil();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text(l10n.backupPageSyncRecycleBin),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.backupPageSyncRecycleBinNote,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.65),
              ),
            ),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 360),
              child: FutureBuilder<List<SyncRecycleEntry>>(
                future: _future,
                builder: (context, snapshot) {
                  if (!snapshot.hasData) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: CircularProgressIndicator()),
                    );
                  }
                  final entries = snapshot.data!;
                  if (entries.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Text(l10n.backupPageSyncRecycleBinEmpty),
                    );
                  }
                  return ListView.separated(
                    shrinkWrap: true,
                    itemCount: entries.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 4),
                    itemBuilder: (context, index) {
                      final entry = entries[index];
                      return Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  entry.path,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                                Text(
                                  '${_formatDate(entry.deletedAtMs)} · '
                                  '${l10n.backupPageSyncRecycleBinDays(_remainingDays(entry))}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: cs.onSurface.withValues(alpha: 0.55),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IosTextButton(
                            label: l10n.backupPageSyncRecycleBinRestore,
                            onPressed: () => _restore(entry),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
            if (_message != null) ...[
              const SizedBox(height: 8),
              Text(_message!, style: TextStyle(fontSize: 12, color: cs.error)),
            ],
          ],
        ),
      ),
      actions: [
        IosTextButton(
          label: MaterialLocalizations.of(context).closeButtonLabel,
          onPressed: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
