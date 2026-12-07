import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_review.dart';

/// The slow "Approve and start" (2026-11-15: 41 s for one press). The owner's
/// approval is answered as soon as it is saved, within a short bound; a launch
/// still in progress finishes in the background through the same reconciler
/// pass, exactly once. The Monitor's periodic reads leave out the git
/// repository check, which only the start-task view asks for.
void main() {
  late Harness h;
  late ContinuationReconciler rec;
  late Completer<void> gate;
  setUp(() async {
    h = await Harness.create();
    gate = Completer<void>()..complete();
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async {
        await gate.future;
        return '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}';
      },
    );
    h.monitor.reconciler = rec;
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });

  Future<(Execution, Map)> proposal() async {
    final e = await h.run('Fast-answer fixture root MODE=edit');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': e.id,
      'assignment': 'Do the next fixture step and verify its evidence. MODE=edit',
      'objective': 'The next fixture step',
      'acceptance_criteria': 'The fixture evidence is complete.',
    });
    return (e, Map.from(h.automation.read('demo')['planned'] as Map));
  }

  MonitorOwnerActions actions() => MonitorOwnerActions(
    h.monitor,
    allowLaunch: true,
    launch: (p, args) async =>
        (await h.tools.runOwnerTask({...args, 'project': p})).structured,
    launchAnswerBound: const Duration(milliseconds: 200),
  );

  Map approve(Map p) => {
    'action': 'approve_proposal',
    'proposal_id': p['proposal_id'],
    'proposal_version': canonicalSha256(p),
    'confirmation': 'approve_proposal demo ${p['proposal_id']}',
  };

  List<Execution> successors(Execution e) => h.manager
      .recent('demo')
      .where((x) => x.followsExecutionId == e.id)
      .toList();

  test('a slow launch: the approval is answered as starting within the '
      'bound, then the launch completes once in the background', () async {
    final (e, p) = await proposal();
    gate = Completer<void>();
    final clock = Stopwatch()..start();
    final out = await actions().submit('demo', approve(p), remote: false);
    expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    expect(out['launch_state'], 'starting', reason: jsonEncode(out));
    expect(out['launch_note'], contains('Approval saved'));
    expect(
      ((h.automation.read('demo')['planned'] as Map)['approval'] as Map)['state'],
      'approved',
      reason: 'the approval is saved before the answer',
    );
    expect(successors(e), isEmpty);

    gate.complete();
    for (var i = 0; i < 50 && successors(e).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(successors(e), hasLength(1));
    await rec.reconcile('demo');
    expect(successors(e), hasLength(1), reason: 'launched exactly once');
  });

  test('a fast launch is answered with its real state', () async {
    final (e, p) = await proposal();
    final out = await actions().submit('demo', approve(p), remote: false);
    expect(out['launch_state'], isNot('starting'), reason: jsonEncode(out));
    expect(out['execution_id'], isNotNull);
    expect(successors(e), hasLength(1));
  });

  group('the repository check', () {
    test('status leaves it out when asked, keeps it by default', () async {
      await proposal();
      final quick = h.automation.status('demo', repository: false);
      expect(
        ((quick['task_types'] as Map)['repository'] as Map)['state'],
        'not_checked',
      );
      final full = h.automation.status('demo');
      expect(
        ((full['task_types'] as Map)['repository'] as Map)['state'],
        isNot('not_checked'),
      );
      final controls = actions().overview().firstWhere(
        (x) => x['project'] == 'demo',
      );
      expect(
        (((controls['automation'] as Map)['task_types'] as Map)['repository']
            as Map)['state'],
        'not_checked',
        reason: 'the approvals list never runs git',
      );
    });

    test('over HTTP only ?repository=check runs it', () async {
      await proposal();
      final server = BridgeHttpServer(
        config: h.config,
        mcp: McpProtocol(h.tools),
      );
      server.monitor = MonitorRoutes(
        service: h.monitor,
        peer: LocalPeer(
          uid: 501,
          retryDelay: Duration.zero,
          lookup: (_, _) async => (uid: 501, conclusive: true),
        ),
        webRoot: legacyMonitorWebRoot,
        port: () => server.port,
      );
      await server.start();
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.close();
      });
      Future<String> state(String query) async {
        final r = await (await client.getUrl(
          Uri.parse(
            'http://127.0.0.1:${server.port}/monitor/api/projects/demo/automation$query',
          ),
        )).close();
        final d = jsonDecode(await r.transform(utf8.decoder).join()) as Map;
        return '${((d['task_types'] as Map)['repository'] as Map)['state']}';
      }

      expect(await state(''), 'not_checked');
      expect(await state('?repository=check'), isNot('not_checked'));
    });
  });
}
