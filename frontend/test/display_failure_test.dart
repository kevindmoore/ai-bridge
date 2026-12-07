import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/diagnostics.dart';
import 'package:bridge_monitor/ui/dashboard.dart';

class _Boom extends StatelessWidget {
  const _Boom();
  @override
  Widget build(BuildContext context) =>
      throw StateError('deliberate build failure with token=SECRET-VALUE');
}

void main() {
  setUp(() => DisplayDiagnostics.instance.clear());
  group('malformed data at the boundary', () {
    test('wrong-typed progress is reduced to a safe shape and named by path, never by value', () {
      final r = sanitizeProgress({
        'execution': 'oops',
        'activity': [1],
        'subagents': {'a': 1},
        'engineering': {
          'counts': {'verified': 'many', 'pending': 2},
          'milestones': [
            {'id': 'a', 'title': 'x'},
            {'id': 'a', 'title': 'dup'},
            'junk',
            {'title': 'no id'},
          ],
          'remaining_criteria': 'text',
          'evaluation': {
            'groups': [1],
          },
        },
      });
      expect(r.value['execution'], isEmpty);
      expect(r.value['activity'], isEmpty);
      expect(r.value['subagents'], isEmpty);
      final g = r.value['engineering'] as Map;
      expect(g['counts'], {'verified': 0, 'pending': 2});
      expect(
        (g['milestones'] as List).map((m) => m['id']).toSet(),
        hasLength(3),
        reason: 'ids are unique so keyed tiles cannot collide',
      );
      expect(g.containsKey('remaining_criteria'), false);
      expect((g['evaluation'] as Map)['groups'], isEmpty);
      expect(r.problems.join(), isNot(contains('many')));
      expect(r.problems, isNotEmpty);
    });
    test('well-formed progress passes unchanged and reports nothing', () {
      final good = {
        'execution': {'id': 'e'},
        'activity': {'title': 't'},
        'subagents': [
          {'id': 's'},
        ],
        'engineering': {
          'counts': {'verified': 1},
          'milestones': [
            {'id': 'm', 'title': 't'},
          ],
        },
      };
      final r = sanitizeProgress(good);
      expect(r.problems, isEmpty);
      expect(r.value['engineering'], good['engineering']);
    });
    test('models tolerate wrong-typed fields instead of throwing', () {
      expect(Execution({'started_at': 5, 'finished_at': []}).startedAt, isNull);
      expect(
        Review({
          'decision': {'acceptance_met': 'yes', 'open_issues': 'x'},
        }).accepted,
        isNull,
      );
      expect(
        Review({
          'decision': {'open_issues': 'x'},
        }).issues,
        isEmpty,
      );
    });
    testWidgets(
      'malformed streamed progress still renders, and a problem is recorded without the payload',
      (t) async {
        final clean = sanitizeProgress({
          'execution': {'id': 'running'},
          'engineering': {'counts': 'bad', 'milestones': 'bad'},
          'activity': 'bad',
        });
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(children: workEvidence(clean.value)),
              ),
            ),
          ),
        );
        expect(t.takeException(), isNull);
        expect(clean.problems, isNotEmpty);
      },
    );
  });
  group('release-mode display fallback', () {
    testWidgets(
      'a deliberately thrown build error shows safe text with a reference, keeps normal reporting, and records technical detail',
      (t) async {
        final reported = <FlutterErrorDetails>[];
        final saved = FlutterError.onError;
        FlutterError.onError = reported.add;
        final restore = installDisplayDiagnostics();
        // installDisplayDiagnostics chains to the handler that was installed before it (the reporter above).
        await t.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Column(children: [Text('neighbor stays visible'), _Boom()]),
            ),
          ),
        );
        final ref = DisplayDiagnostics.referenceFor(
          'widget',
          StateError('deliberate build failure with token=SECRET-VALUE'),
        );
        expect(find.byKey(const Key('display-failure')), findsOneWidget);
        expect(find.textContaining(ref), findsOneWidget);
        expect(find.text('neighbor stays visible'), findsOneWidget);
        expect(
          find.textContaining('SECRET-VALUE'),
          findsNothing,
          reason: 'no exception text in the main interface',
        );
        expect(
          reported,
          isNotEmpty,
          reason: 'Flutter normal error reporting still runs',
        );
        final record = DisplayDiagnostics.instance.records.value.singleWhere(
          (r) => r.reference == ref,
        );
        expect(record.detail, contains('StateError'));
        expect(record.kind, 'widget');
        t.takeException();
        restore();
        FlutterError.onError = saved;
      },
    );
  });
}
