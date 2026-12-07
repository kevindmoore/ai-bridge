import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// The Monitor's update lifecycle: ordering of stamped state, half-open streams, suspend/resume, network return,
/// restart detection, and a progress stream that ends. Each case drives the real controller with a fake transport.
({MonitorController c, fixture.FakeApi api, fixture.FakeEvents events}) harness({int grace = 3}) {
  final api = fixture.FakeApi(), events = fixture.FakeEvents();
  final c = MonitorController(api, events, heartbeatGrace: grace, pollSchedule: const [Duration(hours: 1)]);
  return (c: c, api: api, events: events);
}

Map<String, dynamic> stamped(Map<String, dynamic> body, String at, [String boot = 'boot-a']) => {...body, 'generated_at': at, 'boot_id': boot};

void main() {
  test('an older overview arriving after a newer one never replaces it', () async {
    final h = harness();
    await h.c.start();
    await fixture.flush();
    h.c.acceptOverview(stamped(fixture.overview(active: true), '2026-11-04T12:00:10Z'));
    expect(h.c.project?.active?.state, 'running');
    h.c.acceptOverview(stamped(fixture.overview(latest: 'e2'), '2026-11-04T12:00:05Z'));
    expect(h.c.project?.active?.state, 'running', reason: 'the response built at :05 is older than the one built at :10');
    h.c.acceptOverview(stamped(fixture.overview(latest: 'e2'), '2026-11-04T12:00:20Z'));
    expect(h.c.project?.active, isNull);
    await h.c.dispose();
  });

  test('a restarted server (new boot id, later clock) is accepted; a late answer from the previous boot is not', () async {
    final h = harness();
    await h.c.start();
    await fixture.flush();
    h.c.acceptOverview(stamped(fixture.overview(active: true), '2026-11-04T12:00:10Z'));
    h.c.acceptOverview(stamped(fixture.overview(latest: 'e2'), '2026-11-04T12:00:30Z', 'boot-b'));
    expect(h.c.project?.active, isNull, reason: 'the new process answered');
    h.c.acceptOverview(stamped(fixture.overview(active: true), '2026-11-04T12:00:20Z', 'boot-a'));
    expect(h.c.project?.active, isNull, reason: 'a late response from the previous process never replaces newer state');
    await h.c.dispose();
  });

  test('revisions order overviews of one process even when clocks tie', () async {
    final h = harness();
    await h.c.start();
    await fixture.flush();
    h.c.acceptOverview({...stamped(fixture.overview(active: true), '2026-11-04T12:00:10Z'), 'revision': 7});
    h.c.acceptOverview({...stamped(fixture.overview(latest: 'e2'), '2026-11-04T12:00:10Z'), 'revision': 6});
    expect(h.c.project?.active?.state, 'running');
    h.c.acceptOverview({...stamped(fixture.overview(latest: 'e2'), '2026-11-04T12:00:10Z'), 'revision': 8});
    expect(h.c.project?.active, isNull);
    await h.c.dispose();
  });

  test('reads that straddle a state change are not applied together; they are read again until coherent', () async {
    final h = harness();
    var automationReads = 0;
    h.api.handlers['projects/demo/automation'] = () async {
      automationReads++;
      return fixture.automation('demo');
    };
    h.api.stampFor = (path) {
      // First pass: automation was built at revision 4, approvals at 5 (a change happened between them).
      if (path == 'approvals') return Stamp(DateTime.utc(2026, 11, 4, 12), 'boot-a', 5);
      if (path.endsWith('/automation')) return Stamp(DateTime.utc(2026, 11, 4, 12), 'boot-a', automationReads < 2 ? 4 : 5);
      return null;
    };
    await h.c.start();
    await fixture.flush();
    h.events.send('bridge-events', 'overview', stamped(fixture.overview(), '2026-11-04T12:00:00Z'));
    await h.c.refresh();
    expect(automationReads, greaterThanOrEqualTo(2), reason: 'the first, incoherent group was discarded and re-read');
    expect(h.c.incoherentReads, greaterThanOrEqualTo(1));
    expect(h.c.automation.peek(), isNotNull);
    await h.c.dispose();
  });

  test('a group of reads from the previous server process is discarded after a restart was seen', () async {
    final h = harness();
    var reads = 0;
    h.api.handlers['approvals'] = () async {
      reads++;
      return fixture.owner();
    };
    h.api.stampFor = (path) => reads < 2 ? Stamp(DateTime.utc(2026, 11, 4, 11, 59), 'boot-a', 3) : Stamp(DateTime.utc(2026, 11, 4, 12, 1), 'boot-b', 1);
    await h.c.start();
    await fixture.flush();
    h.c.acceptOverview(stamped(fixture.overview(), '2026-11-04T12:00:00Z', 'boot-b'));
    await h.c.refresh();
    expect(reads, greaterThanOrEqualTo(2));
    await h.c.dispose();
  });

  test('a heartbeat from a new boot id re-reads state; a quiet healthy stream stays live and confirmed', () async {
    final h = harness();
    var reads = 0;
    h.api.handlers['overview'] = () async {
      reads++;
      return stamped(h.api.current, '2026-11-04T12:00:00Z');
    };
    await h.c.start();
    await fixture.flush();
    h.events.send('bridge-events', 'heartbeat', {'boot_id': 'boot-a', 'interval_seconds': 3600});
    expect(h.c.live.peek(), true);
    expect(h.c.lastConfirmed.peek(), isNotNull);
    final before = reads;
    h.events.send('bridge-events', 'heartbeat', {'boot_id': 'boot-a', 'interval_seconds': 3600});
    await fixture.flush();
    expect(reads, before, reason: 'same boot: nothing to re-read');
    h.c.acceptOverview(stamped(fixture.overview(), '2026-11-04T12:00:01Z', 'boot-a'));
    h.events.send('bridge-events', 'heartbeat', {'boot_id': 'boot-b', 'interval_seconds': 3600});
    await fixture.flush();
    expect(reads, greaterThan(before), reason: 'the Bridge restarted: durable state is re-read');
    await h.c.dispose();
  });

  test('a stream that goes silent after heartbeats is declared half-open and re-established', () async {
    final h = harness(grace: 1);
    await h.c.start();
    await fixture.flush();
    final first = h.events.connections['bridge-events']!.length;
    h.events.send('bridge-events', 'heartbeat', {'boot_id': 'a', 'interval_seconds': 0});
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(h.c.live.peek(), false);
    expect(h.c.connected.peek(), false, reason: 'stale state is shown as such, not as live');
    expect(h.events.connections['bridge-events']!.length, greaterThan(first));
    expect(h.events.connections['bridge-events']![first - 1].closed, true, reason: 'the old connection is closed, not duplicated');
    await h.c.dispose();
  });

  test('returning from suspend re-establishes the stream even though no error was raised', () async {
    final h = harness();
    await h.c.start();
    await fixture.flush();
    h.events.send('bridge-events', 'overview', fixture.overview());
    expect(h.c.live.peek(), true);
    final first = h.events.connections['bridge-events']!.length;
    await h.c.returnedToForeground();
    expect(h.events.connections['bridge-events']!.length, first + 1);
    expect(h.events.connections['bridge-events']!.where((x) => !x.closed).length, 1, reason: 'exactly one open stream');
    await h.c.dispose();
  });

  test('the network coming back re-reads state and reopens the stream; disposal stops listening', () async {
    final h = harness();
    var reads = 0;
    h.api.handlers['overview'] = () async {
      reads++;
      return h.api.current;
    };
    await h.c.start();
    await fixture.flush();
    final base = reads, first = h.events.connections['bridge-events']!.length;
    h.events.networkBackController.add(null);
    await fixture.flush();
    await fixture.flush();
    expect(reads, greaterThan(base));
    expect(h.events.connections['bridge-events']!.length, first + 1);
    await h.c.dispose();
    expect(h.events.networkBackController.hasListener, false);
  });

  test('an ended progress stream is forgotten and reopened by the next overview', () async {
    final h = harness();
    h.api.current = fixture.overview(active: true);
    await h.c.start();
    await fixture.flush();
    final path = h.events.connections.keys.firstWhere((k) => k.startsWith('executions/'));
    final first = h.events.connections[path]!.length;
    h.events.send(path, 'error', {});
    await fixture.flush();
    expect(h.events.connections[path]!.last.closed, true);
    h.c.acceptOverview(stamped(fixture.overview(active: true), '2026-11-04T12:05:00Z'));
    expect(h.events.connections[path]!.length, first + 1);
    await h.c.dispose();
  });

  test('a duplicate approval click sends exactly one request', () async {
    final h = harness();
    await h.c.start();
    await fixture.flush();
    h.events.send('bridge-events', 'overview', fixture.overview());
    final a = h.c.mutate('approvals/demo/dec-1/decision', {'x': 1}, 'decision', localOnly: false);
    Object? second;
    try {
      await h.c.mutate('approvals/demo/dec-1/decision', {'x': 1}, 'decision', localOnly: false);
    } catch (e) {
      second = e;
    }
    await a;
    expect(second, isNotNull, reason: 'the second click is refused while the first awaits its durable result');
    expect(h.api.posted.length, 1);
    await h.c.dispose();
  });
}
