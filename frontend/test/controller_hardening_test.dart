import 'dart:async';

import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// Scheduling, bounded read consistency, foreground coalescing and stamp bookkeeping of [MonitorController].
/// Controlled fake transport; fakeAsync drives timers so "no leftover timer" is an exact assertion.
Map<String, dynamic> stamped(
  Map<String, dynamic> body,
  String at, [
  String boot = 'boot-a',
  int? revision,
]) => {...body, 'generated_at': at, 'boot_id': boot, 'revision': ?revision};

final _t = DateTime.utc(2026, 11, 4, 12);

void main() {
  group('polling is single-owner', () {
    test('a stream error during an in-flight poll refresh leaves exactly one timer and one new stream per tick', () {
      fakeAsync((async) {
        final api = fixture.FakeApi(), events = fixture.FakeEvents();
        final c = MonitorController(
          api,
          events,
          pollSchedule: const [Duration(milliseconds: 10)],
        );
        unawaited(c.start());
        async.flushMicrotasks();
        events.send('bridge-events', 'error', {});
        expect(
          async.pendingTimers.length,
          1,
          reason: 'one poll timer after the stream failed',
        );
        final held = Completer<Json>();
        api.handlers['overview'] = () => held.future;
        async.elapse(
          const Duration(milliseconds: 10),
        ); // the poll fires: new stream, refresh in flight
        final opened = events.connections['bridge-events']!.length;
        events.send(
          'bridge-events',
          'error',
          {},
        ); // the new stream fails while the refresh is in flight
        held.complete(api.current);
        api.handlers.remove('overview');
        async.flushMicrotasks();
        expect(
          async.pendingTimers.length,
          1,
          reason: 'at most one polling timer',
        );
        async.elapse(const Duration(milliseconds: 10));
        expect(
          events.connections['bridge-events']!.length,
          opened + 1,
          reason: 'one stream reopened per poll tick',
        );
        // Streaming returns: polling stops and nothing is left pending.
        events.send('bridge-events', 'open', {});
        async.flushMicrotasks();
        expect(c.live.peek(), true);
        expect(async.pendingTimers, isEmpty);
        unawaited(c.dispose());
        async.flushMicrotasks();
      });
    });

    test('disposal during an in-flight poll cancels pending work', () {
      fakeAsync((async) {
        final api = fixture.FakeApi(), events = fixture.FakeEvents();
        final c = MonitorController(
          api,
          events,
          pollSchedule: const [Duration(milliseconds: 10)],
        );
        unawaited(c.start());
        async.flushMicrotasks();
        events.send('bridge-events', 'error', {});
        final held = Completer<Json>();
        api.handlers['overview'] = () => held.future;
        async.elapse(const Duration(milliseconds: 10));
        unawaited(c.dispose());
        held.complete(api.current);
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group('bounded read consistency', () {
    MonitorController make(fixture.FakeApi api, fixture.FakeEvents events) =>
        MonitorController(
          api,
          events,
          pollSchedule: const [Duration(hours: 1)],
          consistencyAttempts: 3,
          consistencyRetryDelay: const Duration(milliseconds: 150),
          reconcileDelay: const Duration(seconds: 5),
        );

    test('a server whose revision changes on every read ends with a marked best-effort snapshot and a reconciliation', () {
      fakeAsync((async) {
        final api = fixture.FakeApi(), events = fixture.FakeEvents();
        final c = make(api, events);
        unawaited(c.start());
        async.flushMicrotasks();
        var n = 0, groups = 0;
        api.handlers['approvals'] = () async {
          groups++;
          return fixture.owner();
        };
        api.stampFor = (_) => Stamp(_t, 'boot-a', n++);
        c.automation.value = null;
        unawaited(c.refresh());
        async.flushMicrotasks();
        expect(groups, 1);
        async.elapse(const Duration(milliseconds: 150));
        async.elapse(const Duration(milliseconds: 150));
        expect(groups, 3, reason: 'the attempt budget is finite');
        expect(
          c.bestEffortRead.peek(),
          true,
          reason: 'mixed revisions are flagged, not presented as consistent',
        );
        expect(c.automation.peek(), isNotNull, reason: 'current data is shown');
        async.elapse(const Duration(seconds: 1));
        expect(groups, 3, reason: 'no retry loop after the budget');
        async.elapse(
          const Duration(seconds: 4),
        ); // the reconciliation read runs
        expect(groups, greaterThan(3));
        unawaited(c.dispose());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('a server that stabilizes within the budget is applied as consistent with no reconciliation', () {
      fakeAsync((async) {
        final api = fixture.FakeApi(), events = fixture.FakeEvents();
        final c = make(api, events);
        unawaited(c.start());
        async.flushMicrotasks();
        var automationReads = 0;
        api.handlers['projects/demo/automation'] = () async {
          automationReads++;
          return fixture.automation('demo');
        };
        api.stampFor = (path) {
          if (path == 'approvals') return Stamp(_t, 'boot-a', 5);
          if (path.endsWith('/automation')) {
            return Stamp(_t, 'boot-a', automationReads < 2 ? 4 : 5);
          }
          return null;
        };
        unawaited(c.refresh());
        async.flushMicrotasks();
        async.elapse(const Duration(milliseconds: 150));
        expect(automationReads, 2);
        expect(c.bestEffortRead.peek(), false);
        expect(c.automation.peek(), isNotNull);
        expect(
          async.pendingTimers,
          isEmpty,
          reason: 'no reconciliation is needed',
        );
        unawaited(c.dispose());
      });
    });

    test(
      'disposal during the retry wait stops the loop and leaves no timer',
      () {
        fakeAsync((async) {
          final api = fixture.FakeApi(), events = fixture.FakeEvents();
          final c = make(api, events);
          unawaited(c.start());
          async.flushMicrotasks();
          var groups = 0, n = 0;
          api.handlers['approvals'] = () async {
            groups++;
            return fixture.owner();
          };
          api.stampFor = (_) => Stamp(_t, 'boot-a', n++);
          unawaited(c.refresh());
          async.flushMicrotasks();
          expect(groups, 1);
          unawaited(c.dispose());
          async.flushMicrotasks();
          expect(async.pendingTimers, isEmpty);
          async.elapse(const Duration(seconds: 30));
          expect(groups, 1, reason: 'nothing read after disposal');
        });
      },
    );
  });

  group('foreground transitions', () {
    test('networkBack, resumed and showing the Overview together cause one reopen and one state read', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var reads = 0;
      api.handlers['overview'] = () async {
        reads++;
        return api.current;
      };
      final c = MonitorController(
        api,
        events,
        pollSchedule: const [Duration(hours: 1)],
      );
      await c.start();
      await fixture.flush();
      final base = reads, opened = events.connections['bridge-events']!.length;
      events.networkBackController.add(null);
      final resumed = c.returnedToForeground(),
          shown = c.returnedToForeground();
      await Future.wait([resumed, shown]);
      await fixture.flush();
      expect(identical(resumed, shown), true);
      expect(reads, base + 1);
      expect(events.connections['bridge-events']!.length, opened + 1);
      await c.dispose();
    });

    test('one transition signalled in separate event-loop turns with an instant refresh reads and reopens once', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var reads = 0;
      api.handlers['overview'] = () async {
        reads++;
        return api.current;
      };
      final c = MonitorController(
        api,
        events,
        pollSchedule: const [Duration(hours: 1)],
      );
      await c.start();
      await fixture.flush();
      final base = reads, opened = events.connections['bridge-events']!.length;
      events.networkBackController.add(null); // browser visibility/online event
      await Future<void>.delayed(Duration.zero);
      await c.returnedToForeground(); // Flutter `resumed`
      await Future<void>.delayed(Duration.zero);
      await c.returnedToForeground(); // Overview shown
      await fixture.flush();
      expect(reads, base + 1);
      expect(events.connections['bridge-events']!.length, opened + 1);
      await c.dispose();
    });

    test('leaving and returning again is a genuine later transition and reads and reopens again', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var reads = 0;
      api.handlers['overview'] = () async {
        reads++;
        return api.current;
      };
      final c = MonitorController(
        api,
        events,
        pollSchedule: const [Duration(hours: 1)],
      );
      await c.start();
      await fixture.flush();
      final base = reads, opened = events.connections['bridge-events']!.length;
      await c.returnedToForeground();
      await c.returnedToForeground();
      expect(reads, base + 1);
      c.leftForeground(); // the tab was hidden
      events.networkBackController.add(null);
      await fixture.flush();
      await fixture.flush();
      await c.returnedToForeground();
      expect(reads, base + 2);
      expect(events.connections['bridge-events']!.length, opened + 2);
      await c.dispose();
    });

    test('a stream error after a settled transition makes the next return run again', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var reads = 0;
      api.handlers['overview'] = () async {
        reads++;
        return api.current;
      };
      final c = MonitorController(
        api,
        events,
        pollSchedule: const [Duration(hours: 1)],
      );
      await c.start();
      await fixture.flush();
      await c.returnedToForeground();
      final base = reads;
      events.send('bridge-events', 'error', {});
      await c.returnedToForeground();
      expect(
        reads,
        base + 1,
        reason: 'the connection failed since the last settled return',
      );
      await c.dispose();
    });
  });

  group('return to the project screen after an owner decision', () {
    Json ov(int rev) => {...fixture.overview(), 'boot_id': 'b', 'revision': rev, 'generated_at': '2026-11-10T00:0$rev:00Z'};
    Json decisionRow() => {'id': 'd1', 'project': 'demo', 'kind': 'judgment', 'operation': 'x', 'options': <Object>[]};

    test('a revision advance with unchanged overview content still re-reads the continuation and decisions', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var blocked = 'owner_judgment', open = true;
      api.current = ov(1);
      api.handlers['projects/demo/automation'] = () async => {
        ...fixture.automation('demo'),
        'continuation': {'predecessor': 'e1', 'blocked_by': blocked},
      };
      api.handlers['approvals'] = () async => {
        ...fixture.owner(),
        'needs_decision': open ? [decisionRow()] : <Object>[],
      };
      final c = MonitorController(api, events, pollSchedule: const [Duration(hours: 1)]);
      await c.start();
      await fixture.flush();
      await fixture.flush();
      expect(c.decisions.peek(), hasLength(1));
      open = false; // decided elsewhere (the remote Monitor); the overview itself looks identical
      blocked = '';
      events.send('bridge-events', 'overview', ov(2));
      await fixture.flush();
      await fixture.flush();
      expect(c.decisions.peek(), isEmpty);
      expect(c.automation.peek()?.continuation['blocked_by'], '');
      await c.dispose();
    });

    test('a genuine return during an earlier in-flight foreground run is not folded into its stale read', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var open = true, slow = false;
      final hold = Completer<void>();
      api.current = ov(1);
      api.handlers['approvals'] = () async {
        final seen = open;
        if (slow) await hold.future;
        return {...fixture.owner(), 'needs_decision': seen ? [decisionRow()] : <Object>[]};
      };
      final c = MonitorController(api, events, pollSchedule: const [Duration(hours: 1)]);
      await c.start();
      await fixture.flush();
      await fixture.flush();
      slow = true;
      final first = c.returnedToForeground(); // its approvals read is slow and sees the old state
      await fixture.flush();
      open = false; // the owner decides in the Approval Center
      c.leftForeground();
      final second = c.returnedToForeground(); // and returns to the project screen
      slow = false;
      hold.complete();
      await Future.wait([first, second]);
      await fixture.flush();
      expect(c.decisions.peek(), isEmpty);
      await c.dispose();
    });

    test('two returns with no leave in between still share one run', () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var reads = 0;
      api.handlers['overview'] = () async {
        reads++;
        return api.current;
      };
      final c = MonitorController(api, events, pollSchedule: const [Duration(hours: 1)]);
      await c.start();
      await fixture.flush();
      final base = reads;
      final a = c.returnedToForeground(), b = c.returnedToForeground();
      await Future.wait([a, b]);
      expect(reads, base + 1);
      await c.dispose();
    });
  });

  group('stamp bookkeeping', () {
    test(
      'an unstamped-boot answer cannot move the newest-time mark backwards',
      () async {
        final api = fixture.FakeApi();
        final c = MonitorController(
          api,
          fixture.FakeEvents(),
          pollSchedule: const [Duration(hours: 1)],
        );
        await c.start();
        await fixture.flush();
        c.acceptOverview(
          stamped(fixture.overview(active: true), '2026-11-04T12:00:10Z'),
        );
        c.acceptOverview({
          ...fixture.overview(latest: 'e2'),
          'generated_at': '2026-11-04T12:00:05Z',
        });
        expect(
          c.project?.active,
          isNull,
          reason: 'the unstamped answer was accepted',
        );
        c.acceptOverview(
          stamped(fixture.overview(active: true), '2026-11-04T12:00:07Z'),
        );
        expect(
          c.project?.active,
          isNull,
          reason:
              ':07 is older than the :10 already seen, so it is not accepted',
        );
        await c.dispose();
      },
    );

    test(
      'a changed boot id resets the revision; an unchanged one keeps it',
      () async {
        final api = fixture.FakeApi();
        final c = MonitorController(
          api,
          fixture.FakeEvents(),
          pollSchedule: const [Duration(hours: 1)],
        );
        await c.start();
        await fixture.flush();
        c.acceptOverview(
          stamped(
            fixture.overview(active: true),
            '2026-11-04T12:00:10Z',
            'boot-a',
            9,
          ),
        );
        c.acceptOverview(
          stamped(
            fixture.overview(latest: 'e2'),
            '2026-11-04T12:00:11Z',
            'boot-a',
            3,
          ),
        );
        expect(
          c.project?.active?.state,
          'running',
          reason: 'same boot, lower revision is older',
        );
        c.acceptOverview(
          stamped(
            fixture.overview(latest: 'e2'),
            '2026-11-04T12:00:30Z',
            'boot-b',
            1,
          ),
        );
        expect(
          c.project?.active,
          isNull,
          reason: 'a restarted server restarts its revision counter',
        );
        c.acceptOverview(
          stamped(
            fixture.overview(active: true),
            '2026-11-04T12:00:31Z',
            'boot-b',
            0,
          ),
        );
        expect(
          c.project?.active,
          isNull,
          reason: 'within boot-b, revision 0 is older than 1',
        );
        c.acceptOverview(
          stamped(
            fixture.overview(active: true),
            '2026-11-04T12:00:32Z',
            'boot-b',
            2,
          ),
        );
        expect(c.project?.active?.state, 'running');
        await c.dispose();
      },
    );
  });
}
