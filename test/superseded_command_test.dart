import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/evidence_explanations.dart';
import 'package:ai_bridge/src/review/review_version.dart';
import 'package:ai_bridge/src/review/shell_scan.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';
import 'support_review.dart';

/// The report-generation command that the shell refused to parse (a helper named like an alias), later replaced by a
/// successful command that wrote the same report. Synthetic fixtures only: the shapes are those of a real execution, the
/// data is not.
void main() {
  group('shell scanner', () {
    test('reads redirections outside quotes only, so an arrow inside a jq program is not a write', () {
      final s = ShellScan.of(r"""A=out && jq -n --arg a "$(shasum -a 256 $A/in.txt | cut -d' ' -f1)" '{n:"x -> y"}' > $A/r.json && jq -c . $A/r.json""");
      expect(s.opaque, isFalse);
      expect(s.writes(), ['out/r.json']);
      expect(s.reads(), containsAll(['out/in.txt', 'out/r.json']));
      expect(s.unknown, isEmpty);
    });

    test('a function definition, a mutator and an interpreter are all recognised', () {
      final s = ShellScan.of(r'h() { shasum "$1"; } && h a.txt > r.json; rm -f b.txt; dart run tool/x.dart');
      expect(s.functions, {'h'});
      expect(s.writes(), containsAll(['r.json', 'b.txt']));
      expect(s.unknown, ['dart']);
    });

    test('a backslash-newline continuation is whitespace, so a jq program is still the program', () {
      final s = ShellScan.of('jq -n \\\n  --arg a "\$(shasum in.txt)" \'{a:\$a}\' > out.json');
      expect(s.reads(), ['in.txt']);
      expect(s.writes(), ['out.json']);
    });

    test('heredoc bodies are not commands; eval and backticks are opaque', () {
      final s = ShellScan.of("cat > notes.md <<'EOF'\nrm -rf / > x\nEOF\n");
      expect(s.writes(), ['notes.md']);
      expect(ShellScan.of('eval "rm x"').opaque, isTrue);
      expect(ShellScan.of('echo `date` > a').opaque, isTrue);
    });
  });

  group('review version', () {
    final review = {'status': 'reviewed', 'at': '2026-11-05T00:18:02.712292Z'};
    final claim = {
      'state': 'reviewed',
      'reviewed': {'status': 'reviewed', 'at': '2026-11-05T00:18:02.713075Z'},
      'history': [
        {'event': 'claimed', 'at': '2026-11-05T00:14:56.954174Z'},
        {'event': 'review recorded: reviewed', 'at': '2026-11-05T00:18:02.713075Z'},
        {'event': 'review recorded: reviewed', 'at': '2026-11-05T00:10:00.000001Z'},
      ],
    };

    test('the stored version and the claim stamp of the same review are both that review', () {
      expect(checkReviewVersion(supplied: '2026-11-05T00:18:02.712292Z', review: review, claim: claim).ok, isTrue);
      expect(checkReviewVersion(supplied: '2026-11-05T00:18:02.713075Z', review: review, claim: claim).ok, isTrue);
    });

    test('missing, truncated, earlier and invented versions are told apart and name the current one', () {
      final missing = checkReviewVersion(supplied: null, review: review, claim: claim);
      expect(missing.ok, isFalse);
      expect(missing.problem, allOf(contains('required'), contains('2026-11-05T00:18:02.712292Z')));
      final truncated = checkReviewVersion(supplied: '2026-11-05T00:18:02Z', review: review, claim: claim);
      expect(truncated.problem, allOf(contains('does not identify'), contains('712292')));
      final earlier = checkReviewVersion(supplied: '2026-11-05T00:10:00.000001Z', review: review, claim: claim);
      expect(earlier.problem, contains('earlier review'));
      expect(checkReviewVersion(supplied: 'nonsense', review: review, claim: claim).ok, isFalse);
    });

    test('an execution with no recorded review binds to nothing', () {
      final r = checkReviewVersion(supplied: 'x', review: {'status': 'not_reviewed'}, claim: const {});
      expect(r.ok, isFalse);
      expect(r.current, isNull);
    });
  });

  group('superseded report command', () {
    late Harness h;
    late Execution e;
    late DateTime t0;
    const caller = {'authenticated': true, 'oauth_client_id': 'chatgpt-event-reviewer'};
    String root() => h.tp.projectDir;
    DateTime at(int s) => t0.add(Duration(seconds: s));
    String sha(String t) => sha256.convert(utf8.encode(t)).toString();
    const dir = '.runs/a';
    const report = '$dir/report.json';

    void write(String rel, String text, {DateTime? modified}) {
      final f = File('${root()}/$rel')..createSync(recursive: true);
      f.writeAsStringSync(text);
      f.setLastModifiedSync(modified ?? at(300));
    }

    String reportText({String in1 = 'alpha', String in2 = 'beta'}) => jsonEncode({'a': sha(in1), 'b': sha(in2), 'note': 'a -> b'});

    String body(String fn, {String inputs = r'--arg x "$(F $A/in1.txt)" --arg y "$(F $A/in2.txt)"', String out = r'> $A/report.json'}) =>
        'A=$dir && $fn() { shasum -a 256 "\$1" | cut -d\' \' -f1; } && jq -n ${inputs.replaceAll('F', fn)} \'{x:\$x,y:\$y,note:"a -> b"}\' $out';

    const parseFailure = "Exit code 1\n(eval):1: defining function based on alias `history'\n(eval):1: parse error near `()'";

    ({String id, String command, String result, bool error}) call(String id, String command, String result, {bool error = false}) => (id: id, command: command, result: result, error: error);

    void stream(List<({String id, String command, String result, bool error})> calls) {
      File(e.stdoutPath).writeAsStringSync('');
      h.monitor.tracker(e).catchUp();
      h.review.index(e).catchUp();
      final lines = <Map>[
        {'type': 'system', 'subtype': 'init', 'apiKeySource': 'none', 'session_id': 'synthetic'},
      ];
      for (var i = 0; i < calls.length; i++) {
        final c = calls[i];
        lines.add({
          'type': 'assistant',
          'timestamp': at(420 + i * 4).toIso8601String(),
          'message': {
            'content': [
              {'type': 'tool_use', 'id': c.id, 'name': 'Bash', 'input': {'command': c.command}},
            ],
          },
        });
        lines.add({
          'type': 'user',
          'timestamp': at(422 + i * 4).toIso8601String(),
          'message': {
            'content': [
              {'type': 'tool_result', 'tool_use_id': c.id, 'content': c.result, 'is_error': c.error},
            ],
          },
        });
      }
      File(e.stdoutPath).writeAsStringSync('${lines.map(jsonEncode).join('\n')}\n');
    }

    String id(String toolUse) => 'ev_${h.review.index(e).events.firstWhere((x) => x.toolUseId == toolUse).seq}';
    Map<String, Object?> record() => h.store.read(e)!;
    List<Map> blockers() => ((record()['verification'] as Map)['blockers'] as List? ?? const []).cast<Map>();

    Future<Map<String, Object?>> explain(Map<String, Object?> args) => h.tools
        .call('explain_evidence', {'execution_id': e.id, 'reason': 'The shell refused to parse the first command; the later one wrote the report.', ...args}, caller: caller)
        .then((o) => (jsonDecode(o.text.substring(o.text.indexOf('{'))) as Map).cast<String, Object?>());
    Future<String?> failure(Future<Object?> f) async {
      try {
        await f;
        return null;
      } catch (error) {
        return '$error';
      }
    }

    Map<String, Object?> request({String failed = 'f0', String replacement = 'f1', String path = report, bool apply = false}) => {
      'kind': 'superseded_artifact_command',
      'target': {'event_id': id(failed)},
      'replacement': {'event_id': id(replacement)},
      'artifact': {'path': path},
      'apply': apply,
    };

    Future<void> standard({String? replacementCommand, String? failedOutput, bool replacementError = false}) async {
      write('$dir/in1.txt', 'alpha', modified: at(100));
      write('$dir/in2.txt', 'beta', modified: at(100));
      write(report, reportText(), modified: at(500));
      stream([
        call('f0', '${body('h')} && jq -c . $report', failedOutput ?? parseFailure, error: true),
        call('f1', replacementCommand ?? '${body('sh256')} && jq -c . $report', replacementError ? 'jq: error' : '', error: replacementError),
        call('f2', 'jq -c . $report', '{"a":"x"}'),
      ]);
      await h.store.reclassify(e, force: true);
    }

    setUp(() async {
      h = await Harness.create();
      e = await h.run('Synthetic report-generation replacement');
      await h.completion(e);
      e.startedAt = DateTime.now().toUtc().subtract(const Duration(minutes: 30));
      t0 = e.startedAt!;
      e.finishedAt = t0.add(const Duration(minutes: 10));
      File('${e.dir}/meta.json').writeAsStringSync(jsonEncode(e.toJson()));
      File(e.diffPath).writeAsStringSync('diff --git a/tool/x.dart b/tool/x.dart\n--- a/tool/x.dart\n+++ b/tool/x.dart\n');
    });

    tearDown(() async {
      await h.shutdown();
      h.dispose();
    });

    test('the failed command blocks until the audited replacement is recorded, then resolves as corrected, with the raw failure kept', () async {
      await standard();
      expect(blockers().map((b) => b['evidence_id']), [id('f0')]);
      expect(blockers().single['resolve_with'], contains('superseded_artifact_command'));
      final preview = await explain(request());
      expect(preview['recorded'], false);
      final facts = preview['facts'] as Map;
      expect(facts['failed_command_ran_nothing'], true);
      expect((facts['inputs'] as List).map((i) => (i as Map)['path']), ['$dir/in1.txt', '$dir/in2.txt']);
      expect((facts['artifact'] as Map)['sha256'], sha(reportText()));
      expect(blockers(), isNotEmpty, reason: 'a preview records nothing');
      final applied = await explain(request(apply: true));
      expect((applied['explanation'] as Map)['id'], isNotNull);
      expect(blockers(), isEmpty);
      final errors = record()['errors'] as Map;
      expect(errors['corrected_and_verified'], 1);
      expect(errors['unverified'], 0);
      expect(h.review.index(e).events.firstWhere((x) => x.toolUseId == 'f0').status, 'error', reason: 'the original failure is preserved');
      final items = (await h.review.facts(e, compare: false)).errors.items;
      final item = items.firstWhere((x) => x.eventId == id('f0'));
      expect(item.classification, 'corrected_and_verified');
      expect(item.resolution?['event_id'], id('f1'));
    });

    test('a repeated or simultaneous request leaves exactly one explanation and no extra work', () async {
      await standard();
      final results = await Future.wait([explain(request(apply: true)), explain(request(apply: true)), explain(request(apply: true))]);
      expect(results.where((r) => r['unchanged'] != true), hasLength(1));
      expect(readExplanations(e), hasLength(1));
      final again = await explain(request(apply: true));
      expect(again['unchanged'], true);
      expect(readExplanations(e), hasLength(1));
      expect(h.manager.activeFor('demo'), isNull);
    });

    test('the explanation survives a restart: re-read from disk it still verifies, and still resolves the blocker', () async {
      await standard();
      await explain(request(apply: true));
      final fresh = currentExplanations(e, root(), (await h.review.facts(e, compare: false)).checks, h.review.index(e));
      expect(fresh.single['valid'], true);
      await h.store.reclassify(e, force: true);
      expect(blockers(), isEmpty);
    });

    test('changed input bytes, a missing or edited report, and a later contradicting write each make it lapse', () async {
      await standard();
      await explain(request(apply: true));
      expect(blockers(), isEmpty);
      write('$dir/in2.txt', 'beta changed', modified: at(100));
      await h.store.reclassify(e, force: true);
      expect(blockers().map((b) => b['evidence_id']), [id('f0')], reason: 'the report no longer matches its input');
      write('$dir/in2.txt', 'beta', modified: at(100));
      await h.store.reclassify(e, force: true);
      expect(blockers(), isEmpty);
      File('${root()}/$report').writeAsStringSync(jsonEncode({'edited': true}));
      await h.store.reclassify(e, force: true);
      expect(blockers(), isNotEmpty);
      File('${root()}/$report').deleteSync();
      await h.store.reclassify(e, force: true);
      expect(blockers(), isNotEmpty);
    });

    test('rejections name the missing fact and record nothing', () async {
      Future<String?> refuse(Map<String, Object?> r) async => failure(explain(r));

      // A command that did start running is not covered, whatever its exit code.
      await standard(failedOutput: 'Exit code 1\njq: error: syntax error');
      expect(await refuse(request(apply: true)), contains('did not fail with shell parse diagnostics alone'));
      // Extra output besides the parse diagnostics: part of it may have run.
      await standard(failedOutput: '$parseFailure\nwrote 3 files');
      expect(await refuse(request(apply: true)), contains('parse diagnostics alone'));
      // Replacement reads fewer inputs.
      await standard(replacementCommand: body('sh256', inputs: r'--arg x "$(sh256 $A/in1.txt)"'));
      expect(await refuse(request(apply: true)), contains('different inputs'));
      // Replacement writes a different file.
      await standard(replacementCommand: body('sh256', out: r'> $A/other.json'));
      expect(await refuse(request(apply: true)), contains('must write exactly'));
      // Replacement failed.
      await standard(replacementError: true);
      expect(await refuse(request(apply: true)), contains('not a successful shell command'));
      // Replacement is not a read-only tool pipeline (it runs a project command).
      await standard(replacementCommand: '${body('sh256')} && dart run tool/x.dart');
      expect(await refuse(request(apply: true)), contains('not a read-only inspection tool'));
      // The report records a different input hash.
      await standard();
      write(report, reportText(in2: 'something else'), modified: at(500));
      expect(await refuse(request(apply: true)), contains('does not record the current sha256'));
      // The report predates the execution, or is missing.
      write(report, reportText(), modified: t0.subtract(const Duration(hours: 1)));
      expect(await refuse(request(apply: true)), contains('not written inside this execution'));
      File('${root()}/$report').deleteSync();
      expect(await refuse(request(apply: true)), contains('missing'));
      // No replacement named, wrong order, wrong artifact.
      await standard();
      expect(await refuse({...request(apply: true), 'replacement': <String, Object?>{}}), contains('replacement.event_id'));
      expect(await refuse(request(failed: 'f1', replacement: 'f0', apply: true)), anyOf(contains('not a failed shell command'), contains('not later')));
      expect(await refuse(request(path: '$dir/in1.txt', apply: true)), contains('must write exactly'));
      expect(readExplanations(e), isEmpty);
    });

    test('a later command that rewrites, removes or fails on the report contradicts it', () async {
      for (final later in [r'echo tampered > .runs/a/report.json', 'rm .runs/a/report.json', 'mv .runs/a/in1.txt .runs/a/old.txt', 'dart run tool/regen.dart .runs/a/report.json']) {
        write('$dir/in1.txt', 'alpha', modified: at(100));
        write('$dir/in2.txt', 'beta', modified: at(100));
        write(report, reportText(), modified: at(500));
        stream([call('f0', body('h'), parseFailure, error: true), call('f1', body('sh256'), ''), call('f2', later, '')]);
        final refusal = await failure(explain(request(apply: true)));
        expect(refusal, isNotNull, reason: later);
        expect(refusal, contains('after the replacement'), reason: later);
      }
      expect(readExplanations(e), isEmpty);
    });

    test('record_owner_report binds to the one stored review version: the claim carries the same stamp and every wrong value is explained', () async {
      await standard();
      await h.call('set_review_status', {'execution_id': e.id, 'status': 'reviewed', 'acceptance_met': false, 'note': 'Independent review: the investigation is informative; acceptance is not met.'});
      final stored = '${h.store.reviewOf(e)['at']}';
      final claimFile = File('${h.manager.config.stateDir}/chatgpt_handoff/claims/${e.id}.json');
      final claim = jsonDecode(claimFile.readAsStringSync()) as Map;
      expect((claim['reviewed'] as Map)['at'], stored, reason: 'one review, one stamp');
      Future<String?> report(String? at, {String outcome = 'valid_rejected_experiment'}) => failure(h.tools.call('record_owner_report', {
        'execution_id': e.id,
        'summary': 'Source preparation remains blocked; acceptance stays false and no inference ran.',
        'engineering_outcome': outcome,
        'hypothesis_id': 'source-first-replay',
        'candidate_disposition': 'isolated',
        'expected_review_at': ?at,
      }, caller: caller));
      expect(await report(null), allOf(contains('is required'), contains(stored)));
      expect(await report('2026-11-05T00:18:02Z'), allOf(contains('does not identify'), contains(stored)));
      expect(await report(stored, outcome: 'accepted'), contains('engineering_outcome must be'));
      // The correct version passes the version check; whatever refuses it next is a different, named reason.
      expect(await report(stored), isNot(contains('expected_review_at')));
      // A review recorded before the stamps were unified carries a slightly later claim stamp: that is the same review.
      final later = DateTime.parse(stored).add(const Duration(microseconds: 783)).toIso8601String();
      (claim['reviewed'] as Map)['at'] = later;
      claimFile.writeAsStringSync(jsonEncode(claim));
      expect(await report(later), isNot(contains('expected_review_at')));
    });

    test('recording the explanation changes no other reader: no launch, no owner decision, the review and its acceptance as before', () async {
      await standard();
      await h.call('set_review_status', {'execution_id': e.id, 'status': 'reviewed', 'acceptance_met': false, 'note': 'Independent review: informative preparation; acceptance is not met and no inference ran.'});
      final reviewBefore = jsonEncode(h.store.reviewOf(e));
      final runsBefore = h.manager.recent('demo', limit: 100).length;
      final post = h.automation.postReviewStatus('demo');
      expect(post['owner_decision_open'], false);
      await explain(request(apply: true));
      await explain(request(apply: true));
      expect(jsonEncode(h.store.reviewOf(e)), reviewBefore, reason: 'the independent review is untouched');
      expect(h.store.reviewOf(e)['acceptance_met'], false);
      expect(h.manager.recent('demo', limit: 100).length, runsBefore, reason: 'no successor is launched or queued');
      expect(h.manager.activeFor('demo'), isNull);
      final after = h.automation.postReviewStatus('demo');
      expect(after['owner_decision_open'], false);
      expect(after['open_decisions'], post['open_decisions']);
      expect(h.autonomy.decisions?.open('demo') ?? const [], isEmpty);
      final handoff = await h.tool('get_pending_handoff', {'project': 'demo'});
      expect(handoff['action'], isNot('needs_user'));
    });

    test('genuine failures stay: a failed test or validator cannot be replaced this way', () async {
      write('$dir/in1.txt', 'alpha', modified: at(100));
      write('$dir/in2.txt', 'beta', modified: at(100));
      write(report, reportText(), modified: at(500));
      stream([
        call('t0', 'dart test test/x_test.dart', 'Exit code 1\n00:01 +0 -1: Some tests failed.', error: true),
        call('f0', body('h'), parseFailure, error: true),
        call('f1', body('sh256'), ''),
      ]);
      await h.store.reclassify(e, force: true);
      expect(await failure(explain(request(failed: 't0', apply: true))), contains('parse diagnostics alone'));
      await explain(request(apply: true));
      expect(blockers().map((b) => b['evidence_id']), contains(id('t0')), reason: 'an unrelated real failure keeps blocking');
      expect(blockers().map((b) => b['evidence_id']), isNot(contains(id('f0'))));
    });
  });
}
