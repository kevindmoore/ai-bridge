import 'dart:async';

import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/state/connection_warning.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/main.dart';

import 'support.dart' as fixture;

/// The background connection warning: shown only after 10 continuous seconds of failure while the
/// page is visible; hidden and reset while hidden; checked afresh on return; cleared on recovery;
/// stale answers ignored. Failures of something the owner just did stay immediate.
void main() {
  late DateTime now;
  late ConnectionWarning w;
  void tick(int seconds) {
    now = now.add(Duration(seconds: seconds));
    w.evaluate();
  }

  setUp(() {
    now = DateTime.utc(2026, 11, 14, 12);
    w = ConnectionWarning(now: () => now);
  });

  group('transitions', () {
    test(
      'nothing before 10 continuous seconds; the warning appears at exactly 10',
      () {
        w.failed(w.begin());
        tick(9);
        expect(w.warn.peek(), isFalse);
        tick(1);
        expect(w.warn.peek(), isTrue);
      },
    );

    test('a success inside the window resets the count', () {
      w.failed(w.begin());
      tick(8);
      w.recovered(w.begin());
      w.failed(w.begin());
      tick(8);
      expect(
        w.warn.peek(),
        isFalse,
        reason: 'the second failure counts from its own start',
      );
      tick(2);
      expect(w.warn.peek(), isTrue);
    });

    test('recovery clears a shown warning at once', () {
      w.failed(w.begin());
      tick(12);
      expect(w.warn.peek(), isTrue);
      w.recovered(w.begin());
      expect(w.warn.peek(), isFalse);
      tick(30);
      expect(w.warn.peek(), isFalse, reason: 'no leftover count');
    });

    test('hidden: the warning is hidden, the count is reset, and failures while hidden count '
        'for nothing', () {
      w.failed(w.begin());
      tick(12);
      expect(w.warn.peek(), isTrue);
      w.hide();
      expect(w.warn.peek(), isFalse);
      w.failed(w.begin());
      tick(60);
      expect(
        w.warn.peek(),
        isFalse,
        reason: 'nothing accumulates while hidden',
      );
    });

    test('on return the check is afresh: a failing re-read needs its own 10 seconds', () {
      w.failed(w.begin());
      tick(12);
      w.hide();
      tick(120);
      w.show();
      expect(
        w.warn.peek(),
        isFalse,
        reason: 'nothing carried over from before',
      );
      w.failed(w.begin()); // the re-read on return fails
      tick(9);
      expect(w.warn.peek(), isFalse);
      tick(1);
      expect(w.warn.peek(), isTrue);
    });

    test('on return, a successful re-read leaves no warning', () {
      w.failed(w.begin());
      tick(12);
      w.hide();
      w.show();
      w.recovered(w.begin());
      tick(60);
      expect(w.warn.peek(), isFalse);
    });

    test('a failure that was in flight when the page was hidden is stale', () {
      final inFlight = w.begin();
      w.hide();
      w.show();
      w.failed(inFlight);
      tick(60);
      expect(w.warn.peek(), isFalse);
    });

    test('a late success that began before a newer failure does not clear the warning', () {
      final older = w.begin();
      final newer = w.begin();
      w.failed(newer);
      tick(12);
      expect(w.warn.peek(), isTrue);
      w.recovered(older);
      expect(
        w.warn.peek(),
        isTrue,
        reason: 'an older answer cannot clear a newer failure',
      );
    });

    test('a late failure that began before a success is ignored', () {
      final older = w.begin();
      final newer = w.begin();
      w.recovered(newer);
      w.failed(older);
      tick(60);
      expect(w.warn.peek(), isFalse);
    });
  });

  group('wired to the controller', () {
    Future<void> pumpApp(WidgetTester tester, MonitorController c) async {
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(BridgeApp(controller: c, start: false));
      await tester.pump();
    }

    testWidgets('a background read failure shows the banner only after 10 seconds and clears on '
        'recovery', (tester) async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var t = DateTime.utc(2026, 11, 14, 12);
      final c = MonitorController(api, events, clock: () => t);
      await c.refreshAll();
      expect(c.connected.value, isTrue);
      await pumpApp(tester, c);
      api.handlers['overview'] = () async => throw BridgeFailure('down');
      await c.refreshAll();
      await tester.pump();
      expect(
        c.connected.value,
        isFalse,
        reason: 'actions are disabled at once',
      );
      expect(find.textContaining('Disconnected'), findsNothing);
      t = t.add(const Duration(seconds: 9));
      c.connectionWarning.evaluate();
      await tester.pump();
      expect(find.textContaining('Disconnected'), findsNothing);
      t = t.add(const Duration(seconds: 1));
      await tester.pump(
        const Duration(seconds: 1),
      ); // the app's own once-a-second check
      expect(find.textContaining('Disconnected'), findsWidgets);
      api.handlers.remove('overview');
      await c.refreshAll();
      await tester.pump();
      expect(find.textContaining('Disconnected'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'hiding the page hides the warning; returning re-reads and starts a fresh count',
      (tester) async {
        final api = fixture.FakeApi(), events = fixture.FakeEvents();
        var t = DateTime.utc(2026, 11, 14, 12);
        final c = MonitorController(api, events, clock: () => t);
        await c.refreshAll();
        api.handlers['overview'] = () async => throw BridgeFailure('down');
        await c.refreshAll();
        t = t.add(const Duration(seconds: 11));
        c.connectionWarning.evaluate();
        expect(c.connectionWarning.warn.value, isTrue);
        c.leftForeground();
        expect(c.connectionWarning.warn.value, isFalse);
        t = t.add(const Duration(minutes: 5));
        c.connectionWarning.evaluate();
        expect(
          c.connectionWarning.warn.value,
          isFalse,
          reason: 'hidden: nothing shown',
        );
        await c.returnedToForeground(); // the re-read fails again: a fresh count starts now
        expect(c.connectionWarning.warn.value, isFalse);
        t = t.add(const Duration(seconds: 9));
        c.connectionWarning.evaluate();
        expect(c.connectionWarning.warn.value, isFalse);
        t = t.add(const Duration(seconds: 1));
        c.connectionWarning.evaluate();
        expect(c.connectionWarning.warn.value, isTrue);
      },
    );

    testWidgets('a stream error and a half-open watchdog feed the same count; a live event '
        'recovers', (tester) async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var t = DateTime.utc(2026, 11, 14, 12);
      final c = MonitorController(api, events, clock: () => t);
      await c.start();
      events.send('bridge-events', 'error', {});
      await tester.pump();
      expect(c.connectionWarning.warn.value, isFalse);
      t = t.add(const Duration(seconds: 10));
      c.connectionWarning.evaluate();
      expect(c.connectionWarning.warn.value, isTrue);
      events.send('bridge-events', 'heartbeat', {'interval_seconds': 15});
      await tester.pump();
      expect(c.connectionWarning.warn.value, isFalse);
      unawaited(c.dispose());
      await tester.pump();
    });

    testWidgets(
      'a failed user action is reported at once, with no 10-second wait',
      (tester) async {
        final api = fixture.FakeApi(), events = fixture.FakeEvents();
        final c = MonitorController(api, events);
        await c.refreshAll();
        api.onPost = (path, body, action) async =>
            throw BridgeFailure('Not saved', submission: Submission.notSaved);
        Object? failure;
        try {
          await c.mutate(
            'approvals/demo/x',
            {'outcome': 'approve'},
            'decision',
            localOnly: false,
          );
        } catch (e) {
          failure = e;
        }
        expect(
          failure,
          isA<BridgeFailure>(),
          reason: 'the owner sees the failure immediately',
        );
        expect(
          c.connectionWarning.warn.value,
          isFalse,
          reason: 'and it is not a connection warning',
        );
        unawaited(c.dispose());
        await tester.pump();
      },
    );
  });
}
