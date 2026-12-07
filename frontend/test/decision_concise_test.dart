import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/owner_actions.dart';

import 'support.dart' as fixture;

/// A long protected operation like a release activation: hashes, process
/// ids, paths and internal gate wording that belong only in Technical details.
const _scope =
    'Authorize one combined activation of independently reviewed m85: retain/use '
    'build/web_release_r12 (manifest c040570382524828a49b5919adfee12788d10b732880118e11ab226e9cc14ecf) '
    'and enable authenticated /monitor/preview/ in primary '
    '/home/user/projects/ai-bridge on main. Re-verify app PID80827/r9 and '
    'Bridge PID24796; idle-gated restart of bridge_server only. Canonically build Bridge only if its '
    'source tree remains a1a9b908f164e60918f008c600c979cf07bc44fd7f32371bf97058c8aa3f717a.';
const _confirmation =
    'Authorize exactly this operation, within its stated limits: $_scope';
const _id = 'dec-exec_20261114_011458_e8e5df-20261114014809835300';

Json activation() => {
  'id': _id,
  'project': 'example-project',
  'project_name': 'Example Project',
  'execution_id': 'exec_20261114_011458_e8e5df',
  'version': '781878094a5541c2',
  'kind': 'protected_operation',
  'operation': _scope,
  'why': 'Review note with exec_20261114_011458_e8e5df and PID24796.',
  'needs_owner': true,
  'history': [
    {'at': '2026-11-14T01:48:09Z', 'state': 'pending'},
  ],
  // As the Bridge presents it: the reviewer's structured summary with the
  // owner-requested plain headline.
  'summary': {
    'title': 'Activate the clearer review answers and phone access.',
    'explanation':
        'Briefly restart the two services and preserve your saved decisions.',
    'evidence': [
      'Retained r12manifest c040570382524828a49b5919adfee12788d10b732880118e11ab226e9cc14ecf',
    ],
    'recommendation': {
      'text': 'Activate both in one assignment.',
      'option_id': 'activate_review_and_phone',
    },
    'blocked': 'No live activation until the owner decides.',
    'separate_issues': [
      {'title': 'Source review', 'text': 'All seven remain proposed.'},
    ],
    'legacy_fallback': false,
    'source': 'reviewed_annotation',
    'limitations': [],
  },
  'actions': [
    {
      'outcome': 'choose',
      'option': 'activate_review_and_phone',
      'label': 'Activate both',
      'title': 'Activate both together',
      'description': 'One bounded activation and verification of the reviewed interface and phone route.',
      'consequence': 'Brief local Bridge/review downtime; phone access requires the Mac awake and online.',
      'authorizes': _scope,
      'confirmation': _confirmation,
    },
    {
      'outcome': 'defer',
      'label': 'Decide later',
      'title': 'Decide later',
      'description': 'Keep the current site and services unchanged.',
      'confirmation': 'Defer $_id.',
    },
  ],
};

/// An older protected-operation decision without any summary (older server).
Json older() => {
  'id': 'dec-older',
  'project': 'example-project',
  'version': 'v-older',
  'kind': 'protected_operation',
  'operation': _scope,
  'needs_owner': true,
  'history': [
    {'at': '2026-10-01T00:00:00Z', 'state': 'pending'},
  ],
  'actions': [
    for (final outcome in ['approve', 'reject', 'defer'])
      {
        'outcome': outcome,
        'label': switch (outcome) {
          'approve' => 'Authorize',
          'reject' => 'Decline',
          _ => 'Decide later',
        },
        'confirmation': 'Exact $outcome confirmation for dec-older.',
      },
  ],
};

Future<fixture.FakeApi> mount(WidgetTester tester, Json d) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final api = fixture.FakeApi(),
      c = MonitorController(api, fixture.FakeEvents());
  await c.start();
  await tester.pump();
  addTearDown(c.dispose);
  api.handlers['approvals/${d['project']}/${d['id']}'] = () async => d;
  await tester.pumpWidget(
    MaterialApp(
      home: DecisionPage(c: c, decision: OwnerDecision(d)),
    ),
  );
  await tester.pumpAndSettle();
  return api;
}

/// Every text shown on screen (default view only while nothing is expanded).
String visibleText(WidgetTester tester) => [
  for (final w in tester.widgetList<Text>(find.byType(Text)))
    w.data ?? w.textSpan?.toPlainText() ?? '',
].join('\n');

