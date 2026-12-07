import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/evidence_reconciliation.dart';
import 'package:ai_bridge/src/review/completion_lifecycle.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Every current status surface (Monitor progress and headline, the connector's test evidence, error report and project summary,
/// and the quality gates) shows the same classification of the same events and explains the independent review. Counts read from
/// the immutable completion snapshot stay unchanged and are labelled history. Nothing is made green: a failure with no covering
/// evidence and a check whose result cannot be verified stay open whatever the review says. Synthetic transcripts.
void main() {
  late Harness h;
  late Execution e;
  late DateTime t0;
  DateTime at(int s) => t0.add(Duration(seconds: s));

  setUp(() async {
    h = await Harness.create();
    e = await h.run('Synthetic completed execution');
    h.monitor.completions = h.store; // wired as the live server wires it
    await h.completion(e);
    e.startedAt = DateTime.now().toUtc().subtract(const Duration(minutes: 30));
    t0 = e.startedAt!;
    e.finishedAt = t0.add(const Duration(minutes: 10));
    File('${e.dir}/meta.json').writeAsStringSync(jsonEncode(e.toJson()));
    File(e.diffPath).writeAsStringSync(
      'diff --git a/lib/a.dart b/lib/a.dart\n--- a/lib/a.dart\n+++ b/lib/a.dart\n',
    );
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  const failed = '00:01 +0 -1: a works [E]\n00:01 +0 -1: Some tests failed.';
  const passed = '00:01 +1: All tests passed!';

  Future<void> replay(
    List<({String id, String command, String result, bool error})> calls,
  ) async {
    File(e.stdoutPath).writeAsStringSync('');
    h.monitor.tracker(e).catchUp();
    h.review.index(e).catchUp();
    final lines = <Map>[
      {
        'type': 'system',
        'subtype': 'init',
        'apiKeySource': 'none',
        'session_id': 'synthetic',
      },
    ];
    for (var i = 0; i < calls.length; i++) {
      final c = calls[i];
      lines.add({
        'type': 'assistant',
        'timestamp': at(420 + i).toIso8601String(),
        'message': {
          'content': [
            {
              'type': 'tool_use',
              'id': c.id,
              'name': 'Bash',
              'input': {'command': c.command},
            },
          ],
        },
      });
      lines.add({
        'type': 'user',
        'timestamp': at(440 + i).toIso8601String(),
        'message': {
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': c.id,
              'content': c.result,
              'is_error': c.error,
            },
          ],
        },
      });
    }
    File(
      e.stdoutPath,
    ).writeAsStringSync('${lines.map(jsonEncode).join('\n')}\n');
    await h.store.reclassify(e, force: true);
  }

  ({String id, String command, String result, bool error}) call(
    String id,
    String command,
    String result, {
    bool error = false,
  }) => (id: id, command: command, result: result, error: error);

  Future<void> review(String status, bool met) async {
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': status,
      'acceptance_met': met,
    });
  }

  /// Every surface's counts for the same execution.
  Future<Map<String, Map>> surfaces() async {
    final current = await h.monitor.currentEvidence(e);
    final progress =
        ((await h.monitor.summary(e))['progress'] as Map)['tests'] as Map;
    final connector =
        (await h.review.testEvidence(e))['evidence_reconciliation'] as Map;
    final errors =
        (await h.review.errorReport(e))['evidence_reconciliation'] as Map;
    final record = h.store.read(e)!;
    final lifecycle = completionLifecycle(
      latest: e,
      record: record,
      post: null,
      planned: null,
      successor: null,
      currentEvidence: current,
    );
    final project = ProjectSummaries(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
    ).summary('demo', currentEvidence: current);
    return {
      'current': current,
      'monitor': progress['reconciliation'] as Map,
      'connector': connector,
      'errors': errors,
      'gates': lifecycle['quality_gates'] as Map,
      'project':
          ((project['engineering'] as Map)['latest_measured']
                  as Map)['current_evidence']
              as Map? ??
          const {},
    };
  }

  void expectAgreement(Map<String, Map> s) {
    final counts = s['current']!['counts'];
    expect(
      s['monitor']!['counts'],
      counts,
      reason: 'Monitor headline and detail',
    );
    expect(
      s['connector']!['counts'],
      counts,
      reason: 'connector test evidence',
    );
    expect(s['errors']!['counts'], counts, reason: 'connector error report');
    expect(
      s['project']!['counts'],
      counts,
      reason: 'connector project summary',
    );
    expect(s['monitor']!['headline'], s['current']!['headline']);
    expect(s['gates']!['basis'], 'current_evidence');
    expect(
      s['gates']!['unresolved_failed_checks'],
      (counts as Map)['current_failures'],
    );
    expect(s['gates']!['unresolved_unknown_checks'], counts['unknown_checks']);
  }

  test(
    'accepted review with open evidence: every surface shows the same open failure and explains the disagreement; nothing is green',
    () async {
      await replay([
        call('c1', 'dart test test/a_test.dart', failed, error: true),
      ]);
      await review('reviewed', true);
      final s = await surfaces();
      expectAgreement(s);
      expect((s['current']!['counts'] as Map)['current_failures'], 1);
      for (final k in ['monitor', 'connector', 'errors']) {
        expect(s[k]!['agreement'], 'disagrees', reason: k);
        expect(
          (s[k]!['disagreement'] as Map)['summary'],
          contains('accepted'),
          reason: k,
        );
        expect((s[k]!['review'] as Map)['state'], 'accepted', reason: k);
      }
      expect(s['gates']!['state'], 'failing');
      expect(s['gates']!['agreement'], 'disagrees');
      expect(s['gates']!['text'], contains('failing now'));
    },
  );

  test(
    'failed review with passing tests: every surface says the review is not met although evidence is clean, and no surface turns it into a pass',
    () async {
      await replay([call('c1', 'dart test test/a_test.dart', passed)]);
      await review('needs_correction', false);
      final s = await surfaces();
      expectAgreement(s);
      expect((s['current']!['counts'] as Map)['current_failures'], 0);
      for (final k in ['monitor', 'connector', 'errors']) {
        expect(s[k]!['agreement'], 'disagrees', reason: k);
        expect(
          (s[k]!['disagreement'] as Map)['summary'],
          contains('NOT met'),
          reason: k,
        );
      }
      expect((s['monitor']!['review'] as Map)['state'], 'not_met');
    },
  );

  test(
    'a failure followed by a covering pass is corrected on every surface and linked to the pass; the snapshot is labelled history',
    () async {
      await replay([
        call('c1', 'dart test test/a_test.dart', failed, error: true),
        call('c2', 'dart test test/a_test.dart', passed),
      ]);
      await review('reviewed', true);
      final s = await surfaces();
      expectAgreement(s);
      final counts = s['current']!['counts'] as Map;
      expect(counts['current_failures'], 0);
      expect(counts['corrected_failures'], 1);
      expect(
        ((s['connector']!['corrected_failures'] as List).single
            as Map)['resolved_by'],
        startsWith('ev_'),
      );
      expect(s['gates']!['state'], 'passing');
      final snapshot = s['gates']!['historical_snapshot'] as Map;
      expect(snapshot['basis'], 'completion_snapshot');
      expect(snapshot['note'], contains('history, not the current verdict'));
    },
  );

  test(
    'a check whose result cannot be verified stays unknown on every surface, and the quality gate is failing, not green',
    () async {
      await replay([call('c1', 'dart test test/b_test.dart | tail -3', 'ok')]);
      await review('reviewed', true);
      final s = await surfaces();
      expectAgreement(s);
      expect((s['current']!['counts'] as Map)['unknown_checks'], 1);
      expect((s['current']!['counts'] as Map)['passed_checks'], 0);
      expect(s['gates']!['state'], 'failing');
      expect(s['monitor']!['agreement'], 'disagrees');
    },
  );

  test(
    'a configured name list that matches the failing names is shown as an unverified claim and clears nothing on any surface',
    () async {
      File(
        '${h.tp.projectDir}/baseline.txt',
      ).writeAsStringSync('test/a_test.dart: a works\n');
      await replay([
        call('c1', 'dart test test/a_test.dart', failed, error: true),
      ]);
      final s = await surfaces();
      expectAgreement(s);
      expect((s['current']!['counts'] as Map)['baseline_failures'], 0);
      expect((s['current']!['counts'] as Map)['current_failures'], 1);
      final record = h.store.read(e)!['verification'] as Map;
      expect(
        record['inherited_checks_failed'],
        0,
        reason: 'the stored record also refuses a name-only inheritance',
      );
    },
  );

  test(
    'passing tests plus an unresolved NON-check error: every surface keeps it visible and the gate is not passing',
    () async {
      await replay([
        call('c1', 'dart test test/a_test.dart', passed),
        call('c2', 'grep -r missing_symbol lib', '', error: true),
      ]);
      await review('reviewed', true);
      final s = await surfaces();
      expectAgreement(s);
      final counts = s['current']!['counts'] as Map;
      expect(counts['current_failures'], 0);
      expect(counts['unknown_checks'], 0);
      expect(
        counts['other_errors'],
        1,
        reason: 'a failed non-validator command is an error, not a check',
      );
      for (final k in ['monitor', 'connector', 'errors', 'project']) {
        expect((s[k]!['counts'] as Map)['other_errors'], 1, reason: k);
        expect((s[k]!['other_errors'] as List), hasLength(1), reason: k);
      }
      expect(
        s['gates']!['state'],
        'failing',
        reason: 'passing tests must not produce a passing overall gate',
      );
      expect(s['gates']!['other_unresolved_errors'], 1);
      expect(s['gates']!['text'], contains('other unresolved error'));
      expect(
        s['monitor']!['agreement'],
        'disagrees',
        reason: 'the accepted review stays separate from the open error',
      );
      expect(
        (s['monitor']!['disagreement'] as Map)['summary'],
        contains('not checks'),
      );
      expect(
        (s['monitor']!['headline'] as String),
        contains('1 other unresolved error'),
      );
    },
  );

  test(
    'a check-backed error is not counted twice: a failing test is one current failure and no other error',
    () async {
      await replay([
        call('c1', 'dart test test/a_test.dart', failed, error: true),
      ]);
      final s = await surfaces();
      expectAgreement(s);
      final counts = s['current']!['counts'] as Map;
      expect(counts['current_failures'], 1);
      expect(counts['other_errors'], 0);
    },
  );

  test(
    'the accepted review record is byte-identical before and after the surfaces read the evidence',
    () async {
      await replay([
        call('c1', 'dart test test/a_test.dart', passed),
        call('c2', 'grep -r missing lib', '', error: true),
      ]);
      await review('reviewed', true);
      final before = File('${e.dir}/completion.json').readAsStringSync();
      await surfaces();
      expect(File('${e.dir}/completion.json').readAsStringSync(), before);
      expect(jsonDecode(before)['review']['acceptance_met'], true);
    },
  );

  test(
    'the completion snapshot itself is untouched by asking for the current evidence',
    () async {
      await replay([
        call('c1', 'dart test test/a_test.dart', failed, error: true),
      ]);
      final before = File('${e.dir}/completion.json').readAsStringSync();
      await surfaces();
      expect(File('${e.dir}/completion.json').readAsStringSync(), before);
    },
  );

  test(
    'a lifecycle built without the current reading says so and shows only the labelled snapshot (never a contradictory verdict)',
    () {
      final lifecycle = completionLifecycle(
        latest: e,
        record: {
          'verification': {'unresolved_checks_failed': 6, 'checks_failed': 9},
          'errors': const {},
          'review': const {},
        },
        post: null,
        planned: null,
        successor: null,
      );
      final gates = lifecycle['quality_gates'] as Map;
      expect(gates['state'], 'current_evidence_not_computed');
      expect(gates.containsKey('unresolved_failed_checks'), isFalse);
      expect(
        (gates['historical_snapshot'] as Map)['unresolved_failed_checks'],
        6,
      );
      expect(gates['text'], contains('history'));
      expect(completionSnapshotBasis['basis'], 'completion_snapshot');
    },
  );

  test(
    'a failure whose package identity is unproven stays open on every surface with a missing-identity explanation, whatever later passes say',
    () async {
      await replay([
        call(
          'c1',
          r'cd $PKG; flutter test test/a_test.dart',
          failed,
          error: true,
        ),
        call('c2', 'flutter test test/a_test.dart', passed),
        call('c3', 'flutter test', passed),
      ]);
      await review('reviewed', true);
      final s = await surfaces();
      expectAgreement(s);
      final counts = s['current']!['counts'] as Map;
      expect(counts['current_failures'], 1);
      expect(counts['corrected_failures'], 0);
      for (final k in ['monitor', 'connector', 'errors', 'project']) {
        final entry = ((s[k]!['current_failures'] as List).single as Map);
        expect(
          entry['missing_identity'],
          contains('identity is not proven'),
          reason: k,
        );
        expect(
          entry['missing_identity'],
          contains('names alone are not identity'),
          reason: k,
        );
      }
      expect(s['gates']!['state'], 'failing');
      expect(s['gates']!['unresolved_failed_checks'], 1);
      expect(s['monitor']!['agreement'], 'disagrees');
    },
  );

  test(
    'the same failure with a recorded start directory IS cleared by a pass in that same package (positive control)',
    () async {
      await replay([
        call(
          'c1',
          'cd frontend; flutter test test/a_test.dart',
          failed,
          error: true,
        ),
        call(
          'c2',
          'cd ${h.tp.projectDir}/frontend; flutter test test/a_test.dart',
          passed,
        ),
      ]);
      final s = await surfaces();
      expectAgreement(s);
      expect((s['current']!['counts'] as Map)['current_failures'], 0);
      expect((s['current']!['counts'] as Map)['corrected_failures'], 1);
    },
  );

  test(
    'an old-record failure through the quality gate stays failing with the explanation, and the records are not modified',
    () {
      Map<String, Object?> old(String status, int seq) => {
        'seq': seq,
        'kind': 'test',
        'status': status,
        'command': 'flutter test test/a_test.dart',
        'scope': {
          'files': ['test/a_test.dart'],
          'dirs': <String>[],
          'name': null,
        },
      };
      final checks = [old('failed', 1), old('passed', 2)];
      final snapshot = jsonEncode(checks);
      final r = reconcileEvidence(
        checks,
        review: {'status': 'reviewed', 'acceptance_met': true, 'at': 'x'},
      );
      expect(
        jsonEncode(checks),
        snapshot,
        reason: 'historical records are byte-identical',
      );
      expect((r['counts'] as Map)['current_failures'], 1);
      expect(
        ((r['current_failures'] as List).single as Map)['missing_identity'],
        isNotNull,
      );
      final gates =
          completionLifecycle(
                latest: e,
                record: {
                  'verification': const {},
                  'errors': const {},
                  'review': const {},
                },
                post: null,
                planned: null,
                successor: null,
                currentEvidence: r,
              )['quality_gates']
              as Map;
      expect(gates['state'], 'failing');
    },
  );
}
