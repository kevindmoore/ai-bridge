import 'package:flutter/material.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/owner_actions.dart'
    show ProposalDecisionPage, awaitingApprovalText;
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// The AI Bridge Monitor's name, New Task, and the owner's approval of a proposed next assignment,
/// at phone, tablet and desktop widths.
void main() {
  const widths = {'phone': Size(390, 844), 'tablet': Size(800, 1100), 'desktop': Size(1400, 1000)};

  Json pending() => {
    ...fixture.automation('demo'),
    'planned_assignment': {
      'proposal_id': 'prop-1',
      'status': 'planned',
      'approval': {'state': 'pending'},
      'objective': 'Next focused milestone',
      'acceptance_criteria': 'The focused checks pass.',
      'follows_execution_id': 'e1',
      'assignment': 'The complete proposed assignment.',
    },
  };

  Json scope() => {
    ...fixture.owner(),
    'owner_controls': [
      for (final c in fixture.owner()['owner_controls'] as List)
        {
          ...(c as Map).cast<String, dynamic>(),
          if (c['project'] == 'demo')
            'proposal_approval': {'proposal_id': 'prop-1', 'version': 'v1', 'scope_covered': false, 'next': {}},
        },
    ],
  };

  Future<(MonitorController, fixture.FakeApi)> setup(
    WidgetTester t,
    Size size, {
    bool waiting = true,
    bool remoteViewer = false,
  }) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = fixture.FakeApi();
    if (remoteViewer) api.current = fixture.overview(remote: true);
    if (waiting) {
      api.handlers['projects/demo/automation'] = () async => pending();
      api.handlers['approvals'] = () async => scope();
    }
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    await t.pumpWidget(BridgeApp(controller: c, start: false));
    await t.pumpAndSettle();
    return (c, api);
  }

  Color fill(WidgetTester t, Key key) => t
      .widget<Material>(find.descendant(of: find.byKey(key), matching: find.byType(Material)).first)
      .color!;

  Future<void> tapKey(WidgetTester t, Key key) async {
    await t.ensureVisible(find.byKey(key));
    await t.pumpAndSettle();
    await t.tap(find.byKey(key));
    await t.pumpAndSettle();
  }

  for (final MapEntry(key: name, value: size) in widths.entries) {
    group(name, () {
      testWidgets('nothing waiting: New Task… is the primary action, with its tooltip and the product name', (
        t,
      ) async {
        await setup(t, size, waiting: false);
        expect(find.byKey(const Key('review-approve-next')), findsNothing);
        expect(find.text('New Task…'), findsOneWidget);
        expect(find.text('Start Task'), findsNothing);
        final primary = Theme.of(t.element(find.byKey(const Key('new-task')))).colorScheme.primary;
        expect(fill(t, const Key('new-task')), primary);
        expect(find.byTooltip('Start a new task that you write yourself'), findsOneWidget);
        expect(find.text(size.width >= 600 ? 'AI Bridge Monitor' : 'AI Bridge'), findsOneWidget);
        expect(find.textContaining('Claude Code Monitor'), findsNothing);
        expect(find.text(awaitingApprovalText), findsNothing);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('a proposal waiting for approval: Review & approve next task is primary, New Task… secondary', (
        t,
      ) async {
        await setup(t, size);
        expect(find.byKey(const Key('review-approve-next')), findsOneWidget);
        final scheme = Theme.of(t.element(find.byKey(const Key('new-task')))).colorScheme;
        expect(fill(t, const Key('review-approve-next')), scheme.primary);
        expect(fill(t, const Key('new-task')), isNot(scheme.primary));
        // The Next Assignment panel offers the decision inline, Approve first and primary.
        expect(find.text(awaitingApprovalText), findsOneWidget);
        expect(fill(t, const Key('next-approve')), scheme.primary);
        expect(find.byKey(const Key('next-reject')), findsOneWidget);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('Approve asks first; going back sends nothing, confirming sends the exact versioned approval', (
        t,
      ) async {
        final (_, api) = await setup(t, size);
        await tapKey(t, const Key('next-approve'));
        expect(find.byKey(const ValueKey('proposal-decision-confirmation')), findsOneWidget);
        expect(find.textContaining('Approve assignment for Demo project?'), findsOneWidget);
        // Technical identifiers stay hidden under Technical details by default.
        expect(find.textContaining('Follows: e1'), findsNothing);
        await t.tap(find.descendant(
          of: find.byKey(const ValueKey('proposal-decision-confirmation')),
          matching: find.text('Technical details'),
        ));
        await t.pumpAndSettle();
        expect(find.textContaining('Follows: e1'), findsOneWidget);
        await t.tap(find.text('Go back'));
        await t.pumpAndSettle();
        expect(api.posted, isEmpty);
        await tapKey(t, const Key('next-approve'));
        await t.tap(find.descendant(
          of: find.byKey(const ValueKey('proposal-decision-confirmation')),
          matching: find.widgetWithText(FilledButton, 'Approve assignment'),
        ));
        await t.pumpAndSettle();
        expect(api.posted, hasLength(1));
        expect(api.posted.single.path, 'approvals/demo/controls');
        expect(api.posted.single.action, 'decision');
        expect(api.posted.single.body, {
          'action': 'approve_proposal',
          'proposal_id': 'prop-1',
          'proposal_version': 'v1',
          'confirmation': 'approve_proposal demo prop-1',
        });
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('Reject asks first and starts nothing', (t) async {
        final (_, api) = await setup(t, size);
        await tapKey(t, const Key('next-reject'));
        expect(find.textContaining('Rejecting starts nothing.'), findsOneWidget);
        await t.tap(find.descendant(
          of: find.byKey(const ValueKey('proposal-decision-confirmation')),
          matching: find.widgetWithText(FilledButton, 'Reject assignment'),
        ));
        await t.pumpAndSettle();
        expect(api.posted.single.body['action'], 'reject_proposal');
        expect(api.posted.single.body['confirmation'], 'reject_proposal demo prop-1');
        expect(find.text('Assignment rejected. Nothing was started.'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
      });

      testWidgets('Review & approve next task opens the proposal, which confirms before approving', (t) async {
        final (_, api) = await setup(t, size);
        await tapKey(t, const Key('review-approve-next'));
        expect(find.text('Review proposed assignment'), findsWidgets);
        expect(find.text(awaitingApprovalText), findsOneWidget);
        await tapKey(t, const Key('approve-proposal'));
        expect(find.byKey(const ValueKey('proposal-decision-confirmation')), findsOneWidget);
        await t.tap(find.text('Go back'));
        await t.pumpAndSettle();
        expect(api.posted, isEmpty);
        await tapKey(t, const Key('reject-proposal'));
        await t.tap(find.descendant(
          of: find.byKey(const ValueKey('proposal-decision-confirmation')),
          matching: find.widgetWithText(FilledButton, 'Reject assignment'),
        ));
        await t.pumpAndSettle();
        expect(api.posted.single.body['action'], 'reject_proposal');
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      });
    });
  }

  testWidgets('a read-only viewer without approval capability gets no approval actions', (t) async {
    await setup(t, const Size(1400, 1000), remoteViewer: true);
    expect(find.byKey(const Key('review-approve-next')), findsNothing);
    expect(find.byKey(const Key('next-approve')), findsNothing);
    expect(find.text(awaitingApprovalText), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the New task page is titled "New task"', (t) async {
    await setup(t, const Size(1400, 1000), waiting: false);
    await tapKey(t, const Key('new-task'));
    expect(find.text('New task'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('inline approval buttons stay disabled until the exact proposal version is verified', (t) async {
    t.view.physicalSize = const Size(1400, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = fixture.FakeApi();
    api.handlers['projects/demo/automation'] = () async => pending();
    // Default owner() has no proposal_approval version for prop-1.
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    await t.pumpWidget(BridgeApp(controller: c, start: false));
    await t.pumpAndSettle();
    expect(t.widget<FilledButton>(find.byKey(const Key('next-approve'))).onPressed, isNull);
    expect(t.widget<OutlinedButton>(find.byKey(const Key('next-reject'))).onPressed, isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('rejection result does not leak to another project or a subsequent proposal', (t) async {
    final (c, api) = await setup(t, const Size(1400, 1000));
    await tapKey(t, const Key('next-reject'));
    await t.tap(find.descendant(
      of: find.byKey(const ValueKey('proposal-decision-confirmation')),
      matching: find.widgetWithText(FilledButton, 'Reject assignment'),
    ));
    await t.pumpAndSettle();
    expect(find.text('Assignment rejected. Nothing was started.'), findsOneWidget);
    // Switch to another project: the previous project's result must not appear.
    c.selectProject('other');
    await t.pumpAndSettle();
    expect(find.text('Assignment rejected. Nothing was started.'), findsNothing);
    // Switch back with a new proposal: the old proposal's result must not appear.
    api.handlers['projects/demo/automation'] = () async => {
      ...pending(),
      'planned_assignment': {
        ...(pending()['planned_assignment'] as Map).cast<String, dynamic>(),
        'proposal_id': 'prop-2',
      },
    };
    c.selectProject('demo');
    await c.refresh();
    await t.pumpAndSettle();
    expect(find.text('Assignment rejected. Nothing was started.'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('Check approved launch does not re-ask Approve assignment confirmation', (t) async {
    t.view.physicalSize = const Size(1400, 1000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = fixture.FakeApi();
    api.handlers['projects/demo/automation'] = () async => {
      ...pending(),
      'planned_assignment': {
        ...(pending()['planned_assignment'] as Map).cast<String, dynamic>(),
        'approval': {'state': 'approved'},
      },
    };
    api.handlers['approvals'] = () async => scope();
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    await t.pumpWidget(
      MaterialApp(
        home: ProposalDecisionPage(
          c: c,
          assignment: c.automation.value!.assignment!,
          project: 'demo',
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('Check approved launch'), findsOneWidget);
    await tapKey(t, const Key('approve-proposal'));
    expect(find.byKey(const ValueKey('proposal-decision-confirmation')), findsNothing);
    expect(api.posted, hasLength(1));
    expect(api.posted.single.body['action'], 'approve_proposal');
    await t.pumpWidget(const SizedBox());
  });
}
