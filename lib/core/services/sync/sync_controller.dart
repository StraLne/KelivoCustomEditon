import 'dart:async';

enum SyncTrigger { timer, immediate, resume }

final class SyncRunStatus {
  const SyncRunStatus({
    this.running = false,
    this.lastRunAt,
    this.lastError,
    this.lastTrigger,
  });

  final bool running;
  final DateTime? lastRunAt;
  final Object? lastError;
  final SyncTrigger? lastTrigger;
}

/// Foreground-only scheduler for record and file sync.
final class SyncController {
  SyncController({
    required this.recordRunner,
    this.fileRunner,
    this.recordInterval = const Duration(seconds: 30),
    this.fileInterval = const Duration(minutes: 5),
    this.startupFileDelay = const Duration(seconds: 10),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final Future<void> Function() recordRunner;
  final Future<void> Function()? fileRunner;
  final DateTime Function() _clock;
  final Duration recordInterval;
  final Duration fileInterval;
  final Duration startupFileDelay;

  final _statusController = StreamController<SyncRunStatus>.broadcast();
  Timer? _recordTimer;
  Timer? _fileTimer;
  Timer? _startupFileTimer;
  Future<void>? _recordInFlight;
  Future<void>? _fileInFlight;
  bool _foreground = false;
  bool _disposed = false;
  SyncRunStatus _status = const SyncRunStatus();

  SyncRunStatus get status => _status;
  Stream<SyncRunStatus> get statusStream => _statusController.stream;
  bool get isForeground => _foreground;

  void start() {
    if (_disposed || _foreground) return;
    _foreground = true;
    _recordTimer = Timer.periodic(
      recordInterval,
      (_) => unawaited(_runRecords(SyncTrigger.timer)),
    );
    _fileTimer = Timer.periodic(
      fileInterval,
      (_) => unawaited(_runFiles(SyncTrigger.timer)),
    );
    unawaited(_runRecords(SyncTrigger.resume));
    if (fileRunner != null) {
      if (startupFileDelay <= Duration.zero) {
        unawaited(_runFiles(SyncTrigger.resume));
      } else {
        _startupFileTimer = Timer(startupFileDelay, () {
          _startupFileTimer = null;
          if (_foreground && !_disposed) {
            unawaited(_runFiles(SyncTrigger.resume));
          }
        });
      }
    }
  }

  void stop() {
    _foreground = false;
    _recordTimer?.cancel();
    _recordTimer = null;
    _fileTimer?.cancel();
    _fileTimer = null;
    _startupFileTimer?.cancel();
    _startupFileTimer = null;
  }

  Future<void> runNow({
    SyncTrigger trigger = SyncTrigger.immediate,
    bool force = false,
  }) async {
    if (!_foreground || _disposed) return;
    if (force) {
      final record = _recordInFlight;
      if (record != null) await record;
      final file = _fileInFlight;
      if (file != null) await file;
      if (!_foreground || _disposed) return;
    }
    await Future.wait<void>(<Future<void>>[
      _runRecords(trigger),
      if (fileRunner != null) _runFiles(trigger),
    ]);
  }

  /// Runs only the record lane, e.g. after a local change is detected.
  Future<void> runRecordsNow({
    SyncTrigger trigger = SyncTrigger.immediate,
    bool force = false,
  }) async {
    if (!_foreground || _disposed) return;
    if (force) {
      final record = _recordInFlight;
      if (record != null) await record;
      if (!_foreground || _disposed) return;
    }
    await _runRecords(trigger);
  }

  void dispose() {
    stop();
    _disposed = true;
    unawaited(_statusController.close());
  }

  Future<void> _runRecords(SyncTrigger trigger) {
    final existing = _recordInFlight;
    if (existing != null) return existing;
    final future = _run(recordRunner, trigger);
    _recordInFlight = future;
    future.whenComplete(() {
      if (identical(_recordInFlight, future)) _recordInFlight = null;
    });
    return future;
  }

  Future<void> _runFiles(SyncTrigger trigger) {
    final runner = fileRunner;
    if (runner == null) return Future<void>.value();
    final existing = _fileInFlight;
    if (existing != null) return existing;
    final future = _run(runner, trigger);
    _fileInFlight = future;
    future.whenComplete(() {
      if (identical(_fileInFlight, future)) _fileInFlight = null;
    });
    return future;
  }

  Future<void> _run(Future<void> Function() runner, SyncTrigger trigger) async {
    _emit(
      SyncRunStatus(
        running: true,
        lastRunAt: _status.lastRunAt,
        lastError: _status.lastError,
        lastTrigger: trigger,
      ),
    );
    try {
      await runner();
      _emit(SyncRunStatus(lastRunAt: _clock(), lastTrigger: trigger));
    } catch (error) {
      _emit(
        SyncRunStatus(
          lastRunAt: _status.lastRunAt,
          lastError: error,
          lastTrigger: trigger,
        ),
      );
    }
  }

  void _emit(SyncRunStatus status) {
    _status = status;
    if (!_statusController.isClosed) _statusController.add(status);
  }
}
