import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/owner_actions.dart';

import 'decision_concise_test.dart' show activation, older, visibleText;
import 'support.dart' as fixture;

/// Recorded and selected decisions: the default card names the outcome, the
/// selected option and who acts next in plain words; ids, versions, hashes,
/// process ids, paths and the exact recorded wording are under Technical
/// details.
const _phone = Size(390, 844), _desktop = Size(1400, 1100);
const _sizes = {'390px': _phone, 'desktop': _desktop};

const _technical = [
  'activate_review_and_phone',
  '781878094a5541c2',
  'c040570382524828',
  'a1a9b908',
  'PID',
  '/Users/',
  'exec_2026',
  'dec-exec',
  'decision version',
];

/// The activation decision once chosen, as the server records it: the chosen
/// option's full text (with its identifiers) and the populated selection.
Json chosenActivation() {
  final open = activation();
  final action = (open['actions'] as List).first as Json;
  return {
    ...open,
    'needs_owner': false,
    'open': false,
    'state': 'decided_by_user',
    'state_label': 'Decided by the owner',
    'actions': <Json>[],
    'selection': {
      'state': 'selected',
      'option_id': 'activate_review_and_phone',
      'option_label': 'Activate both together',
      'decision_version': '781878094a5541c2',
    },
    'recorded_outcome': {
      'state': 'decided_by_user',
      'label': 'An option was chosen by the owner',
      'outcome': 'choose',
      'at': '2026-11-14T02:01:34Z',
      'by': 'the owner in the Bridge Monitor (remote)',
      'owner_request':
          'Confirmed in the Bridge Monitor: ${action['confirmation']}',
      'chosen': 'Activate both together: ${action['authorizes']}',
    },
    'after': {
      'state': 'waiting_for_owner',
      'label': 'The activation waits for its independent review.',
      'reason': 'Nothing has run; the reviewer acts next.',
    },
  };
}

