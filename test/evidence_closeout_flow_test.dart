import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/request_queue.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The evidence-to-closeout workflow end to end, on a synthetic project with the fake agent (no model runs):
/// a queued request is proposed and launched, its run captures validators in the shapes real runs use (a guard whose
/// output and exit status go to their own files, `guard; echo x=$?`, `cd ROOT; guard`, an inline script that crashes
/// before its only write), ChatGPT reviews it as a rejected experiment, explains the baseline guard failure and the
/// crashed inspection, records the disposition through evidence reconciliation and closes the experiment; then the next
/// queued request is proposed and runs. A second run, whose guard reported no status at all, is a genuine blocker until
/// a verification follow-up re-runs the guard plainly and its unchanged baseline failure is bound to the original.
const owner = {'channel': 'monitor', 'authenticated': true, 'access': 'remote'};
const reviewer = {'authenticated': true, 'oauth_client_id': 'chatgpt-event-reviewer'};
const guardOutput =
    'lib/a.dart:3 question_lookup A.b: c[d]\n'
    'lib/a.dart:3 question_lookup A.b: c[d]\n'
    'lib/b.dart:7 question_contains B.c: e.contains(f)\n'
    'GUARD FAIL: 3 unreviewed constructs. Do not expand the baseline.\n';

void main() {
  late Harness h;
  late ContinuationReconciler reconciler;

  File file(String rel) => File('${h.tp.projectDir}/$rel');
  void write(String rel, String text, {DateTime? modified}) {
    file(rel)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
    if (modified != null) file(rel).setLastModifiedSync(modified);
  }

  Map<String, Object?> json(ToolOutput o) =>
      o.structured.isNotEmpty ? o.structured : (jsonDecode(o.text.substring(o.text.indexOf('{'))) as Map).cast<String, Object?>();
  Future<Map<String, Object?>> call(String tool, Map<String, Object?> args) async => json(await h.tools.call(tool, args, caller: reviewer));
  Future<String> refusal(Future<Object?> f) async {
    try {
      await f;
    } on ToolError catch (error) {
      return error.message;
    }
    fail('expected a refusal');
  }

  /// A bash script that runs like Claude Code: it prints each Bash call, does what the command would have done to the
  /// project, then prints its result, with the time the call was made.
  String script(String name, List<({String command, String output, bool error, String effect})> calls) {
    final b = StringBuffer('set -e\nnow() { python3 -c \'import datetime;print(datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00","Z"))\'; }\n');
    String line(Map<String, Object?> m) => jsonEncode(m).replaceAll('__TS__', '__TS__');
    b.writeln("echo '${jsonEncode({'type': 'system', 'subtype': 'init', 'session_id': 'sess-$name', 'model': 'fake-model', 'permissionMode': 'auto'})}'");
    for (final (i, c) in calls.indexed) {
      final use = line({
        'type': 'assistant',
        'timestamp': '__TS__',
        'message': {
          'content': [
            {'type': 'tool_use', 'id': '$name$i', 'name': 'Bash', 'input': {'command': c.command}},
          ],
        },
      });
      final result = line({
        'type': 'user',
        'timestamp': '__TS__',
        'message': {
          'content': [
            {'type': 'tool_result', 'tool_use_id': '$name$i', 'content': c.output, 'is_error': c.error},
          ],
        },
      });
      b
        ..writeln('T="\$(now)"; sed "s|__TS__|\$T|g" <<\'USE$i\'')
        ..writeln(use)
        ..writeln('USE$i')
        ..writeln(c.effect)
        ..writeln('T="\$(now)"; sed "s|__TS__|\$T|g" <<\'RESULT$i\'')
        ..writeln(result)
        ..writeln('RESULT$i');
    }
    b.writeln("echo '${jsonEncode({'type': 'result', 'subtype': 'success', 'is_error': false, 'result': 'Replay finished; the candidate failed its gate.', 'session_id': 'sess-$name', 'num_turns': calls.length + 1})}'");
    final f = File('${h.tp.root.path}/$name.sh')..writeAsStringSync(b.toString());
    return f.path;
  }

  Future<Execution> finished(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 60));
    await h.completion(h.manager.get(id)!);
    return h.manager.get(id)!;
  }

  Future<Map<String, Object?>> check(Execution e, bool Function(Map<String, Object?> c) where) async =>
      (await h.review.facts(e, compare: false)).checks.firstWhere(where);
  String id(Map<String, Object?> c) => 'ev_${c['seq']}';
  List<String> blockers(Execution e) => [
    for (final b in (((h.store.read(e)!['verification'] as Map)['blockers'] as List?) ?? const []).whereType<Map>())
      '${b['evidence_id']}${b['step'] == null ? '' : '/${b['step']}'}',
  ];
  Map nextForReviewer() => h.automation.requests.view('demo')['next_for_reviewer'] as Map;

  Future<Execution> launchQueued(Map request, Execution follows, {Map<String, Object?> extra = const {}}) async {
    final plan = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'queue_id': request['queue_id'],
      'follows_execution_id': follows.id,
      'acceptance_criteria': 'The request is done exactly as written and its checks pass.',
      ...extra,
    });
    final proposal = plan['proposal_id'] ?? (h.automation.read('demo')['planned'] as Map)['proposal_id'];
    final launched = json(await h.tools.call('run_claude_task', {'project': 'demo', 'proposal_id': proposal}));
    return finished('${launched['execution_id']}');
  }

  Future<void> review(Execution e, {required bool accepted, String? note}) => h.call('set_review_status', {
    'execution_id': e.id,
    'status': 'reviewed',
    'acceptance_met': accepted,
    'note': note ?? (accepted ? 'Independently verified the finalized evidence.' : 'The replay ran validly; the candidate failed its predeclared gate.'),
  });

  setUp(() async {
    h = await Harness.create();
    final old = DateTime.now().toUtc().subtract(const Duration(hours: 1));
    // Run outputs are retained evidence, not project source (such as .acceptance_runs).
    write('.gitignore', '.runs/\n');
    write('tool/check_guard.dart', '// guard\n');
    write('tool/check_sizes.dart', '// sizes\n');
    write('data/cases_frozen_v1.json', '{"cases":[{"id":"c1","text":"Which division?"}]}\n');
    // The guard's report from before any of this work: its output and, separately, its exit status.
    write('.runs/baseline/guard_output.txt', guardOutput, modified: old);
    write('.runs/baseline/guard_exit.txt', '1\n', modified: old);
    h.autonomy.enable('demo', by: 'fixture owner');
    reconciler = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async => '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    h.tools.review!
      ..reconciler = reconciler
      ..summaries = ProjectSummaries(h.manager, automation: h.automation, recordOf: h.store.read, reconciler: reconciler);
  });

  tearDown(() async {
    reconciler.dispose();
    await h.shutdown();
    h.dispose();
  });

  final guardToFiles = (
    command: 'dart run tool/check_guard.dart > .runs/exp/guard_output.txt 2>&1; echo \$? > .runs/exp/guard_exit.txt; cat .runs/exp/guard_exit.txt',
    output: '1',
    error: false,
    effect: 'mkdir -p .runs/exp; cp .runs/baseline/guard_output.txt .runs/exp/guard_output.txt; printf "1\\n" > .runs/exp/guard_exit.txt',
  );
  final sizesEcho = (command: 'dart run tool/check_sizes.dart; echo sizes=\$?', output: 'SIZES PASS: 4 files, 0 failures\nsizes=0', error: false, effect: ':');
  final crashedInspection = (
    command:
        "mkdir -p .runs/scratch; python3 - <<'EOF'\nimport json\nq={c['id']:c['query'] for c in json.load(open('data/cases_frozen_v1.json'))['cases']}\njson.dump(q,open('.runs/scratch/queries.json','w'))\nEOF",
    output: 'Exit code 1\nTraceback (most recent call last):\n  File "<stdin>", line 2, in <module>\n  File "<stdin>", line 2, in <dictcomp>\nKeyError: \'query\'',
    error: true,
    effect: 'mkdir -p .runs/scratch',
  );
  final unitTests = (
    command: 'dart test test/exp_test.dart',
    output: '00:01 +3: All tests passed!',
    error: false,
    effect:
        'mkdir -p test; printf "void main() {}\\n" > test/exp_test.dart; printf \'{"inputs":["data/cases_frozen_v1.json"],"verdict":"reject"}\\n\' > .runs/exp/result.json; printf "\\n- Replay rejected.\\n" >> STATUS.md',
  );

  test('queued request -> run -> review -> explanations -> reconciliation -> closure -> the next queued request runs', timeout: const Timeout(Duration(minutes: 3)), () async {
    final root = await h.run('Root work.');
    await h.completion(root);
    await review(root, accepted: true);
    final cdList = (command: 'cd ${h.tp.projectDir}; dart run tool/check_sizes.dart', output: 'SIZES PASS: 4 files, 0 failures', error: false, effect: ':');
    final experiment = script('experiment', [guardToFiles, sizesEcho, cdList, crashedInspection, unitTests]);
    final a = h.automation.requests.enqueue('demo', title: 'Offline replay', text: 'Replay the candidate offline against the frozen cases. MODE=script FILE=$experiment', requestId: 'req-flow-a', caller: owner);
    final b = h.automation.requests.enqueue('demo', title: 'Next research', text: 'Research the next selection idea offline.', requestId: 'req-flow-b', caller: owner);
    expect(nextForReviewer()['queue_id'], a['queue_id']);

    // Execution: every validator status is the tool's own, read from what the command really reported.
    final e = await launchQueued(a, root);
    expect(e.state, ExecutionState.completed);
    final guard = await check(e, (c) => c['step'] == 'guard_output');
    expect(guard['status'], 'failed');
    expect(guard['retained_exit_file'], '.runs/exp/guard_exit.txt');
    expect((await check(e, (c) => '${c['command']}'.contains('echo sizes')))['status'], 'passed');
    expect((await check(e, (c) => '${c['command']}'.startsWith('cd ')))['status'], 'passed');
    final tests = await check(e, (c) => c['kind'] == 'test');
    expect(tests['status'], 'passed');
    final crashed = h.review.index(e).events.firstWhere((v) => v.status == 'error');

    // Independent review: a valid experiment whose candidate failed. Its disposition waits for the evidence.
    await review(e, accepted: false);
    await h.store.reclassify(e, force: true);
    expect(blockers(e), unorderedEquals(['${id(guard)}/guard_output', crashed.id]));
    final reviewBefore = h.store.read(e)!['review'];
    Future<Map<String, Object?>> reconcile({String? preview}) => call('reconcile_execution_evidence', {
      'execution_id': e.id,
      'apply': preview != null,
      'preview_identity': ?preview,
      'reconciliation_id': 'flow-closeout',
      'reason': 'Both open items are explained by retained evidence; record the rejected experiment.',
      if (preview != null) 'record_rejected_experiment': {'hypothesis_id': 'flow-offline-replay', 'candidate_disposition': 'isolated'},
    });
    final refused = await refusal(reconcile(preview: (await reconcile())['preview_identity'] as String));
    expect(refused, allOf(contains('${id(guard)}'), contains(crashed.id)));
    expect(h.store.read(e)!['review_disposition'], isNull);

    // Evidence: the guard failed exactly as before this work; the inspection crashed before its only write.
    final explainBase = {
      'execution_id': e.id,
      'kind': 'baseline_unchanged',
      'target': {'event_id': id(guard), 'step': 'guard_output'},
      'baseline': {'path': '.runs/baseline/guard_output.txt', 'exit_path': '.runs/baseline/guard_exit.txt'},
      'reason': 'The guard output equals its report from before this work, with that report\'s own exit status.',
    };
    final basePreview = await call('explain_evidence', explainBase);
    expect((basePreview['facts'] as Map)['baseline_exit_path'], '.runs/baseline/guard_exit.txt');
    await call('explain_evidence', {...explainBase, 'apply': true});
    await call('explain_evidence', {
      'execution_id': e.id,
      'kind': 'exploratory_superseded',
      'target': {'event_id': crashed.id},
      'supporting_event_ids': [id(tests)],
      'supporting_artifacts': [
        {'path': '.runs/exp/result.json'},
      ],
      'reason': 'The inspection crashed on a missing key at line 2, before its write; the replay result consumed the same cases.',
      'apply': true,
    });

    // Reconciliation records the disposition; the experiment is closed; nothing about the review changes.
    final preview = await reconcile();
    final applied = await reconcile(preview: preview['preview_identity'] as String);
    expect(applied['disposition'], 'valid_rejected_experiment');
    expect(blockers(e), isEmpty);
    await call('record_owner_report', {
      'execution_id': e.id,
      'summary': 'The offline replay ran validly and the candidate failed its gate; it stays isolated.',
      'next_action': 'experiment_closed',
      'next_action_reason': 'The rejected experiment is verified and dispositioned; close the bounded experiment.',
      'expected_review_at': '${(reviewBefore as Map)['at']}',
    });
    expect(h.automation.postReviewStatus('demo')['state'], 'experiment_closed');
    expect(h.store.read(e)!['review'], reviewBefore);

    // Promotion: the next queued request is now first in line and eligible; it is proposed and runs.
    expect(nextForReviewer()['queue_id'], b['queue_id']);
    expect(nextForReviewer()['eligible'], isTrue, reason: '${nextForReviewer()['reason']}');
    // After a rejected experiment the next work must name a different hypothesis.
    final next = await launchQueued(b, e, extra: {'hypothesis_id': 'flow-next-selection-idea', 'objective': 'Research the next selection idea offline.'});
    expect(next.followsExecutionId, e.id);
    expect(next.state, ExecutionState.completed);
    final queue = h.automation.read('demo')['queue'] as List;
    expect([for (final q in queue.cast<Map>()) q['state']], everyElement(isNot('waiting')));
    expect(RequestQueue.linkVerified(h.automation.read('demo'), (queue.cast<Map>().firstWhere((q) => q['queue_id'] == b['queue_id'])).cast()), isTrue);
  });

  test('a guard run with no reported status blocks until a verification follow-up binds its unchanged baseline failure', timeout: const Timeout(Duration(minutes: 3)), () async {
    final root = await h.run('Root work.');
    await h.completion(root);
    await review(root, accepted: true);
    final lost = (command: 'dart run tool/check_guard.dart > /tmp/guard_flow.txt 2>&1; echo done', output: 'done', error: false, effect: ':');
    final experiment = script('blocked', [sizesEcho, lost]);
    final request = h.automation.requests.enqueue('demo', title: 'Offline replay', text: 'Replay the candidate offline. MODE=script FILE=$experiment', requestId: 'req-flow-c', caller: owner);
    final e = await launchQueued(request, root);
    final unknown = await check(e, (c) => '${c['command']}'.contains('echo done'));
    expect(unknown['status'], 'unknown', reason: 'no command reported the guard\'s status');
    await review(e, accepted: false);
    final reviewBefore = h.store.read(e)!['review'];
    Future<Map<String, Object?>> dispose() => call('record_owner_report', {
      'execution_id': e.id,
      'summary': 'The offline replay ran validly and the candidate failed its gate; it stays isolated.',
      'engineering_outcome': 'valid_rejected_experiment',
      'hypothesis_id': 'flow-offline-replay',
      'candidate_disposition': 'isolated',
      'expected_review_at': '${(reviewBefore as Map)['at']}',
    });
    expect(await refusal(dispose()), contains(id(unknown)));
    expect(h.store.read(e)!['review_disposition'], isNull);

    // The follow-up re-runs the guard in plain form (no redirect, no echo); it fails exactly as its baseline.
    final plan = await call('request_evidence_followup', {'execution_id': e.id, 'followup_id': 'flow-guard-v1', 'items': [id(unknown)]});
    expect((plan['items'] as List).cast<Map>().single['rerun'], ['dart run tool/check_guard.dart']);
    final now = DateTime.now().toUtc().toIso8601String();
    File('${h.tp.root.path}/fake_followup_flow-guard-v1.jsonl').writeAsStringSync('${[
      {'type': 'system', 'subtype': 'init', 'session_id': 's-f', 'model': 'm', 'permissionMode': 'auto'},
      {'type': 'assistant', 'timestamp': now, 'message': {'content': [{'type': 'tool_use', 'id': 'f0', 'name': 'Bash', 'input': {'command': 'dart run tool/check_guard.dart'}}]}},
      {'type': 'user', 'timestamp': now, 'message': {'content': [{'type': 'tool_result', 'tool_use_id': 'f0', 'content': 'Exit code 1\n$guardOutput', 'is_error': true}]}},
      {'type': 'result', 'subtype': 'success', 'is_error': false, 'result': 'Done.', 'session_id': 's-f', 'num_turns': 2},
    ].map(jsonEncode).join('\n')}\n');
    final launched = await call('request_evidence_followup', {'execution_id': e.id, 'followup_id': 'flow-guard-v1', 'apply': true, 'shown_to_user': true});
    final run = await finished('${launched['verification_execution_id']}');
    final rerun = await check(run, (c) => c['command'] == 'dart run tool/check_guard.dart');
    expect(rerun['status'], 'failed');
    // Without an explanation in the verification run its failure binds nothing.
    Future<Map<String, Object?>> reconcile({String? preview}) => call('reconcile_execution_evidence', {
      'execution_id': e.id,
      'apply': preview != null,
      'preview_identity': ?preview,
      'reconciliation_id': 'flow-guard-binding',
      'reason': 'Bind the verification run\'s plain guard re-run to the guard run that reported no status.',
    });
    final unbound = (await reconcile())['successor_bindings'] as List;
    expect((unbound.cast<Map>().single)['verified'], isFalse);
    expect('${unbound.cast<Map>().single['problems']}', contains('explained unchanged baseline failure'));
    await call('explain_evidence', {
      'execution_id': run.id,
      'kind': 'baseline_findings_unchanged',
      'target': {'event_id': id(rerun)},
      'baseline': {'path': '.runs/baseline/guard_output.txt'},
      'reason': 'The guard reports line for line the findings of its report from before this work.',
      'apply': true,
    });
    expect(((await check(run, (c) => c['command'] == 'dart run tool/check_guard.dart'))['resolution'] as Map)['classification'], 'known_baseline');
    await review(run, accepted: true, note: 'The plain guard re-run fails exactly as its baseline; nothing changed.');
    final preview = await reconcile();
    final binding = (preview['successor_bindings'] as List).cast<Map>().single;
    expect(binding['verified'], isTrue, reason: '$binding');
    expect(((binding['facts'] as Map)['replacements'] as List).cast<Map>().single['status'], 'known_baseline');
    await reconcile(preview: preview['preview_identity'] as String);
    final resolved = await check(e, (c) => '${c['command']}'.contains('echo done'));
    expect(resolved['status'], 'unknown', reason: 'the raw history is unchanged');
    expect((resolved['resolution'] as Map)['classification'], 'known_baseline', reason: 'never counted as passed');
    await dispose();
    expect((h.store.read(e)!['review_disposition'] as Map)['outcome'], 'valid_rejected_experiment');
    expect(h.store.read(e)!['review'], reviewBefore);
  });
}
