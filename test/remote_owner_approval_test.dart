import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';
import 'support.dart';
import 'support_review.dart';

const host = 'owner-fixture.example.com',
    password = 'explicit fixture owner passphrase';
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late File sessions;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
    final pass = OwnerPassphrase('${h.config.stateDir}/remote-owner.json')
      ..set(password);
    sessions = File('${h.config.stateDir}/remote-sessions.json');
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
            sessionsPath: sessions.path,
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
    String method,
    String path, {
    String? token,
    Map? body,
    String? form,
    String actionHeader = 'decision',
    bool header = true,
    bool https = true,
    String? origin = 'https://owner-fixture.example.com',
  }) async {
    final q = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.relayPort}$path'),
    );
    q.followRedirects = false;
    q.headers
      ..set('host', host)
      ..set('x-forwarded-for', '203.0.113.9');
    if (https) q.headers.set('x-forwarded-proto', 'https');
    if (token != null) q.headers.set('cookie', '$remoteSessionCookie=$token');
    if (method != 'GET' && origin != null) q.headers.set('origin', origin);
    if (header) q.headers.set('x-bridge-monitor-action', actionHeader);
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
      'POST',
      '/monitor/login',
      form: Uri(queryParameters: {'passphrase': password}).query,
    );
    expect(a.code, 303);
    final cookie = a.headers['set-cookie']!.single;
    for (final flag in ['Secure', 'HttpOnly', 'SameSite=Strict', 'Path=/']) {
      expect(cookie, contains(flag));
    }
    return cookie.split(';').first.substring('$remoteSessionCookie='.length);
  }

  Future<Map> proposal({Map<String, Object?> extra = const {}}) async {
    final e = await h.run('Remote owner fixture root');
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
          'Perform the complete isolated fixture engineering correction and verify its evidence.',
      'objective': 'Verify exact remote assignment approval',
      'acceptance_criteria':
          'The disposable evidence remains intact and the focused fixture passes.',
      ...extra,
    });
    return Map.from(h.automation.read('demo')['planned'] as Map);
  }

  Map body(Map p, {String action = 'approve_proposal'}) => {
    'action': action,
    'proposal_id': p['proposal_id'],
    'proposal_version': canonicalSha256(p),
    'confirmation': '$action demo ${p['proposal_id']}',
  };
  test(
    'password creates server-verified owner capability and exact remote approval creates one successor',
    () async {
      final p = await proposal(), token = await login();
      final overview =
          jsonDecode(
                (await send('GET', '/monitor/api/overview', token: token)).body,
              )
              as Map;
      expect(
        (overview['authentication'] as Map)['state'],
        'authenticated_owner',
      );
      expect((overview['capabilities'] as Map)['proposal_approvals'], true);
      expect(overview['allow_launch'], true);
      final replies = await Future.wait([
        send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: body(p),
        ),
        send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: body(p),
        ),
      ]);
      expect(replies.map((x) => x.code), everyElement(200));
      final saved = h.automation.read('demo')['planned'] as Map;
      expect((saved['approval'] as Map)['state'], 'approved');
      expect(((saved['approval'] as Map)['origin'] as Map)['access'], 'remote');
      expect(
        h.manager
            .recent('demo')
            .where((x) => x.followsExecutionId == p['follows_execution_id']),
        hasLength(1),
      );
    },
  );
  test(
    'anonymous, viewer and expired sessions cannot approve; owner reauthentication restores capability',
    () async {
      final p = await proposal();
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          body: body(p),
        )).code,
        401,
      );
      final token = await login();
      var data = jsonDecode(sessions.readAsStringSync()) as Map;
      ((data['sessions'] as List).last as Map)['role'] = 'viewer';
      sessions.writeAsStringSync(jsonEncode(data));
      final viewer =
          jsonDecode(
                (await send('GET', '/monitor/api/overview', token: token)).body,
              )
              as Map;
      expect(
        (viewer['authentication'] as Map)['state'],
        'authenticated_viewer',
      );
      expect((viewer['capabilities'] as Map)['proposal_approvals'], false);
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: {...body(p), 'owner': true},
        )).code,
        403,
      );
      ((data['sessions'] as List).last as Map)['expires_at'] =
          '2000-01-01T00:00:00Z';
      sessions.writeAsStringSync(jsonEncode(data));
      expect(
        (await send('GET', '/monitor/api/overview', token: token)).code,
        401,
      );
      final renewed = await login();
      expect(
        (jsonDecode(
              (await send('GET', '/monitor/api/overview', token: renewed)).body,
            )['authentication']
            as Map)['state'],
        'authenticated_owner',
      );
      expect((h.automation.read('demo')['planned'] as Map)['approval'], {
        'state': 'pending',
      });
    },
  );
  test(
    'HTTPS, origin, custom-header and exact proposal version gates remain enforced',
    () async {
      final p = await proposal(), token = await login();
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: body(p),
          https: false,
        )).code,
        403,
      );
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: body(p),
          origin: 'https://evil.example',
        )).code,
        403,
      );
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: body(p),
          header: false,
        )).code,
        400,
      );
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: {...body(p), 'proposal_version': 'stale'},
        )).code,
        409,
      );
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/other/controls',
          token: token,
          body: body(p),
        )).code,
        409,
      );
      expect(h.manager.recent('demo'), hasLength(1));
      for (final action in [
        'enable_autonomy',
        'disable_autonomy',
        'revoke_authorization',
      ]) {
        expect(
          (await send(
            'POST',
            '/monitor/api/approvals/demo/controls',
            token: token,
            body: {'action': action, 'confirmation': 'must remain local'},
          )).code,
          isNot(200),
        );
      }
      expect(h.autonomy.enabled('demo'), false);
    },
  );
  test(
    'remote rejection is durable and cannot launch; explicit viewer role never inherits legacy owner compatibility',
    () async {
      final p = await proposal(), token = await login();
      final a = await send(
        'POST',
        '/monitor/api/approvals/demo/controls',
        token: token,
        body: body(p, action: 'reject_proposal'),
      );
      expect(a.code, 200);
      expect(
        ((h.automation.read('demo')['planned'] as Map)['approval']
            as Map)['state'],
        'rejected',
      );
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
  test(
    'legacy sessions are owner sessions only because they were issued by the owner-password flow',
    () async {
      final token = await login(),
          data = jsonDecode(sessions.readAsStringSync()) as Map;
      ((data['sessions'] as List).last as Map).remove('role');
      sessions.writeAsStringSync(jsonEncode(data));
      final d =
          jsonDecode(
                (await send('GET', '/monitor/api/overview', token: token)).body,
              )
              as Map;
      expect((d['authentication'] as Map)['state'], 'authenticated_owner');
    },
  );
  test(
    'remote protected authorization is separate and bound to the exact declared assignment',
    () async {
      final p = await proposal(
            extra: {
              'protected_operations': ['architecture_change'],
              'protected_target': 'Exact isolated fixture plan',
            },
          ),
          token = await login();
      final request = {
        'action': 'authorize_proposal_scope',
        'proposal_id': p['proposal_id'],
        'proposal_version': canonicalSha256(p),
        'confirmation':
            'Authorize demo ${p['proposal_id']} SHA256 ${p['sha256']}: architecture_change; target: Exact isolated fixture plan. Exact assignment only; no other protected work.',
      };
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: request,
        )).code,
        200,
      );
      final grants = OwnerAuthorizations(h.manager).forProject('demo');
      expect(grants, hasLength(1));
      expect(grants.single['operations'], ['architecture_change']);
      expect((grants.single['origin'] as Map)['access'], 'remote');
      expect(h.manager.recent('demo'), hasLength(1));
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/controls',
          token: token,
          body: body(p),
        )).code,
        200,
      );
      expect(
        h.manager
            .recent('demo')
            .where((x) => x.followsExecutionId == p['follows_execution_id']),
        hasLength(1),
      );
    },
  );
  test(
    'authenticated remote judgment uses the existing offered versioned decision path',
    () async {
      final e = await h.run('Remote judgment fixture');
      await h.completion(e);
      final result = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation':
            'Choose the fixture direction: keep the baseline or investigate the isolated alternative.',
      });
      final token = await login();
      final id = result['decision_id'];
      final d =
          jsonDecode(
                (await send(
                  'GET',
                  '/monitor/api/approvals/demo/$id',
                  token: token,
                )).body,
              )
              as Map;
      final action = (d['actions'] as List).cast<Map>().firstWhere(
        (a) => a['outcome'] == 'defer',
      );
      final payload = {
        ...action,
        'expected_version': d['version'],
        'request_id': 'remote-fixture-defer',
      };
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/$id',
          token: token,
          body: {...payload, 'expected_version': 'stale'},
        )).code,
        409,
      );
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/$id',
          token: token,
          body: payload,
        )).code,
        200,
      );
      expect(
        (await send(
          'POST',
          '/monitor/api/approvals/demo/$id',
          token: token,
          body: payload,
        )).code,
        200,
      );
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
  test(
    'remote owner lifecycle controls preserve confirmation, isolation and ordinary launch checks',
    () async {
      final token = await login();
      final overview =
          jsonDecode(
                (await send('GET', '/monitor/api/overview', token: token)).body,
              )
              as Map;
      expect((overview['capabilities'] as Map)['task_creation'], true);
      expect((overview['capabilities'] as Map)['automation_controls'], true);
      expect(overview['allow_stop'], true);
      Future<int> automation(
        String action, {
        String confirm = 'demo',
        bool header = true,
        String? origin = 'https://owner-fixture.example.com',
      }) async => (await send(
        'POST',
        '/monitor/api/projects/demo/automation',
        token: token,
        body: {'action': action, 'confirm': confirm},
        actionHeader: 'automation',
        header: header,
        origin: origin,
      )).code;
      expect(await automation('pause', confirm: 'other'), 400);
      expect(await automation('pause', header: false), 400);
      expect(await automation('pause', origin: 'https://evil.example'), 403);
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(await automation('pause'), 200);
      expect(h.automation.stateOf('demo'), 'paused');
      expect(h.automation.stateOf('other'), 'enabled');
      expect(await automation('stop'), 200);
      expect(h.automation.stateOf('demo'), 'stopped');
      expect(await automation('resume'), 200);
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(
        await automation('approve_proposal'),
        403,
        reason:
            'Legacy approval route must not bypass exact proposal versions.',
      );
      final branch = await h.manager
          .gitFor(h.config.project('demo')!)
          .currentBranch();
      final task = {
        'confirm': 'demo',
        'assignment':
            'Implement only the isolated disposable fixture correction and retain all validation evidence. MODE=sleep',
        'objective': 'Validate remote owner task control',
        'acceptance_criteria':
            'The disposable task retains exact evidence and respects project isolation.',
        'confirm_workspace': h.config.project('demo')!.path,
        'confirm_branch': branch ?? '',
        'confirm_relationship': 'new',
      };
      Future<({int code, String body, HttpHeaders headers})> start(Map body) =>
          send(
            'POST',
            '/monitor/api/projects/demo/tasks',
            token: token,
            body: body,
            actionHeader: 'launch',
          );
      expect(
        (await start({...task, 'confirm_workspace': '/wrong/project'})).code,
        409,
      );
      expect(
        (await start({...task, 'confirm_branch': 'stale-branch'})).code,
        409,
      );
      final replies = await Future.wait([start(task), start(task)]);
      expect(replies.where((r) => r.code == 200), hasLength(1));
      expect(h.manager.recent('demo'), hasLength(1));
      final id = h.manager.recent('demo').single.id;
      expect(
        (await send(
          'POST',
          '/monitor/api/executions/$id/stop',
          token: token,
          body: {'confirm': id, 'project': 'other'},
          actionHeader: 'stop',
        )).code,
        409,
      );
      expect(h.manager.get(id)!.cancelRequested, false);
      expect(
        (await send(
          'POST',
          '/monitor/api/executions/$id/stop',
          token: token,
          body: {'confirm': id, 'project': 'demo'},
          actionHeader: 'stop',
        )).code,
        200,
      );
      expect(h.manager.get(id)!.cancelRequested, true);
      expect(
        (await send(
          'POST',
          '/monitor/api/projects/demo/events/fake/retry',
          token: token,
          body: {},
          actionHeader: 'retry',
        )).code,
        403,
      );
    },
  );
  test(
    'remote lifecycle mutations reject anonymous viewer expired sessions and forged owner flags',
    () async {
      final path = '/monitor/api/projects/demo/automation',
          body = {'action': 'pause', 'confirm': 'demo', 'owner': true};
      expect(
        (await send('POST', path, body: body, actionHeader: 'automation')).code,
        401,
      );
      final token = await login(),
          data = jsonDecode(sessions.readAsStringSync()) as Map;
      final session = (data['sessions'] as List).last as Map;
      session['role'] = 'viewer';
      sessions.writeAsStringSync(jsonEncode(data));
      for (final path in [
        '/monitor/api/projects/demo/automation',
        '/monitor/api/projects/demo/tasks',
        '/monitor/api/executions/unknown/stop',
      ]) {
        expect(
          (await send(
            'POST',
            path,
            token: token,
            body: body,
            actionHeader: 'automation',
          )).code,
          403,
        );
      }
      final overview =
          jsonDecode(
                (await send('GET', '/monitor/api/overview', token: token)).body,
              )
              as Map;
      expect(overview['allow_launch'], false);
      expect(overview['allow_stop'], false);
      expect((overview['capabilities'] as Map)['automation_controls'], false);
      session['role'] = 'owner';
      session['expires_at'] = '2000-01-01T00:00:00Z';
      sessions.writeAsStringSync(jsonEncode(data));
      expect(
        (await send(
          'POST',
          path,
          token: token,
          body: body,
          actionHeader: 'automation',
        )).code,
        401,
      );
      expect(h.automation.stateOf('demo'), 'enabled');
    },
  );
}
