import 'package:ai_bridge/src/monitor/evidence_reconciliation.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart'
    show analyzerObservation, testScope;
import 'package:ai_bridge/src/review/retained_steps.dart';
import 'package:test/test.dart';

/// How the Monitor and the connector classify test evidence: a later pass resolves a failure only when it covers it (same
/// directory, same files), a wrapper that exited 0 proves nothing, baseline failures need retained baseline evidence, and the
/// independent review is shown beside the evidence with any disagreement explained. Synthetic checks throughout.
void main() {
  Map<String, Object?> check(
    int seq,
    String status, {
    String kind = 'test',
    List<String> files = const ['test/a_test.dart'],
    String cwd = '.',
    Map<String, Object?>? resolution,
    Map<String, Object?>? artifact,
    int? derivedFrom,
    String? step,
  }) => {
    'seq': seq,
    'kind': kind,
    'status': status,
    'command': 'dart test ${files.join(' ')}',
    'scope': {
      'files': files,
      'dirs': <String>[],
      'name': null,
      'cwd': cwd,
      // Proven identities: each file resolved against the directory the run started in.
      if (cwd != '(unknown)') ...{
        'ids': [for (final f in files) cwd == '.' ? f : '$cwd/$f'],
        'dir_ids': <String>[],
      },
    },
    'basis': 'recorded basis for $seq',
    'resolution': ?resolution,
    'artifact': ?artifact,
    if (derivedFrom != null) 'derived_from': 'ev_$derivedFrom',
    'step': ?step,
  };

  Map<String, Object?> reconcile(
    List<Map<String, Object?>> checks, {
    Map? review,
  }) => reconcileEvidence(checks, review: review);
  List<String> ids(Map<String, Object?> r, String key) => [
    for (final e in r[key] as List) '${(e as Map)['event_id']}',
  ];
  const accepted = {
    'status': 'reviewed',
    'acceptance_met': true,
    'at': '2026-11-14T23:01:01Z',
  };

  group('a later pass resolves a failure only when it covers it', () {
    test(
      'a later passing run of the same files corrects the failure and links the pass',
      () {
        final r = reconcile([check(10, 'failed'), check(20, 'passed')]);
        expect(ids(r, 'corrected_failures'), ['ev_10']);
        expect(
          (r['corrected_failures'] as List).single['resolved_by'],
          'ev_20',
        );
        expect(ids(r, 'current_failures'), isEmpty);
      },
    );

    test(
      'an unrelated later passing run (other files) leaves the failure current',
      () {
        final r = reconcile([
          check(10, 'failed'),
          check(20, 'passed', files: ['test/other_test.dart']),
        ]);
        expect(ids(r, 'current_failures'), ['ev_10']);
        expect(ids(r, 'corrected_failures'), isEmpty);
      },
    );

    test(
      'partial coverage: a pass that covers only one of two failing files resolves nothing',
      () {
        final failing = check(
          10,
          'failed',
          files: ['test/a_test.dart', 'test/b_test.dart'],
        );
        expect(
          ids(
            reconcile([
              failing,
              check(20, 'passed', files: ['test/a_test.dart']),
            ]),
            'current_failures',
          ),
          ['ev_10'],
        );
        expect(
          ids(
            reconcile([
              failing,
              check(20, 'passed', files: ['test/a_test.dart']),
              check(30, 'passed', files: ['test/b_test.dart']),
            ]),
            'corrected_failures',
          ),
          ['ev_10'],
        );
      },
    );

    test(
      'a full run in another directory (another package) does not cover the failure',
      () {
        final r = reconcile([
          check(10, 'failed', cwd: '/work/backend'),
          check(20, 'passed', files: const [], cwd: '/work/backend/frontend'),
        ]);
        expect(ids(r, 'current_failures'), ['ev_10']);
        expect(
          ids(
            reconcile([
              check(10, 'failed', cwd: '/work/backend'),
              check(20, 'passed', files: const [], cwd: '/work/backend'),
            ]),
            'corrected_failures',
          ),
          ['ev_10'],
        );
      },
    );

    test('an unknown directory proves nothing', () {
      final r = reconcile([
        check(10, 'failed', cwd: '(unknown)'),
        check(20, 'passed', cwd: '(unknown)'),
      ]);
      expect(ids(r, 'current_failures'), ['ev_10']);
    });

    test(
      'a later failure, or a pass that is itself unknown, resolves nothing',
      () {
        expect(
          ids(
            reconcile([check(10, 'failed'), check(20, 'failed')]),
            'current_failures',
          ),
          ['ev_10', 'ev_20'],
        );
        final r = reconcile([check(10, 'failed'), check(20, 'unknown')]);
        expect(ids(r, 'current_failures'), ['ev_10']);
        expect(ids(r, 'unknown_checks'), ['ev_20']);
      },
    );

    test(
      'a step derived from a command\'s retained output is ordered by sequence, not by its position in the list',
      () {
        // The derived pass (seq 5) is appended at the end of the list but happened BEFORE the failure (seq 10).
        final r = reconcile([
          check(10, 'failed'),
          check(5, 'passed', derivedFrom: 5, step: 'early'),
        ]);
        expect(ids(r, 'current_failures'), ['ev_10']);
      },
    );

    test(
      'a derived step of a command that is already failed is counted once',
      () {
        final r = reconcile([
          check(10, 'failed'),
          check(10, 'failed', derivedFrom: 10, step: 's1'),
        ]);
        expect(r['counts'], containsPair('current_failures', 1));
      },
    );
  });

  group('wrappers and unknowns stay visible', () {
    test(
      'a command whose wrapper exited 0 but whose result is unknown is an unknown check, never a pass',
      () {
        final r = reconcile([check(10, 'unknown')]);
        expect(ids(r, 'unknown_checks'), ['ev_10']);
        expect(r['counts'], containsPair('passed_checks', 0));
      },
    );

    test(
      'a wrapper that is unknown while a validator inside it failed: the failure is not hidden by the exit status',
      () {
        final r = reconcile([
          check(10, 'unknown'),
          check(10, 'failed', derivedFrom: 10, step: 'inner'),
        ]);
        expect(r['counts'], containsPair('unknown_checks', 1));
        expect((r['unknown_checks'] as List).single['steps'], {'failed': 1});
      },
    );
  });

  group('baseline failures need retained baseline evidence', () {
    test(
      'a failure bound to a verified baseline report by an audited explanation is a baseline failure, and stays failed',
      () {
        final explained = check(
          10,
          'failed',
          resolution: {
            'classification': 'known_baseline',
            'explanation_id': 'x1',
            'event_id': 'x1',
            'basis': 'retained report equal',
          },
        );
        final r = reconcile([explained]);
        expect(ids(r, 'baseline_failures'), ['ev_10']);
        expect(ids(r, 'current_failures'), isEmpty);
        expect((r['baseline_failures'] as List).single['explanation_id'], 'x1');
      },
    );

    test(
      'a configured name list that matches the failing names is an unverified claim: the failure stays current and no provenance gate is satisfied',
      () {
        final configured = check(
          10,
          'failed',
          artifact: {
            'baseline': {
              'configured': true,
              'verified': true,
              'file': 'baseline.txt',
              'new_failures': <String>[],
            },
          },
        );
        final r = reconcile([configured], review: accepted);
        expect(ids(r, 'baseline_failures'), isEmpty);
        expect(ids(r, 'current_failures'), ['ev_10']);
        final entry = (r['current_failures'] as List).single as Map;
        expect(
          entry['unverified_baseline_claim'],
          contains('names alone do not verify'),
        );
        expect(
          r['agreement'],
          'disagrees',
          reason: 'it does not hide behind an accepted review',
        );
      },
    );

    test(
      'matching names alone are not enough: with a new failure or no configured baseline the failure stays current',
      () {
        final withNew = check(
          10,
          'failed',
          artifact: {
            'baseline': {
              'configured': true,
              'verified': true,
              'file': 'baseline.txt',
              'new_failures': ['x'],
            },
          },
        );
        expect(ids(reconcile([withNew]), 'current_failures'), ['ev_10']);
        final none = check(
          10,
          'failed',
          artifact: {
            'baseline': {'configured': false, 'verified': false},
          },
        );
        final r = reconcile([none]);
        expect(ids(r, 'baseline_failures'), isEmpty);
        expect(
          (r['current_failures'] as List).single['note'],
          contains('unverified'),
        );
      },
    );

    test(
      'a baseline mismatch (no explanation recorded) is a current failure with the next action to record one',
      () {
        final r = reconcile([check(10, 'failed')]);
        final entry = (r['current_failures'] as List).single as Map;
        expect(entry['next_action'], contains('baseline_report_unchanged'));
      },
    );
  });

  group(
    'the review is shown beside the evidence, and a disagreement is explained',
    () {
      test(
        'accepted review with an open failure and an unknown check: explained, with the next action, nothing hidden',
        () {
          final r = reconcile([
            check(10, 'failed'),
            check(20, 'unknown', files: ['test/u_test.dart']),
          ], review: accepted);
          expect(r['agreement'], 'disagrees');
          final d = r['disagreement'] as Map;
          expect(
            d['summary'],
            allOf(
              contains('accepted'),
              contains('1 failed check'),
              contains('1 check(s) the Bridge could not judge'),
              contains('has not changed the review'),
            ),
          );
          expect(d['next_action'], isNotEmpty);
          expect(
            r['headline'],
            allOf(
              contains('1 current failure'),
              contains('independent review: accepted'),
            ),
          );
          expect((r['review'] as Map)['state'], 'accepted');
        },
      );

      test('accepted review and no open items agree', () {
        final r = reconcile([
          check(10, 'failed'),
          check(20, 'passed'),
        ], review: accepted);
        expect(r['agreement'], 'consistent');
        expect(r.containsKey('disagreement'), isFalse);
      });

      test(
        'a review that says acceptance was not met, with clean evidence, is explained rather than contradicted',
        () {
          final r = reconcile(
            [check(10, 'passed')],
            review: {'status': 'needs_correction', 'at': 'x'},
          );
          expect(r['agreement'], 'disagrees');
          expect((r['disagreement'] as Map)['summary'], contains('NOT met'));
        },
      );

      test(
        'the classification is not collapsed: all four classes and the review are reported separately',
        () {
          final r = reconcile([
            check(10, 'failed', files: ['test/a_test.dart']),
            check(11, 'passed', files: ['test/a_test.dart']),
            check(
              20,
              'failed',
              files: ['test/b_test.dart'],
              resolution: {
                'classification': 'known_baseline',
                'explanation_id': 'x',
                'event_id': 'x',
                'basis': 'b',
              },
            ),
            check(30, 'failed', files: ['test/c_test.dart']),
            check(40, 'unknown', files: ['test/d_test.dart']),
          ], review: accepted);
          expect(r['counts'], {
            'current_failures': 1,
            'baseline_failures': 1,
            'corrected_failures': 1,
            'unknown_checks': 1,
            'other_errors': 0,
            'passed_checks': 1,
          });
        },
      );
    },
  );

  group('resolved shell variables are used only when unambiguous', () {
    test(
      'test scope: a variable assigned once before the run, and a reporter option, resolve; two values or an unset variable stay unproven',
      () {
        final known = testScope(
          r'cd /x; E=/ev; dart test test/a_test.dart test/b_test.dart --file-reporter json:$E/r.json > $E/r.txt 2>&1; echo $? > $E/r.exit',
        );
        expect(known['files'], ['test/a_test.dart', 'test/b_test.dart']);
        expect(known['known'], isNot(false));
        expect(testScope(r'F=test/a_test.dart; dart test $F')['files'], [
          'test/a_test.dart',
        ]);
        for (final c in [
          r'dart test $F',
          r'F=test/a_test.dart; F=test/b_test.dart; dart test $F',
          r'dart test test/a_test.dart; dart test test/b_test.dart',
        ]) {
          expect(testScope(c)['known'], false, reason: c);
        }
      },
    );

    test(
      'test scope records the directory it ran in; an unresolvable directory is unknown',
      () {
        expect(
          testScope('cd sub; dart test test/a_test.dart', startCwd: '.')['cwd'],
          'sub',
        );
        expect(
          testScope(r'cd $X; dart test test/a_test.dart', startCwd: '.')['cwd'],
          '(unknown)',
        );
      },
    );

    test(
      'analyzer paths resolve a once-assigned variable, never a reassigned one',
      () {
        final ok = analyzerObservation(
          'f=tool/x_test.dart; dart analyze \$f',
          'Analyzing x_test.dart...\nNo issues found!',
          startCwd: '.',
        )!;
        expect(ok['known'], isTrue);
        expect(ok['paths'], ['tool/x_test.dart']);
        final twice = analyzerObservation(
          'f=a.dart; f=b.dart; dart analyze \$f',
          'No issues found!',
          startCwd: '.',
        )!;
        expect(twice['known'], isFalse);
      },
    );
  });

  group('retained validator outputs with the status in its own file', () {
    test(
      '`cmd > OUT 2>&1; echo \$? > OUT.exit` is a step with its exit file, expanded command and directory',
      () {
        final p = parseRetainedSteps(
          r'cd /w; E=/ev; dart analyze lib/a.dart > $E/11.txt 2>&1; echo $? > $E/11.exit; cat $E/11.exit',
        );
        expect(p.steps, hasLength(1));
        expect(p.steps.single.file, '/ev/11.txt');
        expect(p.steps.single.exitFile, '/ev/11.exit');
        expect(p.steps.single.command, 'dart analyze lib/a.dart');
        expect(p.steps.single.cwd, '/w');
      },
    );

    test(
      'a status echoed into the SAME file is not the sibling shape; an echo with prose is no step',
      () {
        expect(
          parseRetainedSteps(
            'dart analyze > o/a.txt 2>&1; echo \$? > o/a.txt',
          ).steps,
          isEmpty,
        );
        expect(
          parseRetainedSteps(
            'dart analyze > o/a.txt 2>&1; echo done > o/a.exit',
          ).steps,
          isEmpty,
        );
      },
    );

    test(
      'variables in the validator arguments are substituted so its scope is known',
      () {
        final p = parseRetainedSteps(
          r'E=/ev; flutter test tool/s_test.dart --dart-define=S=$E/shots > $E/24.txt 2>&1; echo $? > $E/24.exit',
        );
        expect(testScope(p.steps.single.command)['files'], [
          'tool/s_test.dart',
        ]);
      },
    );
  });
}
