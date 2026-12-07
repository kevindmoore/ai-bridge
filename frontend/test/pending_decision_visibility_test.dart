import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/owner_actions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// The Approval Center read (`approvals`) failing must read as a failure,
/// never as "nothing to decide"; once it succeeds the current pending
/// decision is offered and a cancelled one is not.
Json pending() => {
  'id': 'dec-current',
  'project': 'demo',
  'title': 'Finish the clearer approval screens?',
  'kind': 'judgment',
  'state': 'pending',
  'open': true,
  'needs_owner': true,
  'version': 'v-current',
  'history': [
    {'at': '2026-11-14T04:15:40Z', 'state': 'pending'},
  ],
  'actions': [
    {
      'outcome': 'decide',
      'label': 'Finish them',
      'confirmation': 'Exact confirmation for dec-current.',
    },
  ],
};

Json cancelled() => {
  'id': 'dec-cancelled',
  'project': 'demo',
  'title': 'Include this fix in your current Bridge repair?',
  'kind': 'judgment',
  'state': 'cancelled',
  'state_label': 'Cancelled',
  'open': false,
  'needs_owner': false,
  'version': 'v-old',
  'history': [
    {'at': '2026-11-14T03:43:26Z', 'state': 'pending'},
    {'at': '2026-11-14T04:12:14Z', 'state': 'cancelled'},
  ],
  'actions': <Json>[],
};

void main() {
  testWidgets(
    'a failed approvals read shows a retryable failure, not an empty list; '
    'after retry only the current pending decision is offered',
    (t) async {
      t.view.physicalSize = const Size(1440, 1400);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> elapse(int ms) async {
        for (var i = 0; i < ms ~/ 15; i++) {
          await t.pump(const Duration(milliseconds: 15));
        }
      }

      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      var failing = true;
      api.handlers['approvals'] = () async {
        if (failing) {
          throw BridgeFailure(
            'The Bridge refused this request (HTTP 500).',
            details: 'HTTP 500 internal_error err-fixture',
          );
        }
        return {
          ...fixture.owner(),
          'needs_decision': [pending()],
          'history': [cancelled()],
        };
      };
      final c = MonitorController(api, events);
      await t.pumpWidget(BridgeApp(controller: c));
      await elapse(600);
      expect(find.byKey(const Key('refresh-failure')), findsOneWidget);
      expect(
        find.textContaining('Current state could not be refreshed'),
        findsOneWidget,
      );
      expect(find.text('Not refreshed'), findsWidgets);
      expect(find.textContaining('Review decision'), findsNothing);
      expect(c.decisions.value, isEmpty);

      failing = false;
      await t.tap(find.widgetWithText(OutlinedButton, 'Retry'));
      await elapse(600);
      expect(find.byKey(const Key('refresh-failure')), findsNothing);
      expect(c.decisions.value.map((d) => d.id), ['dec-current']);
      expect(find.byKey(const ValueKey('decide-dec-current')), findsOneWidget);
      expect(find.byKey(const ValueKey('decide-dec-cancelled')), findsNothing);
      expect(c.closedDecisions.value.map((d) => d.id), ['dec-cancelled']);
      expect(api.posted, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('a cancelled decision opened directly offers no action', (
    t,
  ) async {
    final api = fixture.FakeApi(),
        c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await t.pump();
    addTearDown(c.dispose);
    api.handlers['approvals/demo/dec-cancelled'] = () async => cancelled();
    await t.pumpWidget(
      MaterialApp(
        home: DecisionPage(c: c, decision: OwnerDecision(cancelled())),
      ),
    );
    await t.pumpAndSettle();
    expect(find.byType(FilledButton), findsNothing);
    expect(find.textContaining('This decision is closed'), findsOneWidget);
    expect(api.posted, isEmpty);
    await t.pumpWidget(const SizedBox());
  });
}
