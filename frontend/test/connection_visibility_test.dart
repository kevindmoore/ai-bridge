import 'dart:async';

import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// m95 review finding: a network-reconnect signal is not a page-visibility signal. A hidden tab
/// that receives `networkBack` and fails to refresh must accumulate no warning, however long it
/// stays hidden. Only an actual resume makes the page visible again, re-reads, and starts a fresh
/// 10-second failure interval. Tested through the real event wiring, not only the helper class.
void main() {
  Future<void> failing(fixture.FakeApi api) async {
    api.handlers['overview'] = () async => throw BridgeFailure('down');
  }

  group('controller wiring', () {
    test('hidden tab: networkBack + failed refresh + more than 10 seconds: no warning', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var now = DateTime.utc(2026, 11, 14, 12);
      final c = MonitorController(api, events, clock: () => now);
      await c.start();
      await c.refreshAll();
      c.leftForeground(); // the tab is hidden
      await failing(api);
      events.networkBackController.add(null); // `online` fires while hidden
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(seconds: 11));
      c.connectionWarning.evaluate();
      expect(
        c.connectionWarning.warn.value,
        isFalse,
        reason: 'nothing accumulates while hidden',
      );
      now = now.add(const Duration(minutes: 10));
      c.connectionWarning.evaluate();
      expect(c.connectionWarning.warn.value, isFalse);
      unawaited(c.dispose());
    });

    test('actual resume re-reads and needs its own full interval of visible failure', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var now = DateTime.utc(2026, 11, 14, 12);
      final c = MonitorController(api, events, clock: () => now);
      await c.start();
      await c.refreshAll();
      c.leftForeground();
      await failing(api);
      events.networkBackController.add(null);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(minutes: 5));
      var reads = 0;
      api.handlers['overview'] = () async {
        reads++;
        throw BridgeFailure('down');
      };
      await c.returnedToForeground(); // the actual resume
      expect(reads, greaterThan(0), reason: 'resume re-reads');
      expect(
        c.connectionWarning.warn.value,
        isFalse,
        reason: 'a fresh count starts at resume',
      );
      now = now.add(const Duration(seconds: 9));
      c.connectionWarning.evaluate();
      expect(c.connectionWarning.warn.value, isFalse);
      now = now.add(const Duration(seconds: 1));
      c.connectionWarning.evaluate();
      expect(c.connectionWarning.warn.value, isTrue);
      unawaited(c.dispose());
    });

    test('visible: networkBack with a failing refresh counts normally and recovery clears', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var now = DateTime.utc(2026, 11, 14, 12);
      final c = MonitorController(api, events, clock: () => now);
      await c.start();
      await c.refreshAll();
      await failing(api);
      events.networkBackController.add(null);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(seconds: 10));
      c.connectionWarning.evaluate();
      expect(
        c.connectionWarning.warn.value,
        isTrue,
        reason: 'visible failures still warn at 10s',
      );
      api.handlers.remove('overview');
      events.networkBackController.add(null);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(
        c.connectionWarning.warn.value,
        isFalse,
        reason: 'visible recovery clears it',
      );
      unawaited(c.dispose());
    });
  });

  group('through the app widget', () {
    testWidgets('hidden, networkBack, failed refresh, 11 seconds: no banner; actual resume then '
        'needs 10 visible seconds', (t) async {
      t.view.physicalSize = const Size(1000, 900);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var now = DateTime.utc(2026, 11, 14, 12);
      final c = MonitorController(api, events, clock: () => now);
      await t.pumpWidget(BridgeApp(controller: c));
      await t.pump();
      await t.pump();
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await t.pump();
      await failing(api);
      events.networkBackController.add(null);
      await t.pump();
      await t.pump();
      now = now.add(const Duration(seconds: 11));
      await t.pump(
        const Duration(seconds: 1),
      ); // the app's own once-a-second check
      expect(
        find.textContaining('Disconnected'),
        findsNothing,
        reason: 'hidden: no warning',
      );
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await t.pump();
      expect(
        find.textContaining('Disconnected'),
        findsNothing,
        reason: 'fresh interval at resume',
      );
      now = now.add(const Duration(seconds: 9));
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('Disconnected'), findsNothing);
      now = now.add(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('Disconnected'), findsWidgets);
      await t.pumpWidget(const SizedBox());
    });
  });
}
