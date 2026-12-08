import 'package:flutter/material.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/data/project_selection.dart' show clearDismissedNotices;
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// Header & overview extras: the project chips, the undelivered-completion warning, the Notifications and Approvals
/// lists at phone, tablet and desktop widths, and full-width layout beside the rail.
void main() {
  setUp(clearDismissedNotices);
  const widths = {'phone': Size(390, 844), 'tablet': Size(800, 1100), 'desktop': Size(1400, 1000)};

  Json withDemo(Json o, Json Function(Json p) change) => {
    ...o,
    'projects': [
      for (final p in o['projects'] as List)
        (p as Map)['id'] == 'demo' ? change(p.cast<String, dynamic>()) : p,
    ],
  };

  Json undelivered() => withDemo(
    fixture.overview(review: 'pending'),
    (p) => {
      ...p,
      'config': {'path': '/fixture/demo', 'branch': 'main', 'model': 'opus', 'effort': 'medium'},
      'integration': {
        'subscription': 'not_configured',
        'health': {
          'needs_owner_action': true,
          'recommended_action': 'Ask ChatGPT to call get_pending_handoff for project demo.',
        },
      },
    },
  );

  // Dismissals outlive a test (as they outlive a page load), so each width gets its own run id.
  Json notices(String run) => {
    ...withDemo(fixture.overview(), (p) => p),
    'awaiting_review': [
      {'project_id': 'other', 'execution_id': run, 'final_state': 'completed'},
    ],
  };

  Json decisions() => {
    ...fixture.owner(),
    'needs_decision': [
      {'id': 'd-other', 'project': 'other', 'project_name': 'Other project', 'title': 'Choose the release scope'},
    ],
  };

  Future<fixture.FakeApi> setup(WidgetTester t, Size size, {Json? overview, Json? owner}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = fixture.FakeApi();
    if (overview != null) api.current = overview;
    if (owner != null) api.handlers['approvals'] = () async => owner;
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    await t.pumpWidget(BridgeApp(controller: c, start: false));
    await t.pumpAndSettle();
    return api;
  }

  Future<void> tapKey(WidgetTester t, Key key) async {
    await t.ensureVisible(find.byKey(key));
    await t.pumpAndSettle();
    await t.tap(find.byKey(key));
    await t.pumpAndSettle();
  }

  for (final MapEntry(key: name, value: size) in widths.entries) {
    group(name, () {
      testWidgets('project chips show branch, automation, model and the event subscription', (t) async {
        await setup(t, size, overview: undelivered());
        expect(find.byKey(const Key('project-chips')), findsOneWidget);
        expect(find.text('Branch main'), findsOneWidget);
        expect(find.text('opus · medium'), findsOneWidget);
        expect(find.byKey(const Key('chip-automation')), findsOneWidget);
        expect(find.text('Events: not subscribed'), findsOneWidget);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('an undelivered completion is a warning, never "Nothing needed from you"', (t) async {
        await setup(t, size, overview: undelivered());
        expect(find.byKey(const Key('chip-undelivered')), findsOneWidget);
        expect(find.byKey(const Key('undelivered-warning')), findsOneWidget);
        expect(find.text('Ask ChatGPT to call get_pending_handoff for project demo.'), findsOneWidget);
        expect(find.text('Nothing needed from you'), findsNothing);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('without delivery trouble there is no warning and no events chip', (t) async {
        await setup(t, size);
        expect(find.byKey(const Key('chip-undelivered')), findsNothing);
        expect(find.byKey(const Key('undelivered-warning')), findsNothing);
        expect(find.byKey(const Key('chip-events')), findsNothing);
        expect(find.text('Any branch'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('Notifications lists another project\'s finished run; Dismiss clears the badge', (t) async {
        await setup(t, size, overview: notices('run-$name'));
        expect(find.bySemanticsLabel('Notifications, 1 new'), findsOneWidget);
        await tapKey(t, const Key('notifications-button'));
        expect(
          find.text('Other project finished (completed) and is ready for independent review', findRichText: true),
          findsOneWidget,
        );
        await t.tap(find.text('Dismiss'));
        await t.pumpAndSettle();
        expect(find.text('Dismiss'), findsNothing);
        await t.pageBack();
        await t.pumpAndSettle();
        expect(find.bySemanticsLabel('Notifications'), findsOneWidget);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('Approvals lists open decisions in every project, with a count', (t) async {
        await setup(t, size, owner: decisions());
        expect(find.bySemanticsLabel('Approvals, 1 new'), findsOneWidget);
        await tapKey(t, const Key('approvals-button'));
        expect(find.text('Owner approvals'), findsOneWidget);
        expect(find.text('Choose the release scope'), findsOneWidget);
        expect(find.text('Other project'), findsOneWidget);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });
    });
  }

  testWidgets('with nothing open, Approvals says so', (t) async {
    await setup(t, const Size(1400, 1000));
    expect(find.bySemanticsLabel('Approvals'), findsOneWidget);
    await tapKey(t, const Key('approvals-button'));
    expect(find.text('No owner decisions are waiting.'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('on a very wide window the page fills the space beside the navigation rail', (t) async {
    await setup(t, const Size(2400, 1200));
    final controls = t.getRect(find.byKey(const Key('new-task')));
    final card = t.getRect(find.byKey(const Key('task-summary')));
    // Rail 160, then 24 of page padding on each side; nothing is capped or centred.
    expect(card.left, moreOrLessEquals(160 + 24, epsilon: 1));
    expect(card.right, moreOrLessEquals(2400 - 24, epsilon: 1));
    expect(controls.left, moreOrLessEquals(160 + 24, epsilon: 1));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('resizing across 600px while Notifications is open updates the badge without crashing', (t) async {
    await setup(t, const Size(1000, 900), overview: notices('run-resize'));
    expect(find.bySemanticsLabel('Notifications, 1 new'), findsOneWidget);
    await tapKey(t, const Key('notifications-button'));
    // Cross the 600px responsive breakpoint so HeaderButtons moves from AppBar into _Controls.
    t.view.physicalSize = const Size(390, 844);
    await t.pumpAndSettle();
    await t.tap(find.text('Dismiss'));
    await t.pumpAndSettle();
    await t.pageBack();
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel('Notifications'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('overview updates that change only awaiting_review refresh the Notifications badge', (t) async {
    final api = await setup(t, const Size(1400, 1000), overview: notices('run-only-awaiting'));
    expect(find.bySemanticsLabel('Notifications, 1 new'), findsOneWidget);
    // Same projects and flags, only awaiting_review cleared.
    api.current = withDemo(fixture.overview(), (p) => p);
    await t.tap(find.byTooltip('Refresh current state'));
    await t.pumpAndSettle();
    expect(find.bySemanticsLabel('Notifications'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Approvals hides technical identifiers and paths in raw decision titles', (t) async {
    await setup(
      t,
      const Size(1400, 1000),
      owner: {
        ...fixture.owner(),
        'needs_decision': [
          {
            'id': 'd-tech',
            'project': 'other',
            'project_name': 'Other project',
            'title': 'Approve dec-exec_20261208_123456 at /Users/someone/repo',
          },
        ],
      },
    );
    await tapKey(t, const Key('approvals-button'));
    expect(find.text('Owner decision required'), findsOneWidget);
    expect(find.textContaining('dec-exec'), findsNothing);
    expect(find.textContaining('/Users/'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });
}
