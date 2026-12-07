import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/main.dart';

import 'overview_test.dart' as overview_fixture;
import 'support.dart' as fixture;

const technical =
    "The Bridge could not register the next assignment: 'This build target is not supported by the existing deploy adapter.'";

Json blockedAutomation() => {
  ...fixture.automation('demo'),
  'post_review': {
    'state': 'blocked',
    'blocked_by': 'technical_blocker',
    'owner_decision_resolved': true,
    'reason':
        "propose_next_assignment with exact corrected plan failed: 'This build target is not supported by the existing deploy adapter.' No proposal registered.",
  },
};

({MonitorController c, fixture.FakeApi api, fixture.FakeEvents events, DateTime Function() now, void Function(Duration) advance}) harness() {
  var t = DateTime.utc(2026, 11, 2, 12);
  final api = fixture.FakeApi(), events = fixture.FakeEvents();
  final c = MonitorController(
    api,
    events,
    pollSchedule: const [Duration(milliseconds: 20), Duration(milliseconds: 40)],
    clock: () => t,
  );
  return (c: c, api: api, events: events, now: () => t, advance: (d) => t = t.add(d));
}

void main() {
  group('screen state matches the backend after each transition', () {
    test('approval result re-reads overview and project state, then reports the independent technical blocker', () async {
      final h = harness();
      await h.c.start();
      await fixture.flush();
      expect(h.c.automation.peek()?.raw['post_review'], isNull);
      var getsBefore = 0;
      h.api.handlers['overview'] = () async {
        getsBefore++;
        return h.api.current;
      };
      // The backend, after the owner's decision clears, still holds the technical failure.
      h.api.handlers['projects/demo/automation'] = () async => blockedAutomation();
      h.advance(const Duration(minutes: 3));
      final result = await h.c.mutate('approvals/x/decision', {}, 'decision', localOnly: false);
      expect(result['_view_refresh_failed'], false);
      expect(getsBefore, greaterThanOrEqualTo(1));
      expect(object(h.c.automation.peek()?.raw['post_review'])['blocked_by'], 'technical_blocker');
      expect(h.c.lastRefresh.peek(), h.now(), reason: 'last refresh time moved to the approval refresh');
      await h.c.dispose();
    });

    test('a refused approval (stale view) still re-reads durable state', () async {
      final h = harness();
      await h.c.start();
      await fixture.flush();
      var reads = 0;
      h.api.handlers['projects/demo/automation'] = () async {
        reads++;
        return fixture.automation('demo');
      };
      h.api.onPost = (_, _, _) async => throw BridgeFailure('This decision was already handled.');
      await expectLater(h.c.mutate('approvals/x/decision', {}, 'decision', localOnly: false), throwsA(isA<BridgeFailure>()));
      await fixture.flush();
      await fixture.flush();
      expect(reads, greaterThanOrEqualTo(1));
      await h.c.dispose();
    });

    test('returning to Overview or resuming a suspended tab shows state that changed while away', () async {
      final h = harness();
      await h.c.start();
      await fixture.flush();
      expect(h.c.project?.active, isNull);
      // While the tab was suspended no events were delivered; the backend started an execution.
      h.api.current = fixture.overview(active: true);
      h.advance(const Duration(hours: 2));
      await h.c.returnedToForeground();
      expect(h.c.project?.active?.id, 'running');
      expect(h.c.project?.active?.state, 'running');
      expect(h.c.lastRefresh.peek(), h.now());
      // Finished meanwhile; the page was left again, and navigating back shows it finished.
      h.c.leftForeground();
      h.api.current = fixture.overview(latest: 'e2');
      h.advance(const Duration(minutes: 5));
      await h.c.returnedToForeground();
      expect(h.c.project?.active, isNull);
      expect(h.c.project?.latestResult?.id, 'e2');
      await h.c.dispose();
    });
  });

  group('live connection loss and recovery', () {
    test('stream error marks stale, polls until the backend is read, reopens the stream, and stops polling on open', () async {
      final h = harness();
      await h.c.start();
      await fixture.flush();
      h.events.send('bridge-events', 'open', {});
      await fixture.flush();
      expect(h.c.live.peek(), true);
      final opened = h.events.connections['bridge-events']!.length;
      var polls = 0;
      h.api.handlers['overview'] = () async {
        polls++;
        return polls < 2 ? throw BridgeFailure('offline') : fixture.overview(active: true);
      };
      h.events.send('bridge-events', 'error', {});
      expect(h.c.live.peek(), false);
      expect(h.c.connected.peek(), false, reason: 'shown as disconnected immediately');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(polls, greaterThanOrEqualTo(2), reason: 'fallback polling retried after the failure');
      expect(h.c.connected.peek(), true);
      expect(h.c.project?.active?.state, 'running', reason: 'polled state reached the screen with no live stream');
      expect(h.events.connections['bridge-events']!.length, greaterThan(opened), reason: 'the stream was reopened');
      // New connection opens: polling stops and a full re-read happens.
      h.events.send('bridge-events', 'open', {});
      await fixture.flush();
      expect(h.c.live.peek(), true);
      final settled = polls;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(polls - settled, lessThanOrEqualTo(1), reason: 'only the open-triggered re-read, no more polling');
      await h.c.dispose();
    });

    test('overview events received after reconnect update the screen', () async {
      final h = harness();
      await h.c.start();
      await fixture.flush();
      h.events.send('bridge-events', 'error', {});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      h.events.send('bridge-events', 'open', {});
      await fixture.flush();
      h.events.send('bridge-events', 'overview', fixture.overview(active: true));
      await fixture.flush();
      expect(h.c.project?.active?.id, 'running');
      expect(h.c.live.peek(), true);
      await h.c.dispose();
    });

    test('polling does not run while the live stream is healthy', () async {
      final h = harness();
      var gets = 0;
      await h.c.start();
      await fixture.flush();
      h.events.send('bridge-events', 'open', {});
      await fixture.flush();
      h.api.handlers['overview'] = () async {
        gets++;
        return h.api.current;
      };
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(gets, 0);
      await h.c.dispose();
    });
  });

  group('what the Overview displays', () {
    Future<void> show(WidgetTester t, {required Json automation, List<Json>? executions}) async {
      await overview_fixture.boot(
        t,
        executions ?? [overview_fixture.execution('e1', review: 'reviewed', accepted: true, finished: DateTime.utc(2026, 11, 2, 11))],
        review: overview_fixture.reviewed('e1'),
        automation: automation,
      );
    }

    testWidgets('previous completion is separate from current activity; technical blocker survives the decision', (t) async {
      await show(t, automation: blockedAutomation());
      expect(find.text('Run completed'), findsOneWidget);
      expect(find.textContaining('Nothing is running'), findsOneWidget);
      expect(find.text('Blocked'), findsWidgets);
      expect(find.text('Technical blocker'), findsOneWidget);
      expect(find.textContaining('This build target is not supported'), findsOneWidget);
      expect(find.textContaining('waiting for ChatGPT'), findsNothing);
      expect(find.text('Running'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('Running appears only for an execution whose start is recorded', (t) async {
      await show(
        t,
        automation: fixture.automation('demo'),
        executions: [
          overview_fixture.execution('e2', lifecycle: 'queued'),
          overview_fixture.execution('e1', review: 'reviewed', accepted: true, finished: DateTime.utc(2026, 11, 2, 11)),
        ],
      );
      expect(find.text('Running'), findsNothing);
      expect(find.text('Queued'), findsWidgets);
      await t.pumpWidget(const SizedBox());
      await show(
        t,
        automation: fixture.automation('demo'),
        executions: [
          overview_fixture.execution('e2', lifecycle: 'running', started: DateTime.utc(2026, 11, 2, 12)),
          overview_fixture.execution('e1', review: 'reviewed', accepted: true, finished: DateTime.utc(2026, 11, 2, 11)),
        ],
      );
      expect(find.text('Running'), findsWidgets);
      await t.pumpWidget(const SizedBox());
    });
  });

  group('the real app wiring', () {
    testWidgets('navigating back to Overview and resuming the tab re-read the backend; banner shows live, polling and disconnected', (t) async {
      t.view.physicalSize = const Size(1400, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var now = DateTime.utc(2026, 11, 2, 12);
      final c = MonitorController(
        api,
        events,
        pollSchedule: const [Duration(hours: 1)],
        clock: () => now,
      );
      var overviewReads = 0;
      api.handlers['overview'] = () async {
        overviewReads++;
        return api.current;
      };
      await t.pumpWidget(BridgeApp(controller: c));
      await t.pump();
      await t.pump();
      events.send('bridge-events', 'open', {});
      await t.pump();
      await t.pump();
      expect(find.textContaining('Live. Last updated'), findsOneWidget);
      final base = overviewReads;
      await t.tap(find.text('History').last);
      await t.pump();
      expect(overviewReads, base, reason: 'leaving Overview reads nothing');
      api.current = fixture.overview(active: true);
      await t.tap(find.text('Overview').last);
      await t.pump();
      await t.pump();
      expect(overviewReads, greaterThan(base));
      expect(c.project?.active?.state, 'running');
      final afterNav = overviewReads;
      api.current = fixture.overview(latest: 'e2');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      await t.pump();
      expect(overviewReads, greaterThan(afterNav));
      expect(c.project?.active, isNull);
      events.send('bridge-events', 'error', {});
      await t.pump();
      // A background disconnect is announced only after 10 continuous seconds while visible.
      expect(find.textContaining('Disconnected'), findsNothing, reason: 'not before 10 seconds');
      now = now.add(const Duration(seconds: 9));
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('Disconnected'), findsNothing, reason: 'still inside the window');
      now = now.add(const Duration(seconds: 1));
      await t.pump(const Duration(seconds: 1));
      expect(find.textContaining('Disconnected'), findsWidgets);
      await t.pumpWidget(const SizedBox());
      await c.dispose();
    });
  });
}
