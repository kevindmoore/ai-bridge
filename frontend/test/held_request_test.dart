import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/state/overview_model.dart';
import 'package:bridge_monitor/ui/overview.dart';
import 'package:bridge_monitor/ui/requests.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'overview_test.dart' as overview_fixture;
import 'support.dart' as fixture;

/// "A held request is never silent" (2026-11-25): the request held for a fix is told in the main card, "What happens next",
/// in one plain sentence, with the failing check, the later check that passed, and one large "Clear this: the later check
/// passed" button that records the owner's judgment and lets the request start.
const ownerLine =
    'Your request "Belt records as ONE record" is waiting because one check of the accepted run exec_1 failed (ev_18600) and no later passing check of that run on the same files covers it.';

Json fix({bool markable = true, String sameFiles = 'not_confirmed'}) => {
  'cause': 'unresolved_failed_check',
  'execution_id': 'exec_1',
  'reason': 'Waiting for a fix: the review accepted exec_1, but the Bridge still sees 1 failed check (ev_18600) that no later passing check of that run covers.',
  'owner_line': ownerLine,
  'title': 'Belt records as ONE record',
  'checks': [
    {
      'event_id': 'ev_18600',
      'what': 'analyzer_error failed: analyzer: 0 errors, 1 warnings, 0 infos',
      'command': 'dart analyze lib/a.dart | tail -3',
      if (markable) ...{
        'later_passing_check': 'ev_29200/analyze',
        'later_passing_command': 'dart analyze lib/a.dart lib/b.dart',
        'same_files': sameFiles,
      },
    },
  ],
  'action': 'If the later check named below ran on the same files, press "Clear this: the later check passed".',
  'button': markable ? 'Clear this: the later check passed' : null,
  'who': markable ? 'owner' : 'reviewer',
};

Json heldRow({bool markable = true, String sameFiles = 'not_confirmed'}) => {
  'queue_id': 'req_a005457f24d86b39',
  'request_id': 'op-req_a',
  'history': <Json>[],
  'title': 'Belt records as ONE record',
  'text': 'The full text of the queued request.',
  'status': 'waiting_for_fix',
  'position': 1,
  'version': 'v-req_a-1',
  'proposal_sha256': 'hash-req_a',
  'added_at': '2026-11-25T01:30:00Z',
  'fix': fix(markable: markable, sameFiles: sameFiles),
};

