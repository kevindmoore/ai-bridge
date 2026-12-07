import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/projects/assignment_target.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store;
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: legacyMonitorWebRoot,
      port: () => server.port,
      allowStop: true,
      allowLaunch: true,
      launch: (project, args) async => (await h.tools.runOwnerTask({
        'project': project,
        ...args,
      })).structured,
    );
    await server.start();
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.close();
    await h.shutdown();
    h.dispose();
  });

  Future<(int, Map)> post(
    String path,
    Map body, {
    String action = 'launch',
    String? origin,
  }) async {
    final req = await client.postUrl(
      Uri.parse('http://127.0.0.1:${server.port}/monitor/api/$path'),
    );
    req.headers.set('X-Bridge-Monitor-Action', action);
    req.headers.contentType = ContentType.json;
    if (origin != null) req.headers.set('Origin', origin);
    req.write(jsonEncode(body));
    final response = await req.close();
    return (
      response.statusCode,
      jsonDecode(await response.transform(utf8.decoder).join()) as Map,
    );
  }

  Map<String, Object?> task(
    String project, {
    String? assignment,
    String? follows,
  }) => {
    'confirm': project,
    'confirm_workspace': h.config.project(project)!.path,
    'confirm_branch': 'main',
    'confirm_relationship': follows == null ? 'new' : 'correction:$follows',
    'assignment':
        assignment ??
        'Implement and test a disposable routine fixture. MODE=edit',
    'objective': 'Verify project identity',
    'acceptance_criteria':
        'Only the selected disposable worktree changes and tests pass.',
    'follows_execution_id': ?follows,
    if (follows != null) 'continuation_kind': 'correction',
    if (follows != null)
      'correction_reason':
          'The independently verified fixture boundary needs correction and retesting.',
  };

  test(
    'missing worktree acknowledgement, wrong identity and stale branch launch nothing',
    () async {
      final missing = task('demo')..remove('confirm_workspace');
      expect((await post('projects/demo/tasks', missing)).$1, 409);
      expect(
        (await post(
          'projects/demo/tasks',
          task('demo')..['confirm_workspace'] = h.config.project('other')!.path,
        )).$1,
        409,
      );
      expect(
        (await post(
          'projects/demo/tasks',
          task('demo')..['confirm_relationship'] = 'next:foreign',
        )).$1,
        409,
      );
      expect(
        (await post(
          'projects/demo/tasks',
          task('demo')..['confirm_branch'] = 'other-branch',
        )).$1,
        409,
      );
      expect(h.manager.recent(null), isEmpty);
    },
  );

  test(
    'Bridge assignment submitted to V4 fixture is refused by explicit repository metadata',
    () async {
      // demo plays Bridge; other plays V4. No production project is used.
      final assignment =
          '# Bridge engineering\n## Repository and worktree\nPrimary Bridge repository:\n`${h.tp.projectDir}`\n## Objective\nImprove the Bridge fixture and test it.';
      final result = await post(
        'projects/other/tasks',
        task('other', assignment: assignment),
      );
      expect(result.$1, 409);
      expect(result.$2['error'], contains('Assignment target metadata'));
      expect(result.$2['error'], contains(h.tp.projectDir));
      expect(result.$2['error'], contains(h.config.project('other')!.path));
      expect(h.manager.recent(null), isEmpty);
      await expectLater(
        h.tools.runOwnerTask({
          'project': 'other',
          'assignment': assignment,
          'objective': 'Wrong target fixture',
          'acceptance_criteria': 'No project may execute.',
        }),
        throwsA(
          isA<ToolError>().having(
            (e) => e.message,
            'message',
            contains('Assignment target metadata'),
          ),
        ),
      );
      expect(
        () => h.automation.propose(
          'other',
          assignment: assignment,
          objective: 'Wrong target fixture',
          acceptanceCriteria: 'No project may execute.',
          autoStart: false,
        ),
        throwsA(
          isA<ToolError>().having(
            (e) => e.message,
            'message',
            contains('Assignment target metadata'),
          ),
        ),
      );
      expect(h.manager.recent(null), isEmpty);
    },
  );

  test(
    'explicit matching identity works; examples and arbitrary prose are not classifiers',
    () async {
      final project = h.config.project('demo')!;
      expect(
        assignmentTargetProblem('Target project: other', project),
        isNotNull,
      );
      expect(
        assignmentTargetProblem(
          '```\nTarget project: other\n```\nDiscuss another project as regression context.',
          project,
        ),
        isNull,
      );
      expect(
        assignmentTargetProblem(
          'Project: other\nAn incident in another project.',
          project,
        ),
        isNull,
      );
      final result = await post(
        'projects/demo/tasks',
        task(
          'demo',
          assignment:
              'Project ID: demo\nRepository path: ${project.path}\nImplement the selected fixture and its regression tests. MODE=edit',
        ),
      );
      expect(result.$1, 200, reason: '${result.$2}');
      expect(
        h.manager.get(result.$2['execution_id'] as String)!.projectId,
        'demo',
      );
      expect(h.manager.activeFor('other'), isNull);
    },
  );

  Future<Execution> historical() async {
    final e = await h.run('Disposable historical parser work.');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'note': 'The historical parser boundary needs verified correction.',
    });
    File(
      '${h.tp.projectDir}/external.txt',
    ).writeAsStringSync('Owner repository work after that review.');
    h.tp.git(['add', '.']);
    h.tp.git(['commit', '-qm', 'Independent repository advance']);
    return e;
  }

  test(
    'primary-repository metadata is compatible with its explicitly selected sibling worktree',
    () {
      final path = '${h.tp.root.path}/codex-fixture';
      h.tp.git(['worktree', 'add', '-b', 'codex/fixture', path]);
      final selected = ProjectConfig(
        id: 'codex-fixture',
        name: 'Codex fixture',
        path: Directory(path).resolveSymbolicLinksSync(),
        statusFile: 'STATUS.md',
        instructionFiles: const [],
        contextFiles: const [],
        verifyCommands: const [],
        claude: h.config.project('demo')!.claude,
      );
      expect(
        assignmentTargetProblem(
          'Primary Bridge repository:\\\n`${h.tp.projectDir}`',
          selected,
        ),
        isNull,
      );
      expect(
        assignmentTargetProblem('Worktree path: ${h.tp.projectDir}', selected),
        isNotNull,
      );
      expect(
        assignmentTargetProblem('Worktree path: ${selected.path}', selected),
        isNull,
      );
    },
  );

  test(
    'a branch switch after confirmation holds the task without spawning on the unconfirmed branch',
    () async {
      server.monitor = MonitorRoutes(
        service: h.monitor,
        webRoot: legacyMonitorWebRoot,
        port: () => server.port,
        allowLaunch: true,
        launch: (project, args) async {
          h.tp.git(['checkout', '-b', 'changed-after-confirmation']);
          return (await h.tools.runOwnerTask({
            'project': project,
            ...args,
          })).structured;
        },
      );
      final result = await post('projects/demo/tasks', task('demo'));
      expect(result.$1, 200, reason: '${result.$2}');
      final e = h.manager.get(result.$2['execution_id'] as String)!;
      while (e.heldReason == null) {
        expect(e.pid, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(e.heldReason, contains('confirmed branch changed'));
      expect(e.host!['confirmed_branch'], 'main');
      expect(e.pid, isNull);
      await h.restart();
      expect(h.manager.get(e.id)!.host!['confirmed_branch'], 'main');
      expect(h.manager.get(e.id)!.pid, isNull);
      h.tp.git(['checkout', 'main']);
      await h.automation.resume(
        'demo',
        by: 'fixture owner',
        userRequest: 'Resume the exact confirmed task on its original branch.',
      );
      await h.manager.waitFor(e.id, const Duration(seconds: 10));
      expect(h.manager.get(e.id)!.state, ExecutionState.completed);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'external progress keeps the review but unrelated owner work has no predecessor',
    () async {
      final e = await historical();
      final review = Map.of(h.store.reviewOf(e));
      expect(
        (h.automation.status('demo')['task_types'] as Map)['suggested'],
        '',
      );
      final result = await post('projects/demo/tasks', task('demo'));
      expect(result.$1, 200, reason: '${result.$2}');
      expect(
        h.manager.get(result.$2['execution_id'] as String)!.followsExecutionId,
        isNull,
      );
      expect(h.store.reviewOf(e), review);
    },
  );

  test(
    'owner can deliberately select valid correction after reviewing external progress',
    () async {
      final e = await historical();
      final body = task('demo', follows: e.id)
        ..['expected_review_at'] = h.store.reviewOf(e)['at'];
      final result = await post('projects/demo/tasks', body);
      expect(result.$1, 200, reason: '${result.$2}');
      expect(
        h.manager.get(result.$2['execution_id'] as String)!.followsExecutionId,
        e.id,
      );
    },
  );

  test(
    'wrong-project, stale-confirmation and cross-origin stops affect nothing; duplicate valid stops keep one audit',
    () async {
      final e = h.manager.start('demo', 'Disposable stop fixture MODE=sleep');
      while (e.pid == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final path = 'executions/${e.id}/stop';
      expect(
        (await post(path, {
          'confirm': e.id,
          'project': 'other',
        }, action: 'stop')).$1,
        409,
      );
      expect(
        (await post(path, {
          'confirm': 'another-execution',
          'project': 'demo',
        }, action: 'stop')).$1,
        400,
      );
      expect(
        (await post(
          path,
          {'confirm': e.id, 'project': 'demo'},
          action: 'stop',
          origin: 'https://evil.example',
        )).$1,
        403,
      );
      expect(e.cancelRequested, false);
      final results = await Future.wait([
        for (var i = 0; i < 3; i++)
          post(path, {'confirm': e.id, 'project': 'demo'}, action: 'stop'),
      ]);
      expect(results.every((r) => r.$1 == 200), true);
      expect(e.state, ExecutionState.cancelled);
      expect(
        h.automation.read('demo')['owner_cancellations'] as List,
        hasLength(1),
      );
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(File(e.evidencePath).existsSync(), true);
    },
  );

  test(
    'finished between confirmation and stop is accurately reported without cancellation audit',
    () async {
      final e = await h.run(
        'Disposable task that finishes before stop confirmation.',
      );
      final result = await post('executions/${e.id}/stop', {
        'confirm': e.id,
        'project': 'demo',
      }, action: 'stop');
      expect(result.$1, 200);
      expect(result.$2['outcome'], 'already_finished');
      expect(result.$2['state'], 'completed');
      expect(e.cancellation, isNull);
      expect(h.automation.read('demo')['owner_cancellations'], isNull);
    },
  );
}
