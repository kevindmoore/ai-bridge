import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/state/overview_model.dart';
import 'package:bridge_monitor/ui/dashboard.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

const combinedReason =
    "Owner must choose whether the new search index should ship behind a feature flag. Additionally propose_next_assignment with exact corrected plan failed: 'This build target is not supported by the existing deploy adapter.' No proposal registered and no successor launched. Do not bypass the adapter or approve on owner behalf.";

Json execution(
  String id, {
  String lifecycle = 'completed',
  String title = 'Fix pagination on the search results page.',
  DateTime? started,
  DateTime? finished,
  String review = '',
  bool? accepted,
}) => {
  'id': id,
  'objective': title,
  'lifecycle': lifecycle,
  'created_at': (started ?? DateTime.utc(2026, 11, 2, 10)).toIso8601String(),
  'started_at': ?started?.toIso8601String(),
  'finished_at': ?finished?.toIso8601String(),
  if (review.isNotEmpty) 'review_status': review,
  'acceptance_met': ?accepted,
};

Future<MonitorController> boot(
  WidgetTester t,
  List<Json> executions, {
  Size size = const Size(1400, 1800),
  Json? automation,
  Review? review,
  Json progress = const {},
  List<OwnerDecision> decisions = const [],
  Json summary = const {},
}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final c = MonitorController(fixture.FakeApi(), fixture.FakeEvents());
  c.overview.value = Overview({
    'projects': [
      {
        'id': 'demo',
        'name': 'Demo project',
        'automation': {'state': 'enabled'},
        'autonomy': {'enabled': false},
        'executions': executions,
      },
    ],
  });
  c.selected.value = 'demo';
  c.connected.value = true;
  c.automation.value = Automation(automation ?? fixture.automation('demo'));
  c.review.value = review;
  c.progress.value = progress;
  c.decisions.value = decisions;
  c.resultSummary.value = summary;
  await t.pumpWidget(
    MaterialApp(
      home: Scaffold(body: Dashboard(c: c)),
    ),
  );
  await t.pump();
  return c;
}

Review reviewed(
  String id, {
  bool accepted = true,
  String status = 'reviewed',
}) => Review({
  'project': 'demo',
  'execution_id': id,
  'status': status,
  'decision': {
    'acceptance_met': accepted,
    'note': '## Verdict\nChecks **passed**.\n- one\n- two',
  },
});

String elapsed(WidgetTester t) => t
    .widget<Text>(
      find
          .descendant(
            of: find.byKey(const Key('metric-elapsed')),
            matching: find.byType(Text),
          )
          .last,
    )
    .data!;

