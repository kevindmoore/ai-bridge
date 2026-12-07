import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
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
    h = await Harness.create(
      testCommandPatterns: [
        r"dart\s+run\s+tool/change_aware_tests\.dart\s+run\b",
      ],
    );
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

  const runner =
      'dart run tool/change_aware_tests.dart run --tests test/a_test.dart,frontend/test/a_test.dart';

  /// The change-aware runner's own JSON report, as it prints it.
  String runnerReport(Map<String, String> results) =>
      const JsonEncoder.withIndent(' ').convert({
        'at': '2026-11-14T10:00:00Z',
        'command': 'run',
        'selected': results.length,
        'results': results,
        'failed_tests': [
          for (final r in results.entries)
            if (r.value == 'fail') '${r.key}: a works',
        ],
        'completion': {'exit_code': 0, 'done_success': true, 'complete': true},
      });

  test(
    'two packages with the same test name: a pass of the other package clears nothing on any surface; the same package does',
    () async {
      final root = h.tp.projectDir;
      await replay([
        call(
          'c1',
          'cd $root; $runner',
          runnerReport({
            'frontend/test/a_test.dart': 'fail',
            'test/a_test.dart': 'pass',
          }),
          error: true,
        ),
        call(
          'c2',
          'cd $root; dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
          runnerReport({'test/a_test.dart': 'pass'}),
        ),
      ]);
      await review('reviewed', true);
      final open = await surfaces();
      expectAgreement(open);
      expect(
        (open['current']!['counts'] as Map)['current_failures'],
        1,
        reason: 'test/a_test.dart passing is not frontend/test/a_test.dart',
      );
      expect(open['gates']!['state'], 'failing');
      for (final k in ['monitor', 'connector', 'errors', 'project']) {
        expect((open[k]!['counts'] as Map)['corrected_failures'], 0, reason: k);
      }

      await replay([
        call(
          'c1',
          'cd $root; $runner',
          runnerReport({
            'frontend/test/a_test.dart': 'fail',
            'test/a_test.dart': 'pass',
          }),
          error: true,
        ),
        call(
          'c2',
          'cd $root; dart run tool/change_aware_tests.dart run --tests frontend/test/a_test.dart',
          runnerReport({'frontend/test/a_test.dart': 'pass'}),
        ),
      ]);
      final cleared = await surfaces();
      expectAgreement(cleared);
      expect((cleared['current']!['counts'] as Map)['current_failures'], 0);
      expect((cleared['current']!['counts'] as Map)['corrected_failures'], 1);
    },
  );

  test(
    'a runner followed by cd into another package is ambiguous: the failure stays open on every surface, whatever passes later',
    () async {
      final root = h.tp.projectDir;
      await replay([
        call(
          'c1',
          '$runner; cd $root/frontend',
          runnerReport({'test/a_test.dart': 'fail'}),
          error: true,
        ),
        call(
          'c2',
          'cd $root/frontend; dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
          runnerReport({'test/a_test.dart': 'pass'}),
        ),
        call(
          'c3',
          'cd $root; dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
          runnerReport({'test/a_test.dart': 'pass'}),
        ),
      ]);
      final s = await surfaces();
      expectAgreement(s);
      expect((s['current']!['counts'] as Map)['current_failures'], 1);
      for (final k in ['monitor', 'connector', 'errors', 'project']) {
        expect(
          ((s[k]!['current_failures'] as List).single
              as Map)['missing_identity'],
          contains('identity is not proven'),
          reason: k,
        );
      }
      expect(s['gates']!['state'], 'failing');
    },
  );
}
