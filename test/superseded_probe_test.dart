import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart' show testScope;
import 'package:ai_bridge/src/review/evidence_explanations.dart';
import 'package:ai_bridge/src/review/removed_tests.dart';
import 'package:test/test.dart';
import 'support_review.dart';

/// The shape of a real finished execution whose completion was blocked by its own pre-fix probes: a probe test written to show
/// that a verifier accepted forged packages, run red (first it did not even load, then with some cases red, then all red), then
/// moved out of the project; the verifier was fixed; regression tests in another file were written and a later full run passed.
void main() {
  group('scope parsing and removed tests', () {
    test('a redirection target is where output goes, not something the run covers', () {
      final s = testScope(r'V=out/validation; flutter test test/v4_outline test/v4_audit test/a_test.dart > $V/focused.txt 2>&1; echo "EXIT_STATUS=$?" >> $V/focused.txt; tail -3 $V/focused.txt');
      expect(s['known'], isNot(false));
      expect(s['dirs'], ['test/v4_audit/', 'test/v4_outline/']);
      expect(s['files'], ['test/a_test.dart']);
    });

    test('a variable among the test arguments is still unproven', () {
      expect(testScope(r'flutter test $DIR > out.txt 2>&1')['known'], false);
      expect(testScope(r'flutter test test/a_test.dart --name "$X" > out.txt')['known'], false);
    });

    test('only a test file a command deleted or moved out of the project and that no longer exists counts as removed', () {
      final dir = Directory.systemTemp.createTempSync('removed_tests');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/test/kept_test.dart').createSync(recursive: true);
      final removed = removedTestFiles([
        'mv test/probe_test.dart /private/tmp/probe.txt',
        'rm -f test/gone_test.dart test/kept_test.dart',
        'git mv test/old_test.dart test/new_test.dart',
        'flutter test test/never_removed_test.dart',
      ], dir.path);
      expect(removed, {'test/probe_test.dart', 'test/gone_test.dart'}, reason: 'a rename inside the project is not a vanished probe');
    });
  });

  group('superseded pre-fix probes and jq inspections', () {
    late Harness h;
    late Execution e;
    late DateTime t0;
    const caller = {'authenticated': true, 'oauth_client_id': 'chatgpt-event-reviewer'};
    const probePath = 'test/false_accept_probe_test.dart';
    const regressionFile = 'test/verify_test.dart';
    const cases = ['1 changed linked row', '2 forged retained provenance', '3 truncated next body'];
    const regressions = ['a changed linked row cannot be verified', 'forged retained provenance is refused', 'a truncated next body is refused'];
    const source = '''
import 'package:flutter_test/flutter_test.dart';
void main() {
  test('1 changed linked row', () async {});
  test('2 forged retained provenance', () async {});
  test('3 truncated next body', () async {});
}
''';
    const regressionSource = '''
import 'package:flutter_test/flutter_test.dart';
void main() {
  group('verifier', () {
    test('a changed linked row cannot be verified', () async {});
    test('forged retained provenance is refused', () async {});
    test('a truncated next body is refused', () async {});
  });
}
''';
    String root() => h.tp.projectDir;
    DateTime at(int s) => t0.add(Duration(seconds: s));
    void write(String rel, String text, {DateTime? modified}) {
      final f = File('${root()}/$rel')..createSync(recursive: true);
      f.writeAsStringSync(text);
      f.setLastModifiedSync(modified ?? at(300));
    }

    String redLine(String name) => '00:00 +0 -1: $root/$probePath: $name [E]';
    final probeBody = [for (final c in cases) "  test('$c', () async {});"].join('\n');
    String create(String body) => "cat > $probePath <<'EOF'\nimport 'package:flutter_test/flutter_test.dart';\nvoid main() {\n$body\n}\nEOF\n";
    const t = 'flutter test $probePath > /private/tmp/probe_out.txt 2>&1; echo exit=\$?';

    void stream(List<({String id, String command, String result, bool error})> calls) {
      File(e.stdoutPath).writeAsStringSync('');
      h.monitor.tracker(e).catchUp();
      h.review.index(e).catchUp();
      final lines = <Map>[
        {'type': 'system', 'subtype': 'init', 'apiKeySource': 'none', 'session_id': 'synthetic-probe'},
      ];
      for (var i = 0; i < calls.length; i++) {
        final c = calls[i];
        lines.add({
          'type': 'assistant',
          'timestamp': at(420 + i).toIso8601String(),
          'message': {
            'content': [
              {'type': 'tool_use', 'id': c.id, 'name': 'Bash', 'input': {'command': c.command}},
            ],
          },
        });
        lines.add({
          'type': 'user',
          'timestamp': at(440 + i).toIso8601String(),
          'message': {
            'content': [
              {'type': 'tool_result', 'tool_use_id': c.id, 'content': c.result, 'is_error': c.error},
            ],
          },
        });
      }
      File(e.stdoutPath).writeAsStringSync('${lines.map(jsonEncode).join('\n')}\n');
    }

    ({String id, String command, String result, bool error}) call(String id, String command, String result, {bool error = false}) => (id: id, command: command, result: result, error: error);

    // The run order: load failure, partial red, all red then moved away, a later passing full run.
    List<({String id, String command, String result, bool error})> baseline({String? passResult, String? passCommand}) => [
      call('p0', '${create(probeBody)}$t', 'exit=1\n00:00 +0 -1: loading $root/$probePath [E]\n00:00 +0 -1: Some tests failed.'),
      call('p1', "sed -i '' 's/x/y/' $probePath && $t; grep -E \"\\[E\\]\" /private/tmp/probe_out.txt | sort -u", 'exit=1\n${redLine(cases[0])}\n${redLine(cases[1])}'),
      call('p2', 'perl -0pi -e "s/a/b/" $probePath && $t; grep -E "\\[E\\]" /private/tmp/probe_out.txt | sort -u | wc -l; grep -E "Some tests|All tests" /private/tmp/probe_out.txt | tail -1; mv $probePath /private/tmp/probe.txt', 'exit=1\n       3\n00:00 +0 -3: Some tests failed.'),
      call('p3', passCommand ?? 'flutter test test > .runs/v/focused.txt 2>&1; echo EXIT_STATUS=\$?; tail -1 .runs/v/focused.txt', passResult ?? 'EXIT_STATUS=0\n00:40 +50: All tests passed!'),
    ];

    Future<void> reclassify() => h.store.reclassify(e, force: true);
    Map<String, Object?> record() => h.store.read(e)!;
    List<Map> blockers() => ((record()['verification'] as Map)['blockers'] as List? ?? const []).cast<Map>();
    String id(String toolUse) => 'ev_${h.review.index(e).events.firstWhere((x) => x.toolUseId == toolUse).seq}';
    Future<Map<String, Object?>> explain(Map<String, Object?> args) => h.tools
        .call('explain_evidence', {'execution_id': e.id, 'reason': 'Retained evidence shows this; the Bridge verifies the facts itself.', ...args}, caller: caller)
        .then((o) => (jsonDecode(o.text.substring(o.text.indexOf('{'))) as Map).cast<String, Object?>());
    Future<String?> failure(Future<Object?> f) async {
      try {
        await f;
        return null;
      } catch (error) {
        return '$error';
      }
    }

    Map<String, Object?> request(String target, {List<String>? support, Map<String, Object?>? probe, List<Map>? coverage, bool apply = true, List<Map>? logs}) => {
      'kind': 'superseded_probe',
      'target': {'event_id': id(target)},
      'probe': probe ?? {'path': probePath, 'source': '.runs/v/probe_source.dart.txt', 'before_fix_log': '.runs/v/before_fix.txt'},
      'coverage': coverage ?? [for (var i = 0; i < cases.length; i++) {'probe_case': cases[i], 'regression': {'file': regressionFile, 'test': regressions[i]}}],
      'supporting_event_ids': support ?? [id('p3')],
      'supporting_artifacts': logs ?? [{'path': '.runs/v/focused.txt'}],
      'apply': apply,
    };

    Future<void> applyAll() async {
      for (final p in ['p0', 'p1', 'p2']) {
        await explain(request(p));
      }
    }

    void retained({bool failedRegression = false, bool skipped = false, DateTime? regressionModified}) {
      write('.runs/v/probe_source.dart.txt', source, modified: at(100));
      write('.runs/v/before_fix.txt', '${cases.map(redLine).join('\n')}\n00:00 +0 -3: Some tests failed.\n', modified: at(100));
      write(regressionFile, regressionSource, modified: regressionModified ?? at(200));
      write(
        '.runs/v/focused.txt',
        '${regressions.map((r) => '00:10 +4: $root/$regressionFile: verifier $r${failedRegression && r == regressions.last ? ' [E]' : ''}').join('\n')}\n00:40 +50${skipped ? ' ~2' : ''}: All tests passed!\n',
        modified: at(450),
      );
    }

    setUp(() async {
      h = await Harness.create();
      e = await h.run('Synthetic completed investigation with pre-fix probes');
      await h.completion(e);
      e.startedAt = DateTime.now().toUtc().subtract(const Duration(minutes: 30));
      t0 = e.startedAt!;
      e.finishedAt = t0.add(const Duration(minutes: 10));
      File('${e.dir}/meta.json').writeAsStringSync(jsonEncode(e.toJson()));
      File(e.diffPath).writeAsStringSync('diff --git a/$regressionFile b/$regressionFile\n--- a/$regressionFile\n+++ b/$regressionFile\n');
      retained();
      stream(baseline());
      await reclassify();
      await h.call('set_review_status', {'execution_id': e.id, 'status': 'reviewed', 'acceptance_met': false, 'note': 'Independent review: the verifier defects are corrected; acceptance is not met.'});
    });

    tearDown(() async {
      await h.shutdown();
      h.dispose();
    });

    test('before any explanation the raw probe iterations block as recorded', () {
      final ids = blockers().map((b) => b['evidence_id']).toSet();
      expect(ids, containsAll({id('p0'), id('p1'), id('p2')}));
    });

    test('exact coverage supersedes every probe iteration, keeps raw statuses and leaves the review untouched', () async {
      final review = jsonEncode(h.store.reviewOf(e));
      final preview = await explain(request('p2', apply: false));
      expect(preview['recorded'], false);
      expect((preview['facts'] as Map)['probe_cases'], hasLength(3));
      expect((preview['facts'] as Map)['pairing_asserted_by_caller'], true);
      expect(blockers().any((b) => b['evidence_id'] == id('p2')), isTrue, reason: 'a preview records nothing');
      await applyAll();
      expect(blockers().where((b) => const ['p0', 'p1', 'p2'].map(id).contains(b['evidence_id'])), isEmpty);
      final checks = (await h.review.facts(e, compare: false)).checks.cast<Map>();
      final p0 = checks.firstWhere((c) => 'ev_${c['seq']}' == id('p0')), p1 = checks.firstWhere((c) => 'ev_${c['seq']}' == id('p1'));
      expect(p0['status'], 'failed', reason: 'the raw result is never rewritten');
      expect(p1['status'], 'unknown');
      expect((p0['resolution'] as Map)['explanation_kind'], 'superseded_probe');
      final items = (await h.review.facts(e, compare: false)).errors.items.where((x) => x.eventId == id('p2'));
      expect(items.single.classification, 'corrected_and_verified');
      expect(jsonEncode(h.store.reviewOf(e)), review, reason: 'the independent review and its acceptance are untouched');
      expect(h.store.reviewOf(e)['acceptance_met'], false);
    });

    test('a recorded reporting failure stays visible and recoverable through reconciliation, and nothing is launched', () async {
      final before = h.manager.recent('demo', limit: 100).length;
      await h.tools.call('record_owner_report', {
        'execution_id': e.id,
        'summary': 'Intended report: the investigation finished with the verifier corrected.',
        'report_status': 'failed',
        'failure_reason': 'The conversation rejected the message with an error.',
      }, caller: caller);
      await applyAll();
      expect(record()['owner_report_failures'], hasLength(1), reason: 'explanations never clear a failed report attempt');
      expect(record()['owner_report'], isNull, reason: 'a failed attempt is never recorded as a report');
      final handoff = (await h.tool('get_pending_handoff', {'project': 'demo', 'source': 'mcp_event'}));
      expect((handoff['owner_report'] as Map)['state'], 'failed');
      expect((handoff['owner_report'] as Map)['failed_attempts'], 1);
      expect(h.manager.recent('demo', limit: 100).length, before, reason: 'no execution is launched');
      expect(h.manager.activeFor('demo'), isNull);
    });

    test('an exact repeat records nothing new', () async {
      await explain(request('p2'));
      final again = await explain(request('p2'));
      expect(again['unchanged'], true);
      expect(readExplanations(e), hasLength(1));
    });

    test('a genuinely unresolved failure, a failure of another file and an unrelated pass are not superseded', () async {
      // Another test file that fails, beside the probe in the same command.
      stream([
        ...baseline(),
        call('f0', 'flutter test test/other_test.dart', '00:01 +0 -1: Some tests failed.', error: true),
      ]);
      await reclassify();
      expect(await failure(explain(request('f0'))), contains('did not run exactly $probePath'));
      expect(blockers().any((b) => b['evidence_id'] == id('f0')), isTrue, reason: 'a genuine failure keeps blocking');
      // A passing run that does not cover the regression file proves nothing about it.
      stream(baseline(passCommand: 'flutter test test/unrelated_test.dart', passResult: '00:02 +9: All tests passed!'));
      await reclassify();
      expect(await failure(explain(request('p2'))), contains('No named run covers $regressionFile'));
      expect(blockers().any((b) => b['evidence_id'] == id('p2')), isTrue);
    });

    test('a failure in the probe output that is not the probe\'s own case is refused', () async {
      final calls = baseline();
      calls[2] = call('p2', calls[2].command, 'exit=1\n${redLine('9 some other test')}\n00:00 +0 -3: Some tests failed.');
      stream(calls);
      await reclassify();
      expect(await failure(explain(request('p2'))), contains('does not belong to the probe'));
    });

    test('a run that executed a different file than the probe is refused', () async {
      stream([
        ...baseline(),
        call('x0', 'flutter test test/verify_test.dart', '00:01 +0 -1: Some tests failed.', error: true),
      ]);
      await reclassify();
      expect(await failure(explain(request('x0'))), contains('did not run exactly $probePath'));
    });

    test('the pairing must be exact: no unpaired case, no invented case, no case paired twice', () async {
      final all = [for (var i = 0; i < cases.length; i++) {'probe_case': cases[i], 'regression': {'file': regressionFile, 'test': regressions[i]}}];
      expect(await failure(explain(request('p2', coverage: all.take(2).toList()))), contains('1 probe case(s) unpaired'));
      expect(await failure(explain(request('p2', coverage: [...all, {'probe_case': 'invented', 'regression': {'file': regressionFile, 'test': regressions[0]}}]))), contains('named that the probe does not define'));
      expect(await failure(explain(request('p2', coverage: [...all, all.first]))), contains('paired more than once'));
      expect(await failure(explain(request('p2', coverage: [for (final c in all) {...c, 'regression': {'file': regressionFile, 'test': 'does not exist'}}]))), contains('defines no test named'));
    });

    test('a probe that still exists, or is in the change set, is not superseded', () async {
      write(probePath, source);
      expect(await failure(explain(request('p2'))), contains('still exists in the project'));
      File('${root()}/$probePath').deleteSync();
      File(e.diffPath).writeAsStringSync('diff --git a/$probePath b/$probePath\n');
      expect(await failure(explain(request('p2'))), contains('change set still contains'));
    });

    test('a retained probe source that differs from what the execution wrote, or a pre-fix log missing a case, is refused', () async {
      write('.runs/v/probe_source.dart.txt', source.replaceAll('3 truncated next body', '3 something else'), modified: at(100));
      expect(await failure(explain(request('p2'))), contains('does not match the probe this execution wrote'));
      retained();
      write('.runs/v/before_fix.txt', '${cases.take(2).map(redLine).join('\n')}\n00:00 +0 -2: Some tests failed.\n', modified: at(100));
      expect(await failure(explain(request('p2'))), contains('does not show every probe case failing'));
    });

    test('artifact drift: a regression file edited after the covering run, or written outside the execution, is refused', () async {
      retained(regressionModified: at(500));
      expect(await failure(explain(request('p2'))), contains('after the covering run'));
      retained(regressionModified: t0.subtract(const Duration(hours: 1)));
      expect(await failure(explain(request('p2'))), contains('outside this execution'));
    });

    test('contradictory evidence: a passing log that shows a regression failed or a later failing run is refused', () async {
      retained(failedRegression: true);
      expect(await failure(explain(request('p2'))), contains('shows a test that failed'));
      retained(skipped: true);
      expect(await failure(explain(request('p2'))), contains('shows skipped tests'));
      retained();
      stream([
        ...baseline(),
        call('c0', 'flutter test test', '00:50 +40 -1: Some tests failed.', error: true),
      ]);
      await reclassify();
      expect(await failure(explain(request('p2'))), contains('after the covering run and did not pass'));
    });

    test('recovery: an explanation lapses when a retained artifact changes and holds again when it is restored', () async {
      await applyAll();
      expect(blockers().where((b) => b['evidence_id'] == id('p2')), isEmpty);
      write(regressionFile, '$regressionSource\n// edited later\n', modified: at(500));
      await reclassify();
      expect(blockers().any((b) => b['evidence_id'] == id('p2')), isTrue, reason: 'a changed artifact makes the explanation lapse');
      expect(readExplanations(e), hasLength(3), reason: 'the record itself is never deleted');
      retained();
      await reclassify();
      expect(blockers().where((b) => b['evidence_id'] == id('p2')), isEmpty, reason: 'unchanged evidence restores the verified explanation, read back from disk');
    });

    test('a removed pre-fix log makes the explanation lapse', () async {
      await applyAll();
      File('${root()}/.runs/v/before_fix.txt').deleteSync();
      await reclassify();
      expect(blockers().any((b) => b['evidence_id'] == id('p2')), isTrue);
    });

    group('read-only jq inspection', () {
      const jq = r'''T=/private/tmp/inspect; R=data/candidate_rows_20261103.json; jq -r '.bindings.keys[]' $R | sort > $T/keys.txt; wc -l < $T/keys.txt; echo "extra:"; comm -13 $T/keys.txt $T/other.txt; jq -c '.bindings|length, (.other|length)' $R''';
      const output = 'Exit code 5\n12\nextra:\njq: error (at data/candidate_rows_20261103.json:9): Cannot index number with string "bindings"';

      void streamJq(String command, String result, {bool error = true}) {
        stream([call('j0', command, result, error: error), call('j1', 'flutter test test', '00:40 +50: All tests passed!')]);
      }

      Map<String, Object?> jqRequest() => {
        'kind': 'exploratory_superseded',
        'target': {'event_id': id('j0')},
        'supporting_event_ids': [id('j1')],
        'supporting_artifacts': [{'path': '.runs/v/package.json'}],
        'apply': true,
      };

      setUp(() async {
        write('.runs/v/package.json', '{"consumed":{"data/candidate_rows_20261103.json":"abc"}}');
      });

      test('a jq filter error in a read-only inspection is explained from the later passing check and the retained consumer', () async {
        streamJq(jq, output);
        await reclassify();
        final applied = await explain(jqRequest());
        expect((applied['explanation'] as Map)['facts'], isA<Map>().having((m) => m['read_only_inspection'], 'read only', true));
      });

      test('it needs the exit status of jq, a jq error line and a jq last statement', () async {
        streamJq(jq, output.replaceFirst('Exit code 5', 'Exit code 1'));
        await reclassify();
        expect(await failure(explain(jqRequest())), contains('not one of jq'));
        streamJq(jq, 'Exit code 5\n12');
        await reclassify();
        expect(await failure(explain(jqRequest())), contains('no jq filter error'));
        streamJq('$jq; wc -l < \$T/keys.txt', output);
        await reclassify();
        expect(await failure(explain(jqRequest())), contains('does not end in a jq filter'));
      });

      test('writing into the project, other tools and substitutions are never explained as an inspection', () async {
        for (final bad in [
          'T=/private/tmp/i; jq . data/candidate_rows_20261103.json > data/out.json; jq -c .x data/candidate_rows_20261103.json',
          'T=/private/tmp/i; rm -rf data; jq -c .x data/candidate_rows_20261103.json',
          'T=/private/tmp/i; jq -c .x \$(ls data)',
          'jq -c .x \$UNKNOWN',
          'T=/private/tmp/i; python3 -c "print(1)"; jq -c .x data/candidate_rows_20261103.json',
        ]) {
          streamJq(bad, output);
          await reclassify();
          expect(await failure(explain(jqRequest())), isNotNull, reason: bad);
        }
      });

      test('another tool failing in the same command means the failure is not confined to jq', () async {
        streamJq(jq, 'Exit code 5\ncomm: /private/tmp/inspect/other.txt: No such file or directory\njq: error (at data/candidate_rows_20261103.json:9): bad');
        await reclassify();
        expect(await failure(explain(jqRequest())), contains('another tool also failed'));
      });
    });
  });
}
