import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/live_log.dart';

import 'support.dart' as fixture;

Json row(int n, {String title = ''}) => {
  'seq': n,
  'kind': 'message',
  'title': title.isEmpty ? 'event-$n' : title,
  'ts': '2026-11-02T00:00:00Z',
};
Future<(fixture.FakeApi, fixture.FakeEvents, MonitorController)> host(
  WidgetTester t, {
  required Widget Function(MonitorController) log,
}) async {
  t.view.physicalSize = const Size(1000, 1600);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final api = fixture.FakeApi(),
      events = fixture.FakeEvents(),
      c = MonitorController(api, events);
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: log(c))),
    ),
  );
  return (api, events, c);
}

void main() {
  testWidgets(
    'log rows are not JSON-encoded when search is empty and are cached once per row afterwards',
    (t) async {
      liveLogEncodeCount = 0;
      final snapshot = {
        'events': [for (var n = 1; n <= 40; n++) row(n)],
        'complete': true,
      };
      Widget log(MonitorController c, String q) => LiveLog(
        c: c,
        executionId: 'e1',
        snapshot: snapshot,
        query: q,
        onOutput: (_) {},
      );
      final (_, events, c) = await host(t, log: (c) => log(c, ''));
      expect(liveLogEncodeCount, 0, reason: 'empty search never encodes');
      events.send('executions/e1/stream', 'log', row(41));
      await t.pump();
      await t.pump();
      expect(
        liveLogEncodeCount,
        0,
        reason: 'new rows rebuild without encoding while search is empty',
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: log(c, 'event-7'))),
        ),
      );
      await t.pump();
      final afterFirstSearch = liveLogEncodeCount;
      expect(
        afterFirstSearch,
        41,
        reason: 'each row is encoded once when searching begins',
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(body: SingleChildScrollView(child: log(c, 'event-9'))),
        ),
      );
      await t.pump();
      expect(
        liveLogEncodeCount,
        afterFirstSearch,
        reason: 'a different query reuses the cached text',
      );
      events.send(
        'executions/e1/stream',
        'log',
        row(5, title: 'event-5 revised'),
      );
      await t.pump();
      await t.pump();
      expect(
        liveLogEncodeCount,
        afterFirstSearch + 1,
        reason: 'only the updated row is re-encoded',
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'a gap is surfaced, filled from the stored events and then closed',
    (t) async {
      final snapshot = {
        'events': [row(8), row(9)],
        'complete': false,
      };
      final (api, events, _) = await host(
        t,
        log: (c) => LiveLog(
          c: c,
          executionId: 'e1',
          snapshot: snapshot,
          query: '',
          onOutput: (_) {},
        ),
      );
      expect(find.text('Load earlier events'), findsOneWidget);
      api.handlers['executions/e1/events?before=8'] = () async => {
        'events': [row(6), row(7)],
        'complete': true,
      };
      events.send('executions/e1/stream', 'gap', {'before': 8, 'after': 10});
      await t.pump();
      await t.tap(find.text('Load earlier events'));
      await t.pumpAndSettle();
      expect(find.textContaining('#6 event-6'), findsOneWidget);
      expect(find.textContaining('#7 event-7'), findsOneWidget);
      expect(
        find.text('Load earlier events'),
        findsNothing,
        reason: 'the page reported complete',
      );
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'a reset clears rows, reconnects once and reloads the latest stored events',
    (t) async {
      var resets = 0;
      final snapshot = {
        'events': [row(1), row(2)],
        'complete': true,
      };
      final (api, events, _) = await host(
        t,
        log: (c) => LiveLog(
          c: c,
          executionId: 'e1',
          snapshot: snapshot,
          query: '',
          onOutput: (_) {},
          onReset: () => resets++,
        ),
      );
      api.handlers['executions/e1/events'] = () async => {
        'events': [row(100), row(101)],
        'complete': true,
      };
      expect(events.connections['executions/e1/stream'], hasLength(1));
      events.send('executions/e1/stream', 'reset', {});
      await t.pumpAndSettle();
      expect(resets, 1);
      expect(
        events.connections['executions/e1/stream'],
        hasLength(2),
        reason: 'exactly one new connection; the old one is closed',
      );
      expect(events.connections['executions/e1/stream']!.first.closed, true);
      expect(find.textContaining('#100 event-100'), findsOneWidget);
      expect(find.textContaining('#1 event-1'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );
}
