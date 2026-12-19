import 'dart:async';

import 'package:Kelivo/core/services/sync/sync_controller.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('runs immediately and then on the record timer', () {
    fakeAsync((async) {
      var records = 0;
      final controller = SyncController(
        recordRunner: () async {
          records += 1;
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      async.flushMicrotasks();
      expect(records, 1);

      async.elapse(const Duration(seconds: 29));
      async.flushMicrotasks();
      expect(records, 1);

      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(records, 2);
    });
  });

  test('runs the file runner on its own interval', () {
    fakeAsync((async) {
      var records = 0;
      var files = 0;
      final controller = SyncController(
        recordRunner: () async {
          records += 1;
        },
        fileRunner: () async {
          files += 1;
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      async.flushMicrotasks();
      expect(records, 1);
      expect(files, 0);

      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(files, 1);
      expect(records, 1);

      async.elapse(const Duration(minutes: 5) - const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(files, 2);
      expect(records, 11);
    });
  });

  test('stop cancels timers and start runs again immediately', () {
    fakeAsync((async) {
      var records = 0;
      final controller = SyncController(
        recordRunner: () async {
          records += 1;
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      async.flushMicrotasks();
      controller.stop();

      async.elapse(const Duration(minutes: 2));
      async.flushMicrotasks();
      expect(records, 1);

      controller.start();
      async.flushMicrotasks();
      expect(records, 2);
    });
  });

  test('does not overlap two runs of the same lane', () {
    fakeAsync((async) {
      var records = 0;
      final gate = Completer<void>();
      final controller = SyncController(
        recordRunner: () {
          records += 1;
          return gate.future;
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      async.flushMicrotasks();
      expect(records, 1);

      unawaited(controller.runNow());
      async.flushMicrotasks();
      expect(records, 1);

      gate.complete();
      async.flushMicrotasks();

      unawaited(controller.runNow());
      async.flushMicrotasks();
      expect(records, 2);
    });
  });

  test('runRecordsNow only runs the record lane', () {
    fakeAsync((async) {
      var records = 0;
      var files = 0;
      final controller = SyncController(
        recordRunner: () async {
          records += 1;
        },
        fileRunner: () async {
          files += 1;
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      async.flushMicrotasks();
      expect(records, 1);
      expect(files, 0);

      unawaited(controller.runRecordsNow());
      async.flushMicrotasks();
      expect(records, 2);
      expect(files, 0);
    });
  });

  test('records an error without stopping the timer', () {
    fakeAsync((async) {
      var records = 0;
      final controller = SyncController(
        recordRunner: () async {
          records += 1;
          throw StateError('boom');
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      async.flushMicrotasks();
      expect(controller.status.lastError, isA<StateError>());

      async.elapse(const Duration(seconds: 30));
      async.flushMicrotasks();
      expect(records, 2);
    });
  });
}
