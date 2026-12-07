import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// "The Monitor page stops updating" (2026-11-26): one execution's review read failed on the server, the live stream
/// stayed open with nothing new to send, and the page went silently stale until a manual reload. A failed re-read now
/// says the Monitor is retrying, retries on its own while the stream is open, and the next successful read brings in a
/// new execution and clears the notice. Synthetic data.
void main() {
  Future<void> waitFor(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('a failed re-read is retried while the stream is open; the new execution appears without a reload', () async {
    final api = fixture.FakeApi(), events = fixture.FakeEvents();
    final c = MonitorController(api, events, pollSchedule: const [Duration(milliseconds: 20)]);
    await c.start();
    await fixture.flush();
    events.send('bridge-events', 'open', {});
    await fixture.flush();
    expect(c.live.peek(), true);

    // The server fails the latest execution's review read (the PathDeniedException of 2026-11-26).
    var failing = true;
    api.handlers['executions/e2/review'] = () async =>
        failing ? throw BridgeFailure('Internal failure (err-test)') : fixture.review('e2');
    api.current = fixture.overview(latest: 'e2', review: 'not_reviewed');
    c.acceptOverview(api.current);
    await waitFor(() => c.notice.peek().isNotEmpty);
    expect(c.notice.peek(), contains('could not refresh and is retrying'));
    expect(c.notice.peek(), contains('err-test'));
    final readsWhileFailing = api.gets.where((g) => g == 'executions/e2/review').length;

    // Still failing: it keeps retrying on its own (no stream event, no reload).
    await waitFor(() => api.gets.where((g) => g == 'executions/e2/review').length > readsWhileFailing + 1);
    expect(api.gets.where((g) => g == 'executions/e2/review').length, greaterThan(readsWhileFailing + 1));
    expect(c.live.peek(), true, reason: 'the stream stayed open throughout');

    // The server recovers and a new execution was started meanwhile; the next retry brings it in.
    failing = false;
    api.current = fixture.overview(latest: 'e3', review: 'not_reviewed');
    api.handlers['executions/e3/review'] = () async => fixture.review('e3');
    await waitFor(() => c.project?.latestResult?.id == 'e3' && c.notice.peek().isEmpty);
    expect(c.project?.latestResult?.id, 'e3');
    expect(c.notice.peek(), isEmpty);
    expect(c.readFailure.peek(), isEmpty);

    // Recovered: no further retries are scheduled.
    final settled = api.gets.length;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(api.gets.length, settled);
    expect(api.posted, isEmpty);
    await c.dispose();
  });

  test('disposing the page cancels a pending retry', () async {
    final api = fixture.FakeApi(), events = fixture.FakeEvents();
    api.handlers['projects/demo/automation'] = () async => throw BridgeFailure('Offline');
    final c = MonitorController(api, events, pollSchedule: const [Duration(milliseconds: 20)]);
    await c.start();
    await waitFor(() => c.notice.peek().isNotEmpty);
    expect(c.notice.peek(), contains('retrying'));
    await c.dispose();
    final after = api.gets.length;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(api.gets.length, after);
  });
}
