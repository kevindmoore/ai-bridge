import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/execution/milestone_identity.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_review.dart';

/// One Bridge, any number of configured projects: the registry is data,
/// every project-aware tool resolves its project dynamically and rejects
/// anything that crosses a project boundary, and automation and execution
/// controls act on exactly one project / one execution.
void main() {
  late Harness h;
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Matcher refusedWith(String text) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(text)),
  );

  Future<String> launch(
    String text, {
    String project = 'demo',
    Map<String, Object?> extra = const {},
  }) async {
    final out = await h.call('run_claude_task', {
      'project': project,
      'assignment': '$text (routine test assignment)',
      ...extra,
    });
    return out.structured['execution_id'] as String;
  }

  Future<Execution> running(String id) async {
    for (var i = 0; i < 200; i++) {
      final e = h.manager.get(id)!;
      if (e.state == ExecutionState.running && e.pid != null) return e;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    throw StateError('$id never started');
  }

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  Object? tokenOf(Map<String, Object?> p) =>
      (p['review_coordination'] as Map?)?['review_token'];

  Future<Map<String, Object?>> pending(String project) => h.tool(
    'get_pending_handoff',
    {'project': project, 'source': 'mcp_event'},
  );

  /// A config over disposable fixture repositories (never a live project).
  Map<String, Object?> configJson(
    TestProject base,
    List<Map<String, Object?>> projects, {
    Map<String, Object?> extra = const {},
  }) => {
    'port': 0,
    'state_dir': base.stateDir,
    'auth': {'mode': 'oauth'},
    'claude': {'executable': fakeClaudePath},
    'projects': projects,
    ...extra,
  };

  group('registry', () {
    setUp(() async => h = await Harness.create());

    test('1. several configured projects load with their own settings', () {
      final json = configJson(h.tp, [
        {
          'id': 'alpha',
          'name': 'Alpha',
          'path': h.tp.projectDir,
          'branch': 'main',
          'claude': {'model': 'sonnet', 'effort': 'medium'},
          'initial_automation_state': 'stopped',
        },
        {
          'id': 'beta',
          'path': h.tp2.projectDir,
          'allowed_branches': ['rel/*'],
        },
      ]);
      final c = BridgeConfig.fromJson(json);
      expect(c.projects.map((p) => p.id), ['alpha', 'beta']);
      final a = c.project('alpha')!;
      expect(a.name, 'Alpha');
      expect(a.branch, 'main');
      expect(a.claude.model, 'sonnet');
      expect(a.claude.effort, 'medium');
      expect(a.initialAutomationState, 'stopped');
      expect(c.project('beta')!.name, 'beta');
      expect(c.project('beta')!.claude.model, isNull);
      expect(c.project('gamma'), isNull);
      // The running bridge exposes every project through one overview.
      expect(h.monitor.overview()['projects'], hasLength(2));
    });

    test('2. a third project is added by configuration alone and runs an '
        'end-to-end task in its own disposable repository', () async {
      final tp3 = TestProject.create();
      addTearDown(tp3.dispose);
      final path = '${tp3.root.path}/bridge.json';
      File(path).writeAsStringSync(
        jsonEncode(
          configJson(h.tp, [
            {'id': 'demo', 'path': h.tp.projectDir},
            {'id': 'third-app', 'name': 'Third', 'path': tp3.projectDir},
          ]),
        ),
      );
      final config = BridgeConfig.load(path);
      final m = ExecutionManager(
        config,
        pollInterval: const Duration(milliseconds: 100),
      );
      await m.init();
      addTearDown(() async {
        await m.stopAll();
        m.dispose();
      });
      final e = m.start('third-app', 'Edit it. MODE=edit', allowRepeat: true);
      await m.waitFor(e.id, const Duration(seconds: 30));
      final done = m.get(e.id)!;
      expect(done.projectId, 'third-app');
      expect(done.state, ExecutionState.completed);
      expect(
        File('${tp3.projectDir}/lib.txt').readAsStringSync(),
        isNot('original\n'),
        reason: 'the task ran in the third project\'s worktree',
      );
      expect(
        File('${h.tp.projectDir}/lib.txt').readAsStringSync(),
        'original\n',
      );
    });

    test('3. missing or invalid project configuration is refused', () {
      Matcher bad(String why) => throwsA(
        isA<ConfigException>().having(
          (e) => e.message,
          'message',
          contains(why),
        ),
      );
      BridgeConfig load(
        List<Map<String, Object?>> ps, {
        Map<String, Object?> extra = const {},
      }) => BridgeConfig.fromJson(configJson(h.tp, ps, extra: extra));
      final ok = {'id': 'a', 'path': h.tp.projectDir};
      expect(() => load([]), bad('at least one project'));
      expect(
        () => load([
          {'id': 'a'},
        ]),
        bad('needs a path'),
      );
      expect(
        () => load([
          {'id': '../x', 'path': h.tp.projectDir},
        ]),
        bad('must match'),
      );
      expect(
        () => load([
          {'id': 'A B', 'path': h.tp.projectDir},
        ]),
        bad('must match'),
      );
      expect(
        () => load([
          {'id': 'a', 'path': 'relative/dir'},
        ]),
        bad('absolute'),
      );
      expect(
        () => load([
          {'id': 'a', 'path': '${h.tp.root.path}/nope'},
        ]),
        bad('does not exist'),
      );
      expect(() => load([ok, ok]), bad('Duplicate project id'));
      expect(
        () => load([
          ok,
          {'id': 'b', 'path': h.tp.projectDir},
        ]),
        bad('share a worktree'),
      );
      expect(
        () => load(
          [
              ok,
              {'id': 'b', 'path': '${h.tp.projectDir}/sub'},
            ]
            ..removeLast()
            ..add({
              'id': 'b',
              'path': (Directory('${h.tp.projectDir}/sub')..createSync()).path,
            }),
        ),
        bad('share a worktree'),
        reason: 'a nested worktree is the same worktree',
      );
      expect(
        () => load([
          {...ok, 'initial_automation_state': 'dead'},
        ]),
        bad('initial_automation_state'),
      );
      expect(
        () => load([
          {
            ...ok,
            'claude': {'effort': 'ludicrous'},
          },
        ]),
        bad('effort'),
      );
      expect(
        () => load([
          {...ok, 'branch': ' '},
        ]),
        bad('branch'),
      );
      expect(
        () => load([
          {...ok, 'legacy_milestone_pattern': '(['},
        ]),
        bad('legacy_milestone_pattern'),
      );
      expect(
        () => load([
          {...ok, 'legacy_milestone_pattern': r'cycle \d+'},
        ]),
        bad('capture group'),
      );
      expect(
        () => BridgeConfig.fromJson({
          ...configJson(h.tp, []),
          'projects': ['not an object'],
        }),
        bad('must be an object'),
      );
    });

    test('3b. project paths cannot escape the workspace (traversal or '
        'symlink)', () {
      final ws = Directory('${h.tp.root.path}/ws')..createSync();
      final inside = Directory('${ws.path}/inside')..createSync();
      final outside = Directory('${h.tp.root.path}/outside')..createSync();
      Link('${ws.path}/sneaky').createSync(outside.path);
      Map<String, Object?> cfg(String path) => configJson(
        h.tp,
        [
          {'id': 'a', 'path': path},
        ],
        extra: {'workspace_root': ws.path},
      );
      expect(BridgeConfig.fromJson(cfg(inside.path)).projects, hasLength(1));
      for (final p in [
        '${ws.path}/sneaky',
        '${ws.path}/../outside',
        outside.path,
      ]) {
        expect(
          () => BridgeConfig.fromJson(cfg(p)),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'm',
              contains('outside workspace_root'),
            ),
          ),
          reason: p,
        );
      }
    });

    test('4. a wrong branch is refused before anything runs, and a hold '
        'cannot outlive the branch policy', () async {
      await h.shutdown();
      h.dispose();
      h = await Harness.create(demoExtra: {'branch': 'v4/implementation'});
      await expectLater(
        () => h.call('run_claude_task', {
          'assignment': 'x (routine test assignment)',
          'project': 'demo',
        }),
        refusedWith('is on branch "main"'),
      );
      expect(h.manager.recent('demo'), isEmpty, reason: 'nothing was created');
      // The other project has no policy and is unaffected.
      expect(
        (await finish(await launch('ok', project: 'other'))).state,
        ExecutionState.completed,
      );
      // On the expected branch, the task runs.
      Process.runSync('git', [
        'checkout',
        '-q',
        '-b',
        'v4/implementation',
      ], workingDirectory: h.tp.projectDir);
      expect(
        (await finish(await launch('ok now'))).state,
        ExecutionState.completed,
      );
      // Wildcard policies and detached HEAD.
      final p = BridgeConfig.fromJson(
        configJson(h.tp, [
          {
            'id': 'a',
            'path': h.tp.projectDir,
            'allowed_branches': ['v4/*'],
          },
        ]),
      ).project('a')!;
      expect(p.branchViolation('v4/implementation'), isNull);
      expect(p.branchViolation('main'), contains('allows only'));
      expect(p.branchViolation('HEAD'), isNotNull);
    });
  });

  group('isolation', () {
    setUp(() async => h = await Harness.create());

    test('5. one project stopped while another keeps running', () async {
      await h.automation.stop('demo', by: 'test');
      await expectLater(
        () => h.call('run_claude_task', {
          'assignment': 'blocked',
          'project': 'demo',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.manager.recent('demo'), isEmpty);
      final o = await finish(await launch('still runs', project: 'other'));
      expect(o.state, ExecutionState.completed);
      expect(h.automation.stateOf('other'), 'enabled');
      expect(h.automation.stateOf('demo'), 'stopped');
    });

    test('6. Stop Automation with an active execution never cancels it, '
        'and touches no other project', () async {
      final d = await running(await launch('long. MODE=sleep please.'));
      final o = await running(
        await launch('other long. MODE=sleep please.', project: 'other'),
      );
      final r = await h.automation.stop('demo', by: 'test');
      expect(r['state'], 'stopped');
      expect(r['active_execution'], d.id);
      expect(h.manager.get(d.id)!.cancelRequested, isFalse);
      expect(h.manager.get(d.id)!.state, ExecutionState.running);
      expect(h.automation.stateOf('other'), 'enabled');
      expect(h.manager.get(o.id)!.state, ExecutionState.running);
    });

    test('7. Stop Execution cancels exactly one execution and leaves '
        'automation (and other projects) alone', () async {
      final d = await running(await launch('long. MODE=sleep please.'));
      final o = await running(
        await launch('other long. MODE=sleep please.', project: 'other'),
      );
      // A client naming the wrong project cannot cancel it.
      await expectLater(
        () => h.call('stop_claude_task', {
          'execution_id': o.id,
          'project': 'demo',
        }),
        refusedWith('belongs to project "other"'),
      );
      await expectLater(
        () => h.automation.cancelExecution(o.id, by: 't', projectId: 'demo'),
        refusedWith('Nothing was cancelled'),
      );
      expect(h.manager.get(o.id)!.state, ExecutionState.running);
      await h.call('stop_claude_task', {
        'execution_id': d.id,
        'project': 'demo',
      });
      await h.manager.waitFor(d.id, const Duration(seconds: 30));
      expect(h.manager.get(d.id)!.state, ExecutionState.cancelled);
      expect(h.manager.get(d.id)!.cancellation, isNotNull);
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(h.manager.get(o.id)!.state, ExecutionState.running);
      expect(h.manager.get(o.id)!.cancellation, isNull);
    });

    test('8-9. review ownership is per project, and a review token or '
        'event from one project is rejected for another', () async {
      final d = await finish(await launch('demo work'));
      final o = await finish(await launch('other work', project: 'other'));
      final dp = await pending('demo');
      final op = await pending('other');
      expect(
        dp['execution_id'] ?? (dp['execution'] as Map?)?['id'] ?? d.id,
        d.id,
      );
      expect(tokenOf(dp), isNotNull);
      expect(tokenOf(op), isNotNull);
      // demo's token and execution, presented as the other project's.
      await expectLater(
        () => h.call('set_review_status', {
          'project': 'other',
          'execution_id': d.id,
          'status': 'reviewed',
          'acceptance_met': true,
          'review_token': tokenOf(dp),
        }),
        refusedWith('belongs to project "demo"'),
      );
      await expectLater(
        () => h.call('set_review_status', {
          'project': 'demo',
          'execution_id': o.id,
          'status': 'reviewed',
          'acceptance_met': true,
          'review_token': tokenOf(op),
        }),
        refusedWith('belongs to project "other"'),
      );
      expect(
        h.store.read(d)!['review'],
        isNot(containsPair('status', 'reviewed')),
      );
      expect(
        h.store.read(o)!['review'],
        isNot(containsPair('status', 'reviewed')),
      );
      // Each project's own review, with its own token, succeeds.
      await h.call('set_review_status', {
        'project': 'demo',
        'execution_id': d.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': tokenOf(dp),
      });
      expect((h.store.read(d)!['review'] as Map)['status'], 'reviewed');
      expect(
        (h.store.read(o)!['review'] as Map?)?['status'],
        isNot('reviewed'),
      );
    });

    test('10. an owner decision belongs to its project; another project '
        'cannot resolve or reuse it', () async {
      final e = await finish(await launch('needs a decision'));
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': 'Choose the next experiment.',
      });
      final id = h.decisions.open('demo').single['id'] as String;
      expect(h.decisions.open('other'), isEmpty);
      await expectLater(
        () => h.call('resolve_user_decision', {
          'project': 'other',
          'decision_id': id,
          'user_request': 'I choose option one for this decision.',
          'decision': 'Option one',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.decisions.open('demo').single['state'], 'pending');
    });

    test('11-12. completion events carry their project, route by it, and a '
        'duplicate delivery is recognized', () async {
      final d = await finish(await launch('demo event'));
      final o = await finish(await launch('other event', project: 'other'));
      final de = await h.tool('get_completion_event', {
        'project': 'demo',
        'event_id': eventIdFor(d.id),
      });
      final oe = await h.tool('get_completion_event', {
        'project': 'other',
        'event_id': eventIdFor(o.id),
      });
      expect((de['execution'] as Map)['project'], 'demo');
      expect((oe['execution'] as Map)['project'], 'other');
      expect((de['event'] as Map)['duplicate'], isFalse);
      final again = await h.tool('get_completion_event', {
        'project': 'demo',
        'event_id': eventIdFor(d.id),
      });
      expect((again['event'] as Map)['duplicate'], isTrue);
      // Subscriptions and routing are by project id.
      await expectLater(
        () => h.call('get_completion_event', {
          'event_id': eventIdFor(d.id),
          'project': 'other',
        }),
        refusedWith('belongs to project "demo"'),
      );
      // Enqueueing the same completion again is the same event record.
      final first = jsonEncode(h.events.read(eventIdFor(d.id)));
      h.events.enqueue(d);
      h.events.enqueue(d);
      expect(jsonEncode(h.events.read(eventIdFor(d.id))), first);
    });

    test('13. a successor is created once, and only inside its own '
        'project', () async {
      final d = await finish(await launch('first'));
      await h.call('set_review_status', {
        'execution_id': d.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'other',
          'assignment': 'wrong project (routine test assignment)',
          'follows_execution_id': d.id,
        }),
        refusedWith('belongs to project "demo"'),
      );
      final plan = await h.tool('propose_next_assignment', {
        'assignment': 'second (routine test assignment)',
        'objective': 'Test objective',
        'acceptance_criteria': 'Test acceptance criteria',
        'follows_execution_id': d.id,
      });
      final approved = await h.tools.call(
        'submit_assignment_decision',
        {
          'project': 'demo',
          'proposal_id': plan['proposal_id'],
          'outcome': 'approve',
          'user_request': 'I approve this exact next project assignment.',
        },
        caller: const {'channel': 'local_cli'},
      );
      final s = approved.structured['execution_id'] as String;
      await finish(s);
      expect(
        () => launch(
          'third (duplicate successor)',
          extra: {'follows_execution_id': d.id},
        ),
        refusedWith('already started'),
      );
      expect(h.manager.recent('other'), isEmpty);
    });

    test('14. concurrent executions stay in their own worktree, one per '
        'worktree', () async {
      final d = await running(
        await launch('MODE=edit and sleep MODE=sleep please.'),
      );
      final o = await running(
        await launch('MODE=sleep please.', project: 'other'),
      );
      expect(d.projectId, 'demo');
      expect(o.projectId, 'other');
      expect(h.manager.activeFor('demo')!.id, d.id);
      expect(h.manager.activeFor('other')!.id, o.id);
      // A second task in the same worktree is refused.
      expect(
        () => launch('conflict', project: 'demo'),
        refusedWith('already has an active execution'),
      );
      // Results never cross: each project lists only its own executions.
      expect(h.manager.recent('demo').map((e) => e.id), [d.id]);
      expect(h.manager.recent('other').map((e) => e.id), [o.id]);
      await expectLater(
        () => h.call('get_task_result', {
          'project': 'demo',
          'execution_id': o.id,
        }),
        refusedWith('belongs to project "other"'),
      );
      expect(
        File('${h.tp2.projectDir}/lib.txt').readAsStringSync(),
        'original\n',
      );
    });

    test('15. restart recovers each project\'s own state', () async {
      await h.automation.stop('demo', by: 'test');
      final o = await finish(await launch('before restart', project: 'other'));
      await h.restart();
      expect(h.automation.stateOf('demo'), 'stopped');
      expect(h.automation.stateOf('other'), 'enabled');
      expect(h.manager.get(o.id)!.projectId, 'other');
      expect(h.manager.recent('demo'), isEmpty);
      expect(h.store.read(h.manager.get(o.id)!), isNotNull);
    });

    test('unknown or ambiguous projects fail safely', () async {
      await expectLater(
        () => h.call('get_project_status', {'project': 'nope'}),
        throwsA(isA<ToolError>()),
      );
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'nope',
          'assignment': 'x (routine test assignment)',
        }),
        refusedWith('Unknown project "nope"'),
      );
      await expectLater(
        () => h.tools.call('run_claude_task', {
          'assignment': 'x (routine test assignment)',
        }),
        refusedWith('Specify "project"'),
        reason: 'two projects: never silently pick one',
      );
      await expectLater(
        () => h.call('stop_automation', {'project': '../../etc'}),
        throwsA(isA<ToolError>()),
      );
      expect(
        Directory('${h.config.stateDir}/automation/../../etc').existsSync(),
        isFalse,
      );
      expect(h.automation.read('../x')['state'], 'stopped');
    });
  });

  group('migration and display', () {
    test('16. legacy history is preserved when a project is added; the '
        'new project starts stopped with nothing run', () async {
      h = await Harness.create();
      final tpA = TestProject.create();
      final tpB = TestProject.create();
      addTearDown(tpA.dispose);
      addTearDown(tpB.dispose);
      Map<String, Object?> v3() => {
        'id': 'legacy-v3',
        'path': tpA.projectDir,
        'milestone_noun': 'Cycle',
        'legacy_milestone_pattern': r'\bcycle\s+#?(\d{1,4})\b',
      };
      // Before: one project with history, a cancelled prompt and a stop.
      var config = BridgeConfig.fromJson(configJson(tpA, [v3()]));
      var m = ExecutionManager(
        config,
        pollInterval: const Duration(milliseconds: 100),
      );
      await m.init();
      final e = m.start(
        'legacy-v3',
        'Old work. MODE=edit',
        objective: 'Cycle 78: native embedding',
        allowRepeat: true,
      );
      await m.waitFor(e.id, const Duration(seconds: 30));
      var a = AutomationControl(m);
      m.launchGate = a.blocker;
      await a.stop('legacy-v3', by: 'owner', reason: 'pause for migration');
      final before = File('${e.dir}/meta.json').readAsStringSync();
      a.dispose();
      m.dispose();

      // After: V4 is registered purely in configuration, stopped.
      config = BridgeConfig.fromJson(
        configJson(tpA, [
          v3(),
          {
            'id': 'new-v4',
            'path': tpB.projectDir,
            'branch': 'main',
            'initial_automation_state': 'stopped',
            'claude': {'model': 'sonnet', 'effort': 'medium'},
          },
        ]),
      );
      m = ExecutionManager(
        config,
        pollInterval: const Duration(milliseconds: 100),
      );
      await m.init();
      a = AutomationControl(m);
      m.launchGate = a.blocker;
      addTearDown(() async {
        a.dispose();
        m.dispose();
      });
      expect(m.get(e.id)!.projectId, 'legacy-v3');
      expect(File('${e.dir}/meta.json').readAsStringSync(), before);
      expect(a.stateOf('legacy-v3'), 'stopped');
      expect(a.read('legacy-v3')['by'], 'owner');
      expect(a.stateOf('new-v4'), 'stopped');
      expect(m.recent('new-v4'), isEmpty, reason: 'nothing started');
      expect(m.activeFor('new-v4'), isNull);
      expect(
        () => m.start('new-v4', 'must not run', allowRepeat: true),
        throwsA(isA<ToolError>()),
      );
      // The legacy objective still yields its (unambiguous) cycle number.
      final p = config.project('legacy-v3')!;
      final id = MilestoneIdentity.of(
        m.get(e.id)!,
        m.get,
        noun: p.milestoneNoun,
        legacyPattern: p.legacyMilestonePattern,
      );
      expect(id.label, 'Cycle 78');
      expect(id.source, 'inferred_from_objective');
      // Resuming V4 is an explicit owner act and starts nothing by itself.
      await a.resume('new-v4', by: 'owner', userRequest: 'Enable V4 now.');
      expect(a.stateOf('new-v4'), 'enabled');
      expect(m.recent('new-v4'), isEmpty);
    });

    test('17. milestone display is generic: explicit names, configurable '
        'noun, no invented numbers', () async {
      h = await Harness.create(otherExtra: {'milestone_noun': 'Phase'});
      Execution mk(
        String id,
        String project, {
        int? n,
        String? name,
        String? objective,
      }) =>
          Execution(
              id: id,
              projectId: project,
              dir: h.tp.projectDir,
              createdAt: DateTime.now().toUtc(),
              promptSha256: id,
              promptChars: 1,
              sessionMode: 'continue',
            )
            ..milestoneNumber = n
            ..milestoneName = name
            ..objective = objective;
      MilestoneIdentity of(Execution e) {
        final p = h.config.project(e.projectId)!;
        return MilestoneIdentity.of(
          e,
          (_) => null,
          noun: p.milestoneNoun,
          legacyPattern: p.legacyMilestonePattern,
        );
      }

      expect(
        of(mk('a', 'other', n: 2, name: 'Reranking implementation')).label,
        'Phase 2',
      );
      expect(
        of(mk('b', 'demo', n: 2, name: 'Reranking implementation')).label,
        'Milestone 2',
      );
      final named = of(mk('c', 'demo', name: 'T2 — Cross-encoder benchmark'));
      expect(named.label, 'T2 — Cross-encoder benchmark');
      expect(named.number, isNull);
      // A legacy title with no metadata and no configured pattern is
      // never parsed: the execution id is the only honest label.
      final legacy = of(mk('exec_x', 'demo', objective: 'Cycle 79: something'));
      expect(legacy.number, isNull);
      expect(legacy.label, 'exec_x');
    });

    test('18. the Monitor lists every project and serves one reusable '
        'selector driven by data', () async {
      h = await Harness.create(
        demoExtra: {
          'branch': 'main',
          'claude': {'model': 'sonnet', 'effort': 'medium'},
        },
      );
      await h.automation.stop('other', by: 'test');
      h.monitor.automation = h.automation;
      final o = h.monitor.overview();
      final byId = {
        for (final p in (o['projects'] as List).cast<Map>()) p['id']: p,
      };
      expect(byId.keys, containsAll(['demo', 'other']));
      expect((byId['demo']!['config'] as Map)['branch'], 'main');
      expect((byId['demo']!['config'] as Map)['model'], 'sonnet');
      expect((byId['demo']!['config'] as Map)['effort'], 'medium');
      expect((byId['other']!['control'] as Map)['automation_state'], 'stopped');
      expect((byId['demo']!['control'] as Map)['automation_state'], 'enabled');
      // One app driven by data: no project is named in the Flutter Monitor.
      final sources = Directory('frontend/lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();
      expect(sources, isNotEmpty);
      for (final f in [...sources, File('frontend/web/index.html')]) {
        final src = f.readAsStringSync();
        expect(src, isNot(contains('acme-app')), reason: f.path);
        // A real home path, not the pattern the app uses to hide such paths.
        expect(src, isNot(contains(RegExp(r'/Users/[A-Za-z]'))), reason: f.path);
      }
    });
  });

  test('no personal paths or project names in shared source or the example '
      'configuration', () async {
    h = await Harness.create();
    final bad = RegExp(r'acme-app|acme_app|/Users/someone');
    final files = [
      for (final d in ['lib', 'web', 'bin'])
        ...Directory(d)
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => RegExp(r'\.(dart|js|html|css)$').hasMatch(f.path)),
      File('config/bridge.example.json'),
    ];
    final hits = <String>[];
    for (final f in files) {
      final text = f.readAsStringSync();
      if (bad.hasMatch(text)) hits.add(f.path);
    }
    expect(hits, isEmpty);
    expect(
      () => jsonDecode(File('config/bridge.example.json').readAsStringSync()),
      returnsNormally,
    );
  });
}
