import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  const prompt =
      'Original complete parser assignment with its acceptance criteria and constraints.';
  const findings =
      'The verified empty-input parser check fails; correct it without changing other parser behavior.';

  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store;
    final oauth = OAuthServer(
      storePath: '${h.config.stateDir}/oauth.json',
      passphrase: OwnerPassphrase('${h.config.stateDir}/owner.json'),
      allowedRedirectPrefixes: h.config.allowedRedirectPrefixes,
    );
    server = BridgeHttpServer(
      config: h.config,
      mcp: McpProtocol(h.tools),
      oauth: oauth,
    );
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: legacyMonitorWebRoot,
      port: () => server.port,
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

  Future<Execution> reviewed({String status = 'needs_correction'}) async {
    final e = await h.run(prompt);
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': status,
      'acceptance_met': status == 'reviewed',
      'note': findings,
      'open_issues': [findings],
    });
    return e;
  }

  Future<(int, Map<String, dynamic>)> context(
    Execution e, {
    String project = 'demo',
  }) async {
    final request = await client.getUrl(
      Uri.parse(
        'http://127.0.0.1:${server.port}/monitor/api/executions/${e.id}/correction?project=$project',
      ),
    );
    final response = await request.close();
    return (
      response.statusCode,
      jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>,
    );
  }

  test(
    'complete correction context exposes actual invocation blocker without creating work',
    () async {
      final e = await reviewed();
      final before = h.automation.read('demo');
      final (status, data) = await context(e);
      expect(status, 200);
      expect(data['state'], 'blocked');
      expect(data['blocked_by'], 'chatgpt_invocation_unavailable');
      expect(data['generation_started'], false);
      expect((data['previous_assignment'] as Map)['prompt'], prompt);
      expect((data['review'] as Map)['open_issues'], [findings]);
      expect((data['project_constraints'] as Map)['instruction_files'], [
        'AGENTS.md',
      ]);
      expect('${data['chatgpt_request']}', contains(e.id));
      expect('${data['chatgpt_request']}', contains('get_current_prompt'));
      expect('${data['chatgpt_request']}', contains('get_project_context'));
      expect('${data['chatgpt_request']}', contains('propose_next_assignment'));
      expect(h.automation.read('demo'), before);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'existing proposal is returned instead of pretending generation occurred',
    () async {
      final e = await reviewed();
      final p = await h.tool('propose_next_assignment', {
        'assignment': 'Correct the verified empty-input failure safely.',
        'objective': 'Fix the parser boundary',
        'acceptance_criteria': 'The empty-input test and previous cases pass.',
        'follows_execution_id': e.id,
        'continuation_kind': 'correction',
        'correction_reason': findings,
      });
      final (_, data) = await context(e);
      expect(data['state'], 'proposed');
      expect((data['proposal'] as Map)['proposal_id'], p['proposal_id']);
      expect(data['generation_started'], false);
      expect(data.containsKey('chatgpt_request'), false);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test('cross-project context is refused', () async {
    final e = await reviewed();
    final (status, data) = await context(e, project: 'other');
    expect(status, 409);
    expect('${data['error']}', contains('selected project'));
    expect(h.manager.recent('other'), isEmpty);
  });

  for (final state in ['paused', 'stopped']) {
    test('$state gate remains visible and invokes no reviewer', () async {
      final e = await reviewed();
      if (state == 'paused') {
        h.automation.pause('demo', by: 'test owner');
      } else {
        await h.automation.stop('demo', by: 'test owner');
      }
      final (_, data) = await context(e);
      expect(data['blocked_by'], 'continuation_gate');
      expect('${data['reason']}'.toLowerCase(), contains(state));
      expect(data.containsKey('chatgpt_request'), false);
      expect(data['generation_started'], false);
      expect(h.manager.recent('demo'), hasLength(1));
    });
  }

  test(
    'accepted and obsolete executions cannot request a fresh correction',
    () async {
      final first = await reviewed(status: 'reviewed');
      final (_, accepted) = await context(first);
      expect('${accepted['reason']}', contains('no needs_correction review'));
      await h.run('A newer independent owner assignment.');
      final (_, obsolete) = await context(first);
      expect('${obsolete['reason']}', contains('latest reviewed predecessor'));
      expect(obsolete.containsKey('chatgpt_request'), false);
    },
  );
}
