import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/execution/branch_rule.dart';
import 'package:ai_bridge/src/review/stopping_points.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The project branch rule end to end (2026-11-24). Replays the acme-app case of that day: a queued request said
/// "work in a local branch", the executor created answer-selection-by-metadata, committed there and finished with the
/// checkout still on it, and the next queued request was reported as launched and running while the Bridge held it.
/// In this harness "demo" is configured like acme-app (simple governance, branch main); "other" has no branch
/// policy and behaves as before.
const owner = {'channel': 'monitor', 'authenticated': true, 'access': 'remote'};
const chat = {'authenticated': true, 'principal': 'chat-owner', 'oauth_client': 'test'};
const featureBranch = 'answer-selection-by-metadata';
const gitId = '-c user.email=t@example.com -c user.name=T';

void main() {
  late Harness h;
  late ContinuationReconciler reconciler;

  setUp(() async {
    h = await Harness.create(demoExtra: const {'governance': 'simple', 'branch': 'main'});
    h.manager.holdRecheck = const Duration(milliseconds: 200);
    h.autonomy.enable('demo', by: 'fixture owner');
    reconciler = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async => '${(await h.tools.call('run_agent_task', args, caller: chat)).structured['execution_id']}',
    );
  });

  tearDown(() async {
    reconciler.dispose();
    await h.shutdown();
    h.dispose();
  });

  /// An outbox with no subscriber: points are derived and committed, nothing is sent anywhere.
  McpEventOutbox outbox() => McpEventOutbox(
    h.config.stateDir,
    subscriptions: McpEventSubscriptions(h.config.stateDir, projectIds: () => ['demo', 'other']),
    lookup: h.manager.get,
    send: (url, headers, body) async => (status: 200, body: '', error: null),
  );

  String branchOf(String dir) =>
      '${Process.runSync('git', ['rev-parse', '--abbrev-ref', 'HEAD'], workingDirectory: dir).stdout}'.trim();
  String revOf(String dir, String ref) =>
      '${Process.runSync('git', ['rev-parse', ref], workingDirectory: dir).stdout}'.trim();

  /// A Bash script that prints a Claude Code stream and runs each call's [effect] in the project.
  String script(String name, List<({String command, String effect})> calls) {
    final b = StringBuffer('set -e\n');
    b.writeln("echo '${jsonEncode({'type': 'system', 'subtype': 'init', 'session_id': 'sess-$name', 'model': 'fake-model', 'permissionMode': 'auto'})}'");
    for (final (i, c) in calls.indexed) {
      b
        ..writeln("cat <<'USE$i'")
        ..writeln(jsonEncode({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'tool_use', 'id': '$name$i', 'name': 'Bash', 'input': {'command': c.command}},
            ],
          },
        }))
        ..writeln('USE$i')
        ..writeln(c.effect)
        ..writeln("cat <<'RESULT$i'")
        ..writeln(jsonEncode({
          'type': 'user',
          'message': {
            'content': [
              {'type': 'tool_result', 'tool_use_id': '$name$i', 'content': 'ok', 'is_error': false},
            ],
          },
        }))
        ..writeln('RESULT$i');
    }
    b.writeln("echo '${jsonEncode({'type': 'result', 'subtype': 'success', 'is_error': false, 'result': 'Done.', 'session_id': 'sess-$name', 'num_turns': calls.length + 1})}'");
    return (File('${h.tp.root.path}/$name.sh')..writeAsStringSync(b.toString())).path;
  }

  /// The 2026-11-24 executor: creates the feature branch, commits there and stays on it. With [dirtyShared] it also
  /// changes lib.txt in that commit and leaves an uncommitted edit of lib.txt, so switching back would touch it.
  String branchingExecutor(String name, {bool dirtyShared = false}) => script(name, [
    (command: 'git checkout -b $featureBranch', effect: 'git checkout -q -b $featureBranch'),
    (
      command: 'git commit -m "answer selection by metadata"',
      effect: [
        'echo feature > feature.txt',
        if (dirtyShared) 'echo branch-version > lib.txt',
        'git add -A',
        'git $gitId commit -qm "answer selection by metadata"',
        if (dirtyShared) 'echo uncommitted-edit >> lib.txt',
      ].join('\n'),
    ),
  ]);

  Future<Execution> launchRun(String prompt) async {
    final out = await h.tools.call('run_agent_task', {
      'project': 'demo',
      'assignment': prompt,
      'objective': 'Work in a local branch as the request says',
      'acceptance_criteria': 'The request is carried out and reviewed.',
      'shown_to_user': true,
    }, caller: chat);
    final id = '${out.structured['execution_id']}';
    await h.manager.waitFor(id, const Duration(seconds: 60));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  group('A. prevent: every executor is told the rule; the branch and HEAD are recorded at launch', () {
    test('the system prompt states the rule; the launch records branch and HEAD; other projects get no rule', () async {
      final e = await h.run('Routine work. MODE=greet');
      final args = File('${h.tp.root.path}/fake_args_${e.id}.txt').readAsStringSync();
      expect(args, contains('Work and commit on main. Do not create, switch to or leave a different branch.'));
      expect(e.launchGit?['branch'], 'main');
      expect(e.launchGit?['head'], revOf(h.tp.projectDir, 'HEAD'));
      expect(File(e.promptPath).readAsStringSync(), isNot(contains('Branch rule')), reason: 'the recorded assignment text is unchanged');

      final o = await h.run('Routine work elsewhere. MODE=greet', project: 'other');
      final otherArgs = File('${h.tp2.root.path}/fake_args_${o.id}.txt').readAsStringSync();
      expect(otherArgs, isNot(contains('Branch rule')), reason: 'a project without a branch policy behaves as before');
      expect(o.branchCheck, isNull);
    });

    test('a request that asks for a branch is flagged in the launch preview, and the rule still wins', () async {
      final p = h.config.project('demo')!;
      expect(requestAsksForBranch('Implement answer selection by metadata. Work in a local branch.'), isTrue);
      expect(requestAsksForBranch('git checkout -b topic and commit there'), isTrue);
      expect(requestAsksForBranch('Fix the retrieval ranking and run the focused tests.'), isFalse);
      final preview = branchRulePreview(p, 'Work in a local branch.')!;
      expect(preview['request_asks_for_branch'], isTrue);
      expect(preview['note'], contains('still told to work and commit on main'));
      expect(branchRulePreview(h.config.project('other')!, 'Work in a local branch.'), isNull);

      final check = await h.automation.proposeFromArguments(p, {
        'assignment': 'Implement answer selection by metadata. Work in a local branch. MODE=greet',
        'objective': 'Answer selection by metadata',
        'acceptance_criteria': 'Implemented and reviewed.',
      }, check: true);
      expect((check['branch_rule'] as Map)['request_asks_for_branch'], isTrue);
    });
  });

  group('B. enforce at the end of the run', () {
    test('replay 2026-11-24: the executor branched and committed; the Bridge returns the checkout to main and keeps the commit', () async {
      final e = await launchRun('Implement answer selection by metadata. Work in a local branch. MODE=script FILE=${branchingExecutor('branching')}');
      expect(branchOf(h.tp.projectDir), 'main', reason: 'never silently left on a branch the project does not allow');
      final check = e.branchCheck!;
      expect(check['state'], 'returned_to_allowed_branch');
      expect(check['run_branch'], featureBranch);
      expect(check['commits_since_launch'], 1);
      expect(revOf(h.tp.projectDir, featureBranch), check['run_commit'], reason: 'the run\'s commit stays on its branch');
      expect(File('${h.tp.projectDir}/feature.txt').existsSync(), isFalse, reason: 'main is as it was; the commit is on the branch');
      final result = await h.call('get_task_result', {'execution_id': e.id});
      expect(result.text, contains('Branch: The run ended on $featureBranch; the Bridge switched the checkout back to main.'));
    });

    test('switching back would touch an uncommitted file: not switched, reported "finished on wrong branch", nothing discarded', () async {
      final e = await launchRun('Work in a local branch. MODE=script FILE=${branchingExecutor('dirty', dirtyShared: true)}');
      expect(branchOf(h.tp.projectDir), featureBranch);
      expect(File('${h.tp.projectDir}/lib.txt').readAsStringSync(), contains('uncommitted-edit'), reason: 'never reset, stashed or discarded');
      final check = e.branchCheck!;
      expect(check['state'], 'finished_on_wrong_branch');
      expect(check['reason'], contains('lib.txt'));
      expect(check['action_command'], "git -C '${h.tp.projectDir}' switch main");
      final result = await h.call('get_task_result', {'execution_id': e.id});
      expect(result.text, contains('**Finished on wrong branch**: $featureBranch'));
      // The owner sees it while nothing is queued, too.
      final sp = StoppingPoints(automation: h.automation, outbox: outbox());
      final point = sp.derive('demo').firstWhere((x) => x['kind'] == 'finished_on_wrong_branch');
      expect(point['label'], 'Waiting for you: the last run finished on the wrong branch');
      expect(((point['next_action'] as Map)['control'] as Map)['command'], "git -C '${h.tp.projectDir}' switch main");
    });
  });

  group('C/D. held is visible, honest in every tool, notified, and starts by itself once fixed', () {
    test('replay: the next queued request is held, never "launched" or "running"; owner switches back; it starts by itself', () async {
      final first = await launchRun('Work in a local branch. MODE=script FILE=${branchingExecutor('dirty2', dirtyShared: true)}');
      expect(first.branchCheck!['state'], 'finished_on_wrong_branch');
      await h.call('set_review_status', {
        'execution_id': first.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'note': 'Independently verified the finalized evidence.',
      });
      h.automation.requests.enqueue('demo', title: 'Next owner request', text: 'Carry on with the next routine step. MODE=greet', requestId: 'req-next-1', caller: owner);
      final notices = <String>[];
      final sp = StoppingPoints(
        automation: h.automation,
        outbox: outbox(),
        desktop: (title, message) async {
          notices.add('$title|$message');
          return null;
        },
      );

      final pass = await reconciler.reconcile('demo', trigger: 'test');
      final queued = pass['queue_start'] as Map? ?? (pass['last'] as Map?)?['queue_start'] as Map?;
      final held = h.manager.activeFor('demo')!;
      expect(held.heldReason, contains('is on branch "$featureBranch"'));
      expect(held.startedAt, isNull);
      if (queued != null) {
        expect(queued['outcome'], 'held');
        expect((queued['launched'] as Map)['state'], 'held');
      }

      // One state, one place for the reason, in all three tools.
      final listing = (await h.call('list_queued_requests', {})).structured;
      final status = (await h.call('get_automation_status', {})).structured;
      final running = listing['running'] as Map;
      final active = status['active_execution'] as Map;
      expect(running['state'], 'held');
      expect(active['state'], 'held');
      expect(running['held_reason'], held.heldReason);
      expect(active['held_reason'], held.heldReason);
      expect((running['run_status'] as Map)['state'], 'held');
      expect((active['run_status'] as Map)['next_actor'], 'owner');
      expect((active['run_status'] as Map)['action_command'], "git -C '${h.tp.projectDir}' switch main");
      expect((status['planned_assignment'] as Map)['assignment_state'], 'held');
      expect(((status['control'] as Map)['current_execution'] as Map)['run_status'], isA<Map>());
      final fullListing = (await h.call('list_queued_requests', {'full': true})).structured;
      final startedRows = (fullListing['started'] as List).cast<Map>();
      expect(startedRows.single['status'], 'held');
      expect(jsonEncode([running, active]), isNot(contains('"state":"running"')));
      expect(jsonEncode([running, active]), isNot(contains('"state":"launched"')));
      final progress = await h.call('get_task_result', {'execution_id': held.id});
      expect(progress.text, contains('HELD (not started)'));
      expect(progress.text, isNot(contains('Still running')));
      expect((progress.structured['run_status'] as Map)['state'], 'held');

      // Waiting for you, with the action, and a notification sent once.
      final point = sp.derive('demo').firstWhere((x) => x['kind'] == 'execution_held');
      expect(point['label'], startsWith('Waiting for you'));
      expect((point['next_action'] as Map)['action'], contains("Command: git -C '${h.tp.projectDir}' switch main"));
      await sp.reconcile('demo');
      await sp.reconcile('demo');
      expect(notices, hasLength(1));
      expect(notices.single, startsWith('Waiting for you: a run is held and has not started|Not started: Project "demo" is on branch'));

      // The owner fixes the cause (keeps their edit by committing it on the branch, then switches back).
      h.tp.git(['commit', '-qam', 'owner keeps the edit']);
      h.tp.git(['switch', '-q', 'main']);
      await h.manager.waitFor(held.id, const Duration(seconds: 60));
      final done = h.manager.get(held.id)!;
      expect(done.startedAt, isNotNull, reason: 'started by itself, without Resume');
      expect(done.state, ExecutionState.completed);
      expect(done.launchGit?['branch'], 'main');
      expect(h.automation.read('demo')['state'], isNot('paused'));
      expect(sp.derive('demo').where((x) => x['kind'] == 'execution_held'), isEmpty);
    });

    test('a proposal recorded while the checkout was off the rule records the allowed branch, never the feature branch', () async {
      h.tp.git(['checkout', '-q', '-b', featureBranch]);
      final p = h.config.project('demo')!;
      final d = await h.automation.proposeFromArguments(p, {
        'assignment': 'Routine follow-up work. MODE=greet',
        'objective': 'Routine follow-up work',
        'acceptance_criteria': 'Done and reviewed.',
        'starts_automatically': false,
      });
      expect(d['branch'], 'main');
    });

    test('runStatusOf states: queued, held (with who acts), running, done', () {
      final p = h.config.project('demo')!;
      Execution e(ExecutionState s, [String? held]) => Execution(
        id: 'exec_x',
        projectId: 'demo',
        dir: h.tp.root.path,
        createdAt: DateTime.now().toUtc(),
        promptSha256: 'x',
        promptChars: 1,
        sessionMode: 'new',
        state: s,
      )..heldReason = held;
      expect(runStatusOf(e(ExecutionState.queued), p)['state'], 'queued');
      expect(runStatusOf(e(ExecutionState.running), p)['state'], 'running');
      expect(runStatusOf(e(ExecutionState.finalizing), p)['state'], 'running');
      expect(runStatusOf(e(ExecutionState.completed), p)['state'], 'done');
      final paused = runStatusOf(e(ExecutionState.queued, 'Not started: Automation for demo is PAUSED (x, y).'), p);
      expect(paused['state'], 'held');
      expect(paused['starts_by_itself'], isFalse, reason: 'Pause stays the owner\'s decision: Resume is still required');
      final other = runStatusOf(e(ExecutionState.queued, 'Not started: something else.'), p);
      expect(other['next_actor'], 'owner');
      expect(other['starts_by_itself'], isTrue);
    });
  });
}
