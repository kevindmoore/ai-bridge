import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';
import 'support.dart';
import 'support_review.dart';

const host = 'owner-fixture.example.com',
    password = 'explicit fixture owner passphrase';

/// The owner withdraws a planned assignment that is no longer wanted (an
/// approved "restart the server" plan whose work was already done by hand):
/// it becomes `withdrawn` and can never launch, its recorded approval and
/// every decision and authorization stay as they were, and the reviewer's
/// next proposal replaces it.
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
    final pass = OwnerPassphrase('${h.config.stateDir}/remote-owner.json')
      ..set(password);
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor =
        MonitorRoutes(
            service: h.monitor,
            webRoot: monitorWebRoot,
            port: () => server.port,
            allowStop: true,
            allowLaunch: true,
            launch: (p, args) async => (await h.tools.runOwnerTask({
              ...args,
              'project': p,
            })).structured,
          )
          ..remote = RemoteMonitorAccess(
            hostname: host,
            sessionsPath: '${h.config.stateDir}/remote-sessions.json',
            passphrasePath: pass.path,
            checkOwner: pass.verify,
          );
    await server.start();
    await server.startRelay(0, host);
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.close();
    await h.shutdown();
    h.dispose();
  });

  Future<({int code, String body, HttpHeaders headers})> send(
    String path, {
    String? token,
    Map? body,
    String? form,
  }) async {
    final q = await client.openUrl(
      'POST',
      Uri.parse('http://127.0.0.1:${server.relayPort}$path'),
    );
    q.followRedirects = false;
    q.headers
      ..set('host', host)
      ..set('x-forwarded-for', '203.0.113.9')
      ..set('x-forwarded-proto', 'https')
      ..set('origin', 'https://$host')
      ..set('x-bridge-monitor-action', 'decision');
    if (token != null) q.headers.set('cookie', '$remoteSessionCookie=$token');
    if (form != null) {
      q.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      q.write(form);
    } else if (body != null) {
      q.headers.contentType = ContentType.json;
      q.write(jsonEncode(body));
    }
    final a = await q.close();
    return (
      code: a.statusCode,
      headers: a.headers,
      body: await a.transform(utf8.decoder).join(),
    );
  }

  Future<String> login() async {
    final a = await send(
      '/monitor/login',
      form: Uri(queryParameters: {'passphrase': password}).query,
    );
    expect(a.code, 303);
    return a.headers['set-cookie']!.single
        .split(';')
        .first
        .substring('$remoteSessionCookie='.length);
  }

  Future<Map> proposal({
    String objective = 'Restart the installed fixture server',
    Map<String, Object?> extra = const {},
  }) async {
    final e = await h.run('Withdrawal fixture root');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': e.id,
      'assignment':
          'Restart the isolated fixture server once and verify its responses.',
      'objective': objective,
      'acceptance_criteria': 'The fixture server answers after one restart.',
      ...extra,
    });
    return Map.from(h.automation.read('demo')['planned'] as Map);
  }

  Map withdraw(Map p) => {
    'action': 'withdraw_proposal',
    'proposal_id': p['proposal_id'],
    'proposal_version': canonicalSha256(p),
    'confirmation': 'withdraw_proposal demo ${p['proposal_id']}',
  };
  Map saved() => h.automation.read('demo')['planned'] as Map;
  String stores() => [
    for (final f in ['decisions/demo.json', 'decisions/demo-authorizations.json'])
      if (File('${h.config.stateDir}/$f').existsSync())
        File('${h.config.stateDir}/$f').readAsStringSync(),
  ].join('\n');

  test('a pending plan is withdrawn once, never launches, and its record '
      'stays', () async {
    final p = await proposal(), token = await login();
    final before = stores();
    final a = await send(
      '/monitor/api/approvals/demo/controls',
      token: token,
      body: withdraw(p),
    );
    expect(a.code, 200, reason: a.body);
    expect((jsonDecode(a.body) as Map)['launch_state'], 'withdrawn');
    expect(saved()['status'], 'withdrawn');
    expect(saved()['approval'], {'state': 'pending'}, reason: 'kept as recorded');
    expect(((saved()['withdrawal'] as Map)['origin'] as Map)['access'], 'remote');
    expect(saved()['objective'], p['objective']);

    // A lost answer resent: recognized, nothing written again.
    final again = await send(
      '/monitor/api/approvals/demo/controls',
      token: token,
      body: withdraw(p),
    );
    expect(again.code, 200);
    expect((jsonDecode(again.body) as Map)['unchanged'], isTrue);

    // It can no longer be approved or launched.
    final approve = await send(
      '/monitor/api/approvals/demo/controls',
      token: token,
      body: {
        ...withdraw(p),
        'action': 'approve_proposal',
        'confirmation': 'approve_proposal demo ${p['proposal_id']}',
      },
    );
    expect(approve.code, isNot(200));
    await expectLater(
      h.tools.runOwnerTask({'project': 'demo', 'proposal_id': p['proposal_id']}),
      throwsA(anything),
    );
    expect(h.manager.recent('demo'), hasLength(1), reason: 'nothing started');
    expect(stores(), before, reason: 'no decision or authorization changed');
    expect(
      h.automation.status('demo')['planned_assignment'],
      containsPair('assignment_state', 'withdrawn'),
    );
  });

  test('an approved plan blocked on a protected operation can be withdrawn; '
      'its approval is kept as recorded', () async {
    final p = await proposal(
      extra: {
        'protected_operations': ['production_deploy'],
        'protected_target': 'One restart of the isolated fixture server.',
      },
    );
    h.automation.decideProposal(
      'demo',
      '${p['proposal_id']}',
      outcome: 'approve',
      userRequest: 'The fixture owner approves the restart plan.',
      caller: const {
        'channel': 'monitor',
        'authenticated': true,
        'access': 'local',
      },
    );
    final approved = Map.from(saved());
    expect((approved['approval'] as Map)['state'], 'approved');
    final token = await login();
    final a = await send(
      '/monitor/api/approvals/demo/controls',
      token: token,
      body: withdraw(approved),
    );
    expect(a.code, 200, reason: a.body);
    expect(saved()['status'], 'withdrawn');
    expect(saved()['approval'], approved['approval']);
    expect(h.manager.recent('demo'), hasLength(1));
  });

  test('a changed version or a wrong confirmation withdraws nothing', () async {
    final p = await proposal(), token = await login();
    for (final b in [
      {...withdraw(p), 'proposal_version': 'an-older-version'},
      {...withdraw(p), 'confirmation': 'withdraw_proposal demo other'},
      {...withdraw(p), 'proposal_id': 'proposal_other'},
    ]) {
      final a = await send(
        '/monitor/api/approvals/demo/controls',
        token: token,
        body: b,
      );
      expect(a.code, isNot(200), reason: '$b');
      expect(saved()['status'], 'planned');
    }
  });

  test('without an owner session nothing is withdrawn', () async {
    final p = await proposal();
    final a = await send(
      '/monitor/api/approvals/demo/controls',
      body: withdraw(p),
    );
    expect(a.code, isNot(200));
    expect(saved()['status'], 'planned');
  });

  test('the reviewer\'s next proposal replaces a withdrawn plan, which stays '
      'in the proposal history', () async {
    final p = await proposal(), token = await login();
    await send(
      '/monitor/api/approvals/demo/controls',
      token: token,
      body: withdraw(p),
    );
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': p['follows_execution_id'],
      'assignment': 'Do the next real fixture task and verify its evidence.',
      'objective': 'The next real fixture task',
      'acceptance_criteria': 'The fixture evidence is complete.',
    });
    expect(saved()['status'], 'planned');
    expect(saved()['objective'], 'The next real fixture task');
    final history = (h.automation.read('demo')['proposal_history'] as List)
        .cast<Map>();
    expect(history.last['proposal_id'], p['proposal_id']);
    expect(history.last['status'], 'withdrawn');
  });
}