void main() {
  Future<(MonitorController, List<Json>)> mount(WidgetTester t, {bool markable = true, Size size = const Size(1400, 1800), String sameFiles = 'not_confirmed'}) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final api = fixture.FakeApi();
    final posted = <Json>[];
    api.handlers['projects/demo/automation'] = () async => {
      ...fixture.automation('demo'),
      'request_queue': {
        'running': null,
        'waiting': [heldRow(markable: markable, sameFiles: sameFiles)],
        'undoable': <Json>[],
        'planned': <Json>[],
        'fulfilled': <Json>[],
      },
    };
    api.onPost = (path, body, a) async {
      posted.add(Map<String, dynamic>.from(body as Map));
      return {'marked': true, 'covered_by': {'event_id': 'ev_29200', 'step': 'analyze'}};
    };
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refreshAll();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: NextCard(c: c)))));
    await t.pump();
    return (c, posted);
  }

  testWidgets('What happens next leads with "Your request … is waiting because …", the checks, and the large clear button', (t) async {
    final (_, posted) = await mount(t);
    final card = find.byKey(const Key('next-step'));
    expect(find.descendant(of: card, matching: find.byKey(const Key('held-request'))), findsOneWidget);
    expect(find.text(ownerLine), findsOneWidget);
    expect(find.textContaining('Failed: ev_18600'), findsOneWidget);
    expect(find.textContaining('Passed later in the same run: ev_29200/analyze (dart analyze lib/a.dart lib/b.dart)'), findsOneWidget);
    final button = find.byKey(const Key('clear-held-ev_18600'));
    expect(find.descendant(of: button, matching: find.text('Clear this: the later check passed')), findsOneWidget);
    final label = t.widget<Text>(find.descendant(of: button, matching: find.text('Clear this: the later check passed')));
    expect(label.data, 'Clear this: the later check passed');
    expect(t.getSize(button).height, greaterThanOrEqualTo(56), reason: 'large and easy to hit');
    expect(
      find.text('ev_18600 failed; ev_29200/analyze passed later in the same run. The Bridge could not confirm that both ran on the same files; compare the two commands above. Nothing in the evidence is changed.'),
      findsOneWidget,
    );

    await t.tap(button);
    await t.pumpAndSettle();
    expect(find.text('Clear this: the later check passed?'), findsOneWidget);
    expect(posted, isEmpty, reason: 'nothing is sent before confirming');
    await t.tap(find.byKey(const Key('confirm-button')));
    await t.pumpAndSettle();
    final mark = posted.where((p) => p['action'] == 'mark_check_covered').single;
    expect(mark['execution_id'], 'exec_1');
    expect(mark['event_id'], 'ev_18600');
    expect(mark['proposal_version'], 'v-req_a-1');
    expect(mark['confirmation'], 'mark_check_covered demo ev_18600');
    expect(t.takeException(), isNull);
  });

  testWidgets('when the Bridge confirmed the files, the line under the button says both ran on the same files', (t) async {
    await mount(t, sameFiles: 'confirmed');
    expect(find.textContaining('Both ran on the same files. Nothing in the evidence is changed.'), findsOneWidget);
  });

  testWidgets('on a small window the clear button spans the full width', (t) async {
    await mount(t, size: const Size(420, 1600));
    final button = find.byKey(const Key('clear-held-ev_18600'));
    final panel = find.byKey(const Key('held-request'));
    // The panel's inner width: its own width minus 2 x 16 padding and 2 x 2 border.
    expect(t.getSize(button).width, closeTo(t.getSize(panel).width - 36, 1));
  });

  testWidgets('with nothing to offer there is no button; the sentence and the reviewer\'s action still show', (t) async {
    await mount(t, markable: false);
    expect(find.text(ownerLine), findsOneWidget);
    expect(find.byKey(const Key('clear-held-ev_18600')), findsNothing);
    // Only the reviewer can clear it: named, and the owner is told nothing is needed from them (2026-11-25).
    expect(
      t.widget<Text>(find.byKey(const Key('held-request-who'))).data,
      allOf(contains('ChatGPT, the independent reviewer'), contains('nothing is needed from you'), contains('work.blocked')),
    );
  });

  testWidgets('History: a request the Bridge cleared automatically shows what was cleared and when', (t) async {
    t.view.physicalSize = const Size(1400, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final api = fixture.FakeApi();
    api.handlers['projects/demo/automation'] = () async => {
      ...fixture.automation('demo'),
      'request_queue': {
        'running': null,
        'waiting': <Json>[],
        'undoable': <Json>[],
        'planned': <Json>[],
        'fulfilled': [
          {
            'queue_id': 'req_71fab64c4c777e61',
            'title': 'The queued request of 2026-11-25',
            'status': 'fulfilled',
            'fulfilled_by': {'execution_id': 'exec_2'},
            'history': [
              {'at': '2026-11-25T04:39:10Z', 'state': 'added'},
              {
                'at': '2026-11-25T04:39:12Z',
                'state': 'cleared_automatically',
                'note': 'Cleared automatically: ev_28200/qarch (unchanged baseline from exec_20261125_034026_b7f3e0). Nothing in the evidence was changed.',
              },
              {'at': '2026-11-25T04:39:12Z', 'state': 'promoted'},
            ],
          },
        ],
      },
    };
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refreshAll();
    await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: RequestsCard(c: c)))));
    await t.pump();
    await t.tap(find.textContaining('Carried out (1)'));
    await t.pumpAndSettle();
    expect(
      t.widget<Text>(find.byKey(const Key('request-cleared-req_71fab64c4c777e61'))).data,
      '2026-11-25 04:39 UTC · Cleared automatically: ev_28200/qarch (unchanged baseline from exec_20261125_034026_b7f3e0). Nothing in the evidence was changed.',
    );
  });

  test('the top of the Monitor reads "Waiting for a fix" from the request queue even before the stopping point exists', () {
    final p = Project({
      'id': 'demo',
      'automation': {'stopping_points': <Json>[]},
      'executions': [overview_fixture.execution('exec_1', review: 'reviewed', accepted: true, finished: DateTime.utc(2026, 11, 25, 1, 27))],
    });
    final a = Automation({
      ...fixture.automation('demo'),
      'request_queue': {
        'running': null,
        'waiting': [heldRow()],
        'planned': <Json>[],
      },
    });
    final now = currentState(p, a, null, const [], nextStep(p, a, null, const []));
    expect(now.headline, 'Waiting for a fix');
    expect(now.headline, isNot(anyOf('Nothing running', 'Nothing is waiting for you')));
    expect(now.ownerMustAct, isTrue);
    expect(now.ownerLine, contains('Clear this: the later check passed'));
    expect(now.detail, startsWith(ownerLine));
  });
}