void main() {
  testWidgets('running task shows live timing, recorded activity and step', (
    t,
  ) async {
    final started = DateTime.now().toUtc().subtract(const Duration(minutes: 3));
    await boot(
      t,
      [execution('run', lifecycle: 'running', started: started)],
      progress: {
        'execution': {'id': 'run'},
        'progress': {
          'last_progress': 'Running the focused regression tests',
          'last_progress_at': DateTime.now()
              .toUtc()
              .subtract(const Duration(seconds: 40))
              .toIso8601String(),
          'current_milestone': 'Tests',
        },
      },
    );
    expect(find.text('Current task'), findsNothing);
    expect(find.textContaining('Current task'), findsOneWidget);
    expect(find.text('Running'), findsWidgets);
    expect(find.textContaining(formatLocal(started)), findsOneWidget);
    expect(find.text('Running the focused regression tests'), findsOneWidget);
    expect(find.textContaining('Current step: Tests'), findsOneWidget);
    // A run's review is not shown while it runs: there is none yet.
    expect(find.byKey(const Key('metric-review')), findsNothing);
    expect(find.text('Pending'), findsNothing);
    final before = elapsed(t);
    // The clock reads real time; wait for it, then let the one-second tick rebuild.
    await t.runAsync(() => Future<void>.delayed(const Duration(seconds: 2)));
    await t.pump(const Duration(seconds: 1));
    expect(elapsed(t), isNot(before));
    expect(find.text('Stop Execution'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'running task without recorded activity says so and invents nothing',
    (t) async {
      await boot(t, [
        execution('run', lifecycle: 'running', started: DateTime.now().toUtc()),
      ]);
      expect(find.text('No activity recorded yet'), findsOneWidget);
      expect(find.textContaining('%'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  for (final (label, accepted, status) in [
    ('Accepted', true, 'reviewed'),
    ('Not accepted', false, 'reviewed'),
    ('Awaiting independent review', null, ''),
  ]) {
    testWidgets('completed task freezes duration; review $label', (t) async {
      final started = DateTime.utc(2026, 11, 2, 10),
          finished = DateTime.utc(2026, 11, 2, 10, 24, 23);
      await boot(t, [
        execution(
          'e1',
          started: started,
          finished: finished,
          review: status,
          accepted: accepted,
        ),
      ], review: status.isEmpty ? null : reviewed('e1', accepted: accepted!));
      expect(find.textContaining('Last run: '), findsOneWidget);
      expect(find.text('Duration'), findsOneWidget);
      expect(find.text('24m 23s'), findsOneWidget);
      await t.pump(const Duration(seconds: 30));
      expect(find.text('24m 23s'), findsOneWidget);
      expect(find.text(label), findsWidgets);
      expect(find.text('Stop Execution'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('after the owner decides, a step only ChatGPT can take says it waits for ChatGPT, for how long, and what to send it', (t) async {
    final c = await boot(
      t,
      [execution('e1', review: 'reviewed', accepted: true, finished: DateTime.utc(2026, 11, 2, 11))],
      review: reviewed('e1'),
      automation: {
        ...fixture.automation('demo'),
        'post_review': {
          'state': 'awaiting_next_action',
          'execution_id': 'e1',
          'next_actor': 'reviewer',
          'review_at': DateTime.now().toUtc().subtract(const Duration(minutes: 7)).toIso8601String(),
        },
      },
    );
    c.closedDecisions.value = [
      OwnerDecision({
        'id': 'dec-1',
        'project': 'demo',
        'execution_id': 'e1',
        'selection': {'option_id': 'A'},
        'resolution': {'at': DateTime.now().toUtc().subtract(const Duration(minutes: 5)).toIso8601String()},
      }),
    ];
    await t.pump();
    expect(find.text('Waiting for ChatGPT'), findsWidgets);
    expect(find.text('Not proposed'), findsNothing);
    expect(find.textContaining('Waiting for ChatGPT for 5 minutes'), findsOneWidget);
    expect(
      find.text('Continue demo. I chose option A on decision dec-1. Call get_pending_handoff for demo, then propose the next assignment with propose_next_assignment (follows e1).'),
      findsOneWidget,
    );
    expect(find.byKey(const Key('copy-chatgpt-prompt')), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('no task at all is plain and calm', (t) async {
    await boot(t, []);
    expect(find.text('No task has run yet'), findsOneWidget);
    expect(find.text('No completed work is recorded yet.'), findsOneWidget);
    expect(find.text('Not proposed'), findsOneWidget);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a closed rejected experiment says so, asks nothing of the owner and does not claim the objective', (t) async {
    await boot(
      t,
      [execution('e1', review: 'reviewed', accepted: false, finished: DateTime.utc(2026, 11, 2, 11))],
      review: reviewed('e1'),
      automation: {
        ...fixture.automation('demo'),
        'post_review': {'state': 'experiment_closed', 'candidate_closed': true, 'objective_resolved': false},
      },
    );
    expect(find.text('Experiment closed'), findsWidgets);
    expect(find.textContaining('Experiment completed; candidate rejected and closed. Broader objective unresolved. Nothing running. No owner action required.'), findsOneWidget);
    expect(find.textContaining('acceptance stays false'), findsOneWidget);
    expect(find.text('Decision needed'), findsNothing);
    expect(find.text('Waiting for approval'), findsNothing);
    expect(find.textContaining('waiting for the independent review'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('an experiment whose evidence verification runs finished shows its recorded outcome and the exact closeout, not a generic wait', (t) async {
    await boot(
      t,
      [execution('v3', review: 'reviewed', accepted: true, finished: DateTime.utc(2026, 11, 16, 20, 44))],
      review: reviewed('v3'),
      automation: {
        ...fixture.automation('demo'),
        'post_review': {
          'state': 'awaiting_next_action',
          'execution_id': 'v3',
          'next_actor': 'reviewer',
          'review_at': '2026-11-16T20:45:32Z',
          'closeout_ready': {
            'execution_id': 'e1',
            'expected_review_at': '2026-11-16T04:02:10Z',
            'outcome': 'valid_rejected_experiment',
            'candidate_disposition': 'isolated',
            'verification_runs': ['v1', 'v2', 'v3'],
            'next_action': 'experiment_closed',
          },
        },
      },
    );
    expect(find.text('Experiment rejected; closeout ready'), findsWidgets);
    expect(find.textContaining('Recorded outcome of e1: valid rejected experiment, candidate isolated'), findsOneWidget);
    expect(find.textContaining('verified by 3 reviewed verification run(s)'), findsOneWidget);
    expect(find.textContaining('record the closeout of e1'), findsOneWidget);
    expect(find.textContaining('expected_review_at 2026-11-16T04:02:10Z'), findsOneWidget);
    expect(find.textContaining('must propose the next step'), findsNothing);
    expect(find.textContaining('Waiting for ChatGPT for'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a finished experiment whose closure is technically blocked names the exact repair and no owner action', (t) async {
    await boot(
      t,
      [execution('e1', review: 'reviewed', accepted: false, finished: DateTime.utc(2026, 11, 2, 11))],
      review: reviewed('e1'),
      automation: {
        ...fixture.automation('demo'),
        'post_review': {
          'state': 'awaiting_review_disposition',
          'reason': 'The review did not record acceptance.',
          'diagnostic': {
            'missing': ['No passing run integrity was recognized: the Bridge found no standalone invocation whose complete output it could read.'],
            'resolve_with': ['Run each validator in the supported standalone form, then call reconcile_execution_evidence.'],
          },
        },
      },
    );
    expect(find.text('Closure blocked'), findsWidgets);
    expect(find.textContaining('No passing run integrity was recognized'), findsOneWidget);
    expect(find.textContaining('reconcile_execution_evidence'), findsOneWidget);
    expect(find.textContaining('no owner action is required'), findsOneWidget);
    expect(find.text('Decision needed'), findsNothing);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('owner decision and technical blocker stay separate', (t) async {
    await boot(
      t,
      [
        execution(
          'e1',
          review: 'reviewed',
          accepted: true,
          finished: DateTime.utc(2026, 11, 2, 11),
        ),
      ],
      review: reviewed('e1'),
      automation: {
        ...fixture.automation('demo'),
        'post_review': {'state': 'waiting_for_owner', 'reason': combinedReason},
      },
    );
    expect(find.text('Decision needed'), findsOneWidget);
    expect(find.text('Technical blocker'), findsOneWidget);
    // Shown in the headline and in the Decision needed card.
    expect(find.textContaining('behind a feature flag'), findsNWidgets(2));
    expect(
      find.textContaining('This build target is not supported'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Your decision does not clear this blocker'),
      findsOneWidget,
    );
    expect(find.textContaining('propose_next_assignment'), findsNothing);
    expect(find.text('Waiting for approval'), findsNothing);
    expect(
      find.text('Decision needed; separate technical blocker'),
      findsOneWidget,
    );
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
    'an owner-judgment hold with zero open decisions is shown as a blocker, never as a decision needed',
    (t) async {
      await boot(
        t,
        [execution('e1', review: 'needs_correction', accepted: false)],
        review: reviewed('e1'),
        decisions: const [],
        automation: {
          ...fixture.automation('demo'),
          'continuation': {
            'predecessor': 'e1',
            'blocked_by': 'owner_judgment',
            'blocked_because': 'the review of e1 recorded architecture concerns, which need the user',
          },
          'post_review': {'state': 'waiting_for_owner', 'reason': 'the review of e1 recorded architecture concerns, which need the user'},
        },
      );
      expect(find.text('Decision needed'), findsNothing);
      expect(find.text('Awaiting decision'), findsNothing);
      expect(find.textContaining('No owner decision is open'), findsOneWidget);
      expect(find.textContaining('recorded architecture concerns'), findsWidgets);
      await t.pumpWidget(const SizedBox());
    },
  );

  for (final (code, shown, meaning) in const [
    ('approval_check', 'Checking existing approval', 'Your existing approval covers this work'),
    ('internal_error', 'Blocked by an internal error', 'This is not a decision for you'),
  ]) {
    testWidgets('a saved correction under an existing approval ($code) never reads as waiting for the owner', (t) async {
      await boot(
        t,
        [execution('e1', review: 'needs_correction', accepted: false)],
        review: reviewed('e1'),
        decisions: const [],
        automation: {
          ...fixture.automation('demo'),
          'planned_assignment': {
            'status': 'planned',
            'proposal_id': 'p',
            'objective': 'Finish validating the approved path.',
            'follows_execution_id': 'e1',
            'continuation_kind': 'correction',
            'approval': {'state': 'pending'},
          },
          'continuation': {
            'predecessor': 'e1',
            'blocked_by': code,
            'blocked_actor': 'the Bridge',
            'blocked_because': 'checking the existing owner approval',
          },
        },
      );
      expect(find.text(shown), findsWidgets);
      expect(find.textContaining(meaning), findsOneWidget);
      expect(find.text('Decision needed'), findsNothing);
      expect(find.text('Awaiting decision'), findsNothing);
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
    'a registered assignment held by an owner decision is a decision, not a technical blocker',
    (t) async {
      final decision = OwnerDecision({
        'id': 'd1',
        'project': 'demo',
        'title': 'Run the smaller exploratory diagnostic?',
        'summary': {'title': 'Run the smaller exploratory diagnostic?'},
        'open': true,
        'actions': [],
      });
      await boot(
        t,
        [execution('e1', review: 'reviewed', accepted: true)],
        review: reviewed('e1'),
        decisions: [decision],
        automation: {
          ...fixture.automation('demo'),
          'planned_assignment': {
            'status': 'planned',
            'proposal_id': 'p',
            'objective': 'Run the diagnostic.',
            'follows_execution_id': 'e1',
            'approval': {'state': 'pending'},
          },
          'continuation': {
            'predecessor': 'e1',
            'blocked_by': 'owner_judgment',
            'blocked_because': 'user decision d1 is pending (judgment); this assignment depends on it',
          },
          // The earlier registration failure is history once an assignment is registered.
          'post_review': {'state': 'waiting_for_owner', 'reason': combinedReason},
        },
      );
      expect(find.text('Decision needed'), findsOneWidget);
      expect(
        find.text('Run the smaller exploratory diagnostic?'),
        findsOneWidget,
      );
      expect(find.text('Technical blocker'), findsNothing);
      expect(
        find.textContaining('not supported by the existing deploy adapter'),
        findsNothing,
      );
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'queued successor is queued; running successor is not repeated as next',
    (t) async {
      final launched = {
        ...fixture.automation('demo'),
        'planned_assignment': {
          'status': 'launched',
          'proposal_id': 'p',
          'objective': 'Successor objective text',
          'execution_id': 'next',
        },
      };
      final c = await boot(
        t,
        [
          execution(
            'next',
            lifecycle: 'queued',
            title: 'Successor objective text',
          ),
          execution('e1', review: 'reviewed', accepted: true),
        ],
        automation: launched,
        review: reviewed('e1'),
      );
      expect(find.text('Queued'), findsWidgets);
      expect(
        find.textContaining('No process start is recorded'),
        findsOneWidget,
      );
      c.overview.value = Overview({
        'projects': [
          {
            'id': 'demo',
            'name': 'Demo project',
            'automation': {'state': 'enabled'},
            'executions': [
              execution(
                'next',
                lifecycle: 'running',
                title: 'Successor objective text',
                started: DateTime.now().toUtc(),
              ),
              execution('e1', review: 'reviewed', accepted: true),
            ],
          },
        ],
      });
      await t.pump();
      expect(find.textContaining('Successor objective text'), findsOneWidget);
      // The running successor is the summary's current task; no second card repeats it as next.
      expect(find.byKey(const Key('next-step')), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('missing structured summaries get a truthful fallback', (
    t,
  ) async {
    await boot(t, [execution('e1', review: 'reviewed', accepted: true)]);
    expect(
      find.textContaining('No structured verification summary was recorded'),
      findsOneWidget,
    );
    expect(find.text('Read result and evidence'), findsOneWidget);
    expect(
      find.textContaining('Reading the independent review'),
      findsOneWidget,
    );
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('delivery is compact on Overview and explained in Details', (
    t,
  ) async {
    final c = await boot(
      t,
      [execution('e1', review: 'reviewed', accepted: true)],
      review: reviewed('e1'),
      summary: {
        'execution': {'id': 'e1'},
        'delivery': {
          'stages': [
            {
              'id': 'completed',
              'label': 'Execution completed',
              'state': 'done',
            },
            {'id': 'review', 'label': 'ChatGPT review', 'state': 'accepted'},
          ],
        },
      },
    );
    expect(
      find.text('Completion recorded and independently reviewed.'),
      findsOneWidget,
    );
    expect(find.text('Execution completed'), findsNothing);
    await t.tap(find.text('View delivery details'));
    await t.pumpAndSettle();
    expect(
      find.textContaining('Four things are recorded separately'),
      findsOneWidget,
    );
    expect(find.textContaining('Execution completed'), findsOneWidget);
    expect(c.busy.value, false);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('phone layout stacks metrics and survives an enormous title', (
    t,
  ) async {
    final title =
        '${'Fix pagination and result ordering on the search results page ' * 6}${'x' * 120}';
    await boot(t, [
      execution(
        'run',
        lifecycle: 'running',
        title: title,
        started: DateTime.now().toUtc(),
      ),
    ], size: const Size(360, 800));
    final started = t.getTopLeft(find.byKey(const Key('metric-started'))),
        elapsedAt = t.getTopLeft(find.byKey(const Key('metric-elapsed')));
    expect(started.dx, elapsedAt.dx);
    expect(elapsedAt.dy, greaterThan(started.dy));
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('desktop shows four metrics in one row across the full window width', (
    t,
  ) async {
    await boot(t, [
      execution('run', lifecycle: 'running', started: DateTime.now().toUtc()),
    ], size: const Size(2400, 1200));
    final tops = [
      for (final k in ['started', 'elapsed', 'activity'])
        t.getTopLeft(find.byKey(Key('metric-$k'))).dy,
    ];
    expect(tops.toSet(), hasLength(1));
    // Full width: the page alone, less 24 of padding each side.
    expect(
      t.getSize(find.byKey(const Key('task-summary'))).width,
      moreOrLessEquals(2400 - 48, epsilon: 1),
    );
    await t.pumpWidget(const SizedBox());
  });

  test(
    'shortTitle keeps one readable line and splitBlocker separates concerns',
    () {
      expect(shortTitle('## Objective\nDo the thing.\nMore'), 'Objective');
      expect(
        shortTitle('Do the thing. ' * 30, max: 60).length,
        lessThanOrEqualTo(61),
      );
      final s = splitBlocker(combinedReason);
      expect(s.owner, startsWith('Owner must choose'));
      expect(
        s.technical,
        contains('not supported by the existing deploy adapter'),
      );
      expect(splitBlocker('Only an owner question.').technical, isEmpty);
    },
  );
}