Future<fixture.FakeApi> mount(WidgetTester tester, Json d, Size size) async {
  tester.view.physicalSize = size;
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

Future<void> openDetails(WidgetTester tester) async {
  final tile = find.text('Technical details').last;
  await tester.ensureVisible(tile);
  await tester.tap(tile);
  await tester.pumpAndSettle();
}

void expectPlain(WidgetTester tester) {
  final shown = visibleText(tester);
  for (final technical in _technical) {
    expect(shown, isNot(contains(technical)), reason: technical);
  }
}

void main() {
  _sizes.forEach((name, size) {
    testWidgets(
      'recorded selection at $name: the label, outcome and next actor are plain; '
      'the option id, decision version and exact choice are under Technical details',
      (tester) async {
        final api = await mount(tester, chosenActivation(), size);
        expect(
          find.text('Decision recorded: An option was chosen by the owner'),
          findsOneWidget,
        );
        // First: no identifier, version, hash, PID or path leaks by default.
        expectPlain(tester);
        expect(
          find.text('Selected option: Activate both together.'),
          findsOneWidget,
        );
        expect(
          find.text(
            'Recorded at 2026-11-14T02:01:34Z by the owner in the Bridge Monitor (remote).',
          ),
          findsOneWidget,
        );
        expect(
          find.text('The activation waits for its independent review.'),
          findsOneWidget,
        );
        expect(
          find.text('Nothing has run; the reviewer acts next.'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Your exact recorded confirmation is under'),
          findsOneWidget,
        );
        expect(find.textContaining('This decision is closed'), findsOneWidget);
        expect(find.byType(FilledButton), findsNothing);
        expect(tester.takeException(), isNull, reason: 'no overflow');

        await openDetails(tester);
        expect(find.text('Recorded selection'), findsOneWidget);
        expect(
          find.text(
            'Selected option: Activate both together (activate_review_and_phone), '
            'decision version 781878094a5541c2.',
          ),
          findsOneWidget,
        );
        expect(find.text('Your recorded choice'), findsOneWidget);
        final record = chosenActivation()['recorded_outcome'] as Json;
        expect(find.text(record['chosen'] as String), findsOneWidget);
        expect(find.text('Your recorded confirmation'), findsOneWidget);
        expect(find.text(record['owner_request'] as String), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(api.posted, isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );
  });

  testWidgets(
    'a recorded choice and confirmation with identifiers but no selection: '
    'plain at 390px, each exact text once under Technical details',
    (tester) async {
      final record = {...chosenActivation()}..remove('selection');
      await mount(tester, record, _phone);
      expectPlain(tester);
      expect(
        find.text('Decision recorded: An option was chosen by the owner'),
        findsOneWidget,
      );
      expect(
        find.text('Your exact choice is under Technical details.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Your exact recorded confirmation is under'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await openDetails(tester);
      final outcome = record['recorded_outcome'] as Json;
      expect(find.text('Your recorded choice'), findsOneWidget);
      expect(find.text(outcome['chosen'] as String), findsOneWidget);
      // The owner's existing disclosure of the confirmation, not duplicated.
      expect(find.text('Your recorded confirmation'), findsOneWidget);
      expect(find.text(outcome['owner_request'] as String), findsOneWidget);
      expect(find.text('Recorded selection'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a legacy record without a summary or option label keeps the outcome and points to the exact choice',
    (tester) async {
      final legacy = {
        ...older(),
        'needs_owner': false,
        'open': false,
        'state': 'decided_by_user',
        'state_label': 'Decided by the owner',
        'actions': <Json>[],
        'selection': {
          'state': 'selected',
          'option_id': 'opt-7f3a9c2e1b4d5a6f',
          'decision_version': 'v-older',
        },
        'recorded_outcome': {
          'label': 'An option was chosen by the owner',
          'at': '2026-10-01T00:05:00Z',
          'by': 'owner via auth-legacy-session at /Users/someone/.bridge',
          'chosen': 'Option opt-7f3a9c2e1b4d5a6f for PID 4242',
        },
      };
      await mount(tester, legacy, _phone);
      expect(
        find.text('Decision recorded: An option was chosen by the owner'),
        findsOneWidget,
      );
      // First: no identifier, version, credential name, PID or path leaks.
      final shown = visibleText(tester);
      for (final technical in [
        'opt-7f3a9c2e',
        'v-older',
        'auth-legacy',
        '/Users/',
        'PID',
      ]) {
        expect(shown, isNot(contains(technical)), reason: technical);
      }
      expect(find.text('Recorded at 2026-10-01T00:05:00Z.'), findsOneWidget);
      expect(
        find.text('Your exact choice is under Technical details.'),
        findsOneWidget,
      );
      expect(
        find.textContaining('This older decision has no short summary'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await openDetails(tester);
      expect(
        find.text(
          'Selected option:  (opt-7f3a9c2e1b4d5a6f), decision version v-older.',
        ),
        findsOneWidget,
      );
      expect(
        find.text('Option opt-7f3a9c2e1b4d5a6f for PID 4242'),
        findsOneWidget,
      );
      expect(find.text('Recorded by'), findsOneWidget);
      expect(
        find.text('owner via auth-legacy-session at /Users/someone/.bridge'),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'open and confirmation views at desktop stay plain and keep the exact scope',
    (tester) async {
      final api = await mount(tester, activation(), _desktop);
      expect(
        find.text('Activate the clearer review answers and phone access.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Brief local Bridge/review downtime; phone access requires the Mac awake and online.',
        ),
        findsOneWidget,
      );
      expectPlain(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Activate both'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm: Activate both'), findsOneWidget);
      expectPlain(tester);
      expect(tester.takeException(), isNull);
      await openDetails(tester);
      expect(find.textContaining('version 781878094a5541c2'), findsOneWidget);
      expect(api.posted, isEmpty, reason: 'nothing is sent before consent');
      await tester.pumpWidget(const SizedBox());
    },
  );

  _sizes.forEach((name, size) {
    testWidgets(
      'a refused submission at $name: plain headline, technical cause closed, retry sends the same exact request',
      (tester) async {
        final api = await mount(tester, activation(), size);
        var attempts = 0;
        api.onPost = (path, body, action) async {
          if (++attempts == 1) {
            throw BridgeFailure(
              'The Bridge could not save this choice. Try again.',
              details: 'HTTP 503 temporarily_unavailable for dec-exec_20261114_011458_e8e5df at PID 73273',
              retryable: true,
            );
          }
          return {
            'durable': true,
            'decision': {...activation(), 'open': true},
          };
        };
        final choose = find.widgetWithText(FilledButton, 'Activate both');
        await tester.ensureVisible(choose);
        await tester.tap(choose);
        await tester.pumpAndSettle();
        final confirm = find.widgetWithText(FilledButton, 'Activate both').last;
        await tester.ensureVisible(confirm);
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('confirm-error')), findsOneWidget);
        expect(find.text('Not saved'), findsOneWidget);
        expect(
          find.text('The Bridge could not save this choice. Try again.'),
          findsOneWidget,
        );
        expectPlain(tester);
        expect(visibleText(tester), isNot(contains('HTTP 503')));
        expect(tester.takeException(), isNull);
        final cause = find.descendant(
          of: find.byKey(const Key('confirm-error')),
          matching: find.text('Technical details'),
        );
        await tester.ensureVisible(cause);
        await tester.tap(cause);
        await tester.pumpAndSettle();
        expect(
          find.textContaining('HTTP 503 temporarily_unavailable'),
          findsOneWidget,
        );
        expect(api.posted, hasLength(1));
        final retry = find.widgetWithText(FilledButton, 'Activate both').last;
        await tester.ensureVisible(retry);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(api.posted, hasLength(2));
        for (final key in [
          'expected_version',
          'outcome',
          'option',
          'confirmation',
        ]) {
          expect(api.posted[1].body[key], api.posted[0].body[key], reason: key);
        }
        expect(api.posted[1].body['expected_version'], '781878094a5541c2');
        expect(
          api.posted[1].body['confirmation'],
          ((activation()['actions'] as List).first as Json)['confirmation'],
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
  });
}