void main() {
  testWidgets(
    'the activation decision reads as two plain sentences at 390px; the full scope is optional',
    (tester) async {
      final api = await mount(tester, activation());
      expect(
        find.text('Activate the clearer review answers and phone access.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Briefly restart the two services and preserve your saved decisions.',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Brief local Bridge/review downtime; phone access requires the Mac awake and online.',
        ),
        findsOneWidget,
      );
      expect(
        find.widgetWithText(FilledButton, 'Activate both'),
        findsOneWidget,
      );
      expect(find.widgetWithText(FilledButton, 'Decide later'), findsOneWidget);
      final shown = visibleText(tester);
      for (final technical in [
        'c040570382524828',
        'a1a9b908',
        '/Users/',
        'PID',
        'exec_2026',
        'dec-exec',
        'idle-gated',
        'Authorizes:',
      ]) {
        expect(shown, isNot(contains(technical)), reason: technical);
      }
      expect(tester.takeException(), isNull, reason: 'no overflow at 390px');
      // Technical details: closed by default, complete when opened.
      await tester.ensureVisible(find.text('Technical details'));
      await tester.tap(find.text('Technical details'));
      await tester.pumpAndSettle();
      expect(find.textContaining('PID24796'), findsWidgets);
      expect(find.text('What each choice authorizes'), findsOneWidget);
      expect(find.textContaining('c040570382524828a49b5919'), findsWidgets);
      // In "Exact action confirmations" and in the recorded raw data.
      expect(find.textContaining(_confirmation), findsWidgets);
      expect(tester.takeException(), isNull);
      expect(api.posted, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'consent shows plain words, keeps the exact operation available, and sends it unchanged',
    (tester) async {
      final api = await mount(tester, activation());
      final button = find.widgetWithText(FilledButton, 'Activate both');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('Confirm: Activate both'), findsOneWidget);
      expect(
        find.textContaining('Your choice applies to the exact request'),
        findsOneWidget,
      );
      expect(visibleText(tester), isNot(contains('PID24796')));
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Technical details').last);
      await tester.pumpAndSettle();
      expect(
        find.textContaining(
          'Exact confirmation recorded with your choice:\n$_confirmation',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('version 781878094a5541c2'), findsOneWidget);
      expect(api.posted, isEmpty, reason: 'nothing is sent before consent');
      final confirm = find.widgetWithText(FilledButton, 'Activate both').last;
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      final sent = api.posted.single;
      expect(sent.path, 'approvals/example-project/$_id');
      expect(sent.body['expected_version'], '781878094a5541c2');
      expect(sent.body['outcome'], 'choose');
      expect(sent.body['option'], 'activate_review_and_phone');
      expect(
        sent.body['confirmation'],
        _confirmation,
        reason: 'the exact operation, never the shortened summary',
      );
      expect(
        sent.body.keys,
        unorderedEquals([
          'expected_version',
          'outcome',
          'option',
          'confirmation',
          'request_id',
        ]),
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  for (final outcome in ['approve', 'reject', 'defer']) {
    testWidgets(
      'an older decision without a summary: $outcome is plain by default and sent exactly',
      (tester) async {
        final api = await mount(tester, older());
        expect(
          find.textContaining('This older decision has no short summary'),
          findsOneWidget,
        );
        expect(visibleText(tester), isNot(contains('PID')));
        expect(visibleText(tester), isNot(contains('/Users/')));
        final label = switch (outcome) {
          'approve' => 'Authorize',
          'reject' => 'Decline',
          _ => 'Decide later',
        };
        final button = find.widgetWithText(FilledButton, label);
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, label).last);
        await tester.pumpAndSettle();
        final sent = api.posted.single;
        expect(sent.body['outcome'], outcome);
        expect(sent.body['expected_version'], 'v-older');
        expect(
          sent.body['confirmation'],
          'Exact $outcome confirmation for dec-older.',
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'a recorded decision keeps its exact confirmation under Technical details at 390px',
    (tester) async {
      final closed = {
        ...activation(),
        'needs_owner': false,
        'state': 'authorized_by_owner',
        'state_label': 'Approved (authorized, not yet verified as done)',
        'actions': <Json>[],
        'recorded_outcome': {
          'label': 'Approved by the owner',
          'at': '2026-11-14T02:01:34Z',
          'by': 'the owner in the Bridge Monitor (remote)',
          'owner_request': 'Confirmed in the Bridge Monitor: $_confirmation',
        },
      };
      await mount(tester, closed);
      expect(
        find.text('Decision recorded: Approved by the owner'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Your exact recorded confirmation is under'),
        findsOneWidget,
      );
      final shown = visibleText(tester);
      for (final technical in ['PID24796', 'c040570382524828', '/Users/']) {
        expect(shown, isNot(contains(technical)), reason: technical);
      }
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.text('Technical details'));
      await tester.tap(find.text('Technical details'));
      await tester.pumpAndSettle();
      expect(find.text('Your recorded confirmation'), findsOneWidget);
      expect(
        find.textContaining('Confirmed in the Bridge Monitor: $_confirmation'),
        findsWidgets,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'plainText keeps at most the requested sentences and drops identifiers',
    () {
      expect(plainText('One. Two. Three.'), 'One. Two.');
      expect(plainText('One. Two.', sentences: 1), 'One.');
      expect(plainText('Restart PID24796 now.'), '');
      expect(plainText('Manifest c040570382524828a49b5919 kept.'), '');
      expect(plainText('See /Users/someone/file.'), '');
      expect(plainText('Decision dec-exec_1 is open.'), '');
      expect(plainText('x' * 300), '');
      expect(plainText('  '), '');
    },
  );
}
