import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/ui/dashboard.dart' show workEvidence;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// The Details screen's test-evidence block: current failures, verified baseline failures, corrected failures and unknown
/// checks shown separately beside the independent review, with any disagreement and its next action in plain words.
Json reconciliation({bool disagree = true}) => {
  'headline': '1 current failure(s) · 2 verified baseline failure(s) · 3 corrected · 1 unknown · independent review: accepted',
  'counts': {
    'current_failures': 1,
    'baseline_failures': 2,
    'corrected_failures': 3,
    'unknown_checks': 1,
    'passed_checks': 20,
  },
  'review': {
    'state': 'accepted',
    'label': 'accepted',
    'at': '2026-11-14T23:01:01Z',
  },
  'current_failures': [
    {
      'event_id': 'ev_58400',
      'kind': 'test',
      'command': 'dart test test/a_test.dart',
      'basis': 'The validator exited 1.',
      'next_action': 'Re-run it or record baseline evidence.',
    },
  ],
  'baseline_failures': [
    {
      'event_id': 'ev_100',
      'explanation_id': 'x1',
      'basis': 'Retained report equal.',
    },
    {
      'event_id': 'ev_101',
      'explanation_id': 'x2',
      'basis': 'Retained report equal.',
    },
  ],
  'corrected_failures': [
    {
      'event_id': 'ev_51100',
      'resolved_by': 'ev_55300',
      'basis': 'Later pass covers it.',
    },
  ],
  'unknown_checks': [
    {'event_id': 'ev_56800', 'basis': 'Compound command, no summary.'},
  ],
  'agreement': disagree ? 'disagrees' : 'consistent',
  if (disagree)
    'disagreement': {
      'summary': 'The independent review accepted this work, but the Bridge evidence still shows 1 failed check(s).',
      'next_action':
          'Re-run the failed check or explain it with baseline evidence.',
    },
  'how_to_read': 'Raw events are never rewritten.',
};

void main() {
  Future<void> show(WidgetTester t, double width, Json summary) async {
    t.view.physicalSize = Size(width, 2400);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(children: workEvidence(summary)),
          ),
        ),
      ),
    );
    await t.pump();
  }

  for (final width in [390.0, 1400.0]) {
    testWidgets(
      '${width.toInt()}px: four classes and the review shown separately; the disagreement explained',
      (t) async {
        await show(t, width, {
          'progress': {
            'tests': {'reconciliation': reconciliation()},
          },
        });
        expect(
          find.textContaining('independent review: accepted'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('evidence-title-current_failures')),
          findsOneWidget,
        );
        expect(find.text('Current failures (1)'), findsOneWidget);
        expect(find.text('Verified baseline failures (2)'), findsOneWidget);
        expect(find.text('Corrected failures (3)'), findsOneWidget);
        expect(find.text('Unknown checks (1)'), findsOneWidget);
        expect(find.textContaining('Independent review'), findsOneWidget);
        expect(find.byKey(const Key('evidence-disagreement')), findsOneWidget);
        expect(
          find.textContaining('accepted this work, but the Bridge evidence'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Next action: Re-run the failed check'),
          findsOneWidget,
        );
        // The open failure is expanded; nothing is collapsed into a single "tests failed".
        expect(find.textContaining('ev_58400'), findsOneWidget);
        expect(find.textContaining('tests failed'), findsNothing);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets('agreement is stated, and no disagreement block appears', (
    t,
  ) async {
    await show(t, 390, {
      'progress': {
        'tests': {'reconciliation': reconciliation(disagree: false)},
      },
    });
    expect(find.byKey(const Key('evidence-disagreement')), findsNothing);
    expect(find.text('The review and the evidence agree.'), findsOneWidget);
  });

  testWidgets(
    'a configured name list is shown as an unverified claim inside a CURRENT failure, never as a baseline failure',
    (t) async {
      final r = reconciliation(disagree: false);
      r['counts'] = {
        'current_failures': 1,
        'baseline_failures': 0,
        'corrected_failures': 0,
        'unknown_checks': 0,
        'passed_checks': 0,
      };
      r['baseline_failures'] = <Json>[];
      r['corrected_failures'] = <Json>[];
      r['unknown_checks'] = <Json>[];
      r['current_failures'] = [
        {
          'event_id': 'ev_7',
          'unverified_baseline_claim': 'Every failing test is listed in baseline.txt; names alone do not verify a baseline.',
        },
      ];
      await show(t, 390, {
        'progress': {
          'tests': {'reconciliation': r},
        },
      });
      expect(find.text('Current failures (1)'), findsOneWidget);
      expect(find.text('Verified baseline failures (0)'), findsOneWidget);
      expect(
        find.byKey(const Key('evidence-unverified-claim')),
        findsOneWidget,
      );
      expect(find.textContaining('names alone do not verify'), findsOneWidget);
    },
  );

  testWidgets(
    'an unresolved non-check error is shown as its own group beside clean checks',
    (t) async {
      final r = reconciliation(disagree: false);
      r['counts'] = {
        'current_failures': 0,
        'baseline_failures': 0,
        'corrected_failures': 0,
        'unknown_checks': 0,
        'other_errors': 1,
        'passed_checks': 3,
      };
      r['current_failures'] = <Json>[];
      r['baseline_failures'] = <Json>[];
      r['corrected_failures'] = <Json>[];
      r['unknown_checks'] = <Json>[];
      r['other_errors'] = [
        {
          'event_id': 'ev_9',
          'category': 'shell_command_failure',
          'title': 'grep failed',
        },
      ];
      await show(t, 390, {
        'progress': {
          'tests': {'reconciliation': r},
        },
      });
      expect(find.text('Current failures (0)'), findsOneWidget);
      expect(
        find.text('Other unresolved errors (not checks) (1)'),
        findsOneWidget,
      );
    },
  );

  testWidgets('a failure with unproven identity says so in plain words', (
    t,
  ) async {
    final r = reconciliation(disagree: false);
    r['current_failures'] = [
      {
        'event_id': 'ev_3',
        'missing_identity': 'Its package and file identity is not proven, so no later pass can clear it.',
      },
    ];
    await show(t, 390, {
      'progress': {
        'tests': {'reconciliation': r},
      },
    });
    expect(find.byKey(const Key('evidence-missing-identity')), findsOneWidget);
    expect(find.textContaining('Identity not proven'), findsOneWidget);
  });

  testWidgets('without a reconciliation nothing is added', (t) async {
    await show(t, 390, {
      'activity': {},
      'progress': {'tests': {}},
    });
    expect(
      find.textContaining('Test evidence and independent review'),
      findsNothing,
    );
  });
}
