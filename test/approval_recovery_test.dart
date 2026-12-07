import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

/// The owner's approval of a protected operation through the local Monitor,
/// end to end on an isolated Bridge (2026-11-14 incident): an unverifiable
/// browser identity refuses the request and records nothing; the retry
/// records exactly one action and one authorization; a lost answer is
/// settled by the request id; stale versions record nothing; new history
/// and current projections say "authorized", while older entries keep their
/// recorded "pending"; authorization without a proposal starts nothing.
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late PeerOwner Function() peer;
  late List<Map<String, Object?>> launches;

  setUp(() async {
    h = await Harness.create();
    h.autonomy.enable('demo', by: 'test');
    launches = [];
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
    final rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async {
        launches.add(args);
        throw StateError('an authorization alone must never launch work');
      },
    );
    h.monitor.reconciler = rec;
    h.tools.review!.reconciler = rec;
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    peer = () => (uid: 501, conclusive: true);
    server.monitor = MonitorRoutes(
      service: h.monitor,
      peer: LocalPeer(
        uid: 501,
        retryDelay: Duration.zero,
        connections: server.connections,
        lookup: (_, _) async => peer(),
      ),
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

  Future<(int, Map<String, Object?>)> send(
    String method,
    String path, {
    Object? body,
  }) async {
    final req = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.port}$path'),
    );
    if (method != 'GET') {
      req.headers
        ..set('origin', 'http://127.0.0.1:${server.port}')
        ..set('x-bridge-monitor-action', 'decision');
    }
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    return (res.statusCode, (jsonDecode(text) as Map).cast<String, Object?>());
  }

  const op =
      'Authorize one bounded activation of the reviewed Monitor build on the '
      'local Bridge. Nothing else.';

  Future<String> raise() async {
    final e = await h.run('Work that raises a protected decision.');
    await h.completion(e);
    final out = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'note': 'Activation needs the owner.',
      'user_decision_required': true,
      'decision_kind': 'protected_operation',
      'decision_operation': op,
      'decision_blocks': ['production_deploy'],
    });
    return out['decision_id'] as String;
  }

  Map<String, Object?> approveBody(Map<String, Object?> d, String requestId) {
    final a = (d['actions'] as List).cast<Map>().firstWhere(
      (a) => a['outcome'] == 'approve',
    );
    return {
      'outcome': 'approve',
      'expected_version': d['version'],
      'confirmation': a['confirmation'],
      'request_id': requestId,
    };
  }

  List<Map> ownerActions(String id) => [
    for (final x
        in (h.decisions.forProject('demo').firstWhere((d) => d['id'] == id)['history']
                as List)
            .cast<Map>())
      if (x['owner_action'] != null) x,
  ];

  List<Map> grants() => [
    for (final g in h.decisions.authorizations.forProject('demo'))
      if (g['state'] == 'granted') g,
  ];

  test('an unverifiable identity refuses the pre-check and the write with a '
      'retryable 503 and records nothing; the retry records exactly one '
      'action and one authorization', () async {
    final id = await raise();
    final path = '/monitor/api/approvals/demo/$id';
    final (_, shown) = await send('GET', path);
    final before = File(
      '${h.config.stateDir}/decisions/demo.json',
    ).readAsStringSync();

    // The browser's next connection, opened while the Bridge cannot tell
    // whose it is (the kept-alive one was already verified).
    client.close(force: true);
    client = HttpClient();
    peer = () => (uid: null, conclusive: false);
    final (check, refusal) = await send('GET', path);
    expect(check, 503);
    expect(refusal, {'error': 'identity_unverified', 'retryable': true});
    final (write, _) = await send(
      'POST',
      path,
      body: approveBody(shown, 'flutter-1'),
    );
    expect(write, 503);
    expect(
      File('${h.config.stateDir}/decisions/demo.json').readAsStringSync(),
      before,
      reason: 'zero approval writes',
    );
    expect(grants(), isEmpty);

    peer = () => (uid: 501, conclusive: true);
    client.close(force: true);
    client = HttpClient();
    final (ok, r) = await send('POST', path, body: approveBody(shown, 'flutter-1'));
    expect(ok, 200, reason: '$r');
    expect(ownerActions(id), hasLength(1));
    expect(grants(), hasLength(1));

    // The answer was lost; the same request again is recognized, not repeated.
    final (again, a) = await send('POST', path, body: approveBody(shown, 'flutter-1'));
    expect(again, 200);
    expect(a['unchanged'], isTrue);
    expect(ownerActions(id), hasLength(1));
    expect(grants(), hasLength(1));
    expect(
      ((ownerActions(id).single['owner_action'] as Map)['request_id']),
      'flutter-1',
    );
  });

  test('a stale version records nothing', () async {
    final id = await raise();
    final path = '/monitor/api/approvals/demo/$id';
    final (_, shown) = await send('GET', path);
    final (status, body) = await send('POST', path, body: {
      ...approveBody(shown, 'flutter-stale'),
      'expected_version': 'an-older-version',
    });
    expect(status, 409, reason: '$body');
    expect(ownerActions(id), isEmpty);
    expect(grants(), isEmpty);
    expect((await send('GET', path)).$2['needs_owner'], isTrue);
  });

  test('a new approval entry and the current view say authorized; an entry '
      'recorded "pending" by an older Bridge keeps it, shown at its current '
      'state', () async {
    final id = await raise();
    final path = '/monitor/api/approvals/demo/$id';
    final (_, shown) = await send('GET', path);
    await send('POST', path, body: approveBody(shown, 'flutter-2'));
    final entry = ownerActions(id).single;
    expect(entry['state'], 'authorized_by_owner');
    expect(entry['authorization'], grants().single['id']);
    var (_, d) = await send('GET', path);
    expect(d['state'], 'authorized_by_owner');
    expect((d['resolution'] as Map)['state'], 'authorized_by_owner');
    expect((d['resolution'] as Map).containsKey('recorded_state'), isFalse);

    // As written before this repair (the genuine 2026-11-14T02:46:21Z entry).
    final file = File('${h.config.stateDir}/decisions/demo.json');
    final store = jsonDecode(file.readAsStringSync()) as Map;
    final rec = (store['decisions'] as List).cast<Map>().firstWhere(
      (x) => x['id'] == id,
    );
    ((rec['history'] as List).last as Map)['state'] = 'pending';
    file.writeAsStringSync(jsonEncode(store));
    (_, d) = await send('GET', path);
    expect(d['state'], 'authorized_by_owner');
    expect((d['resolution'] as Map)['state'], 'authorized_by_owner');
    expect((d['resolution'] as Map)['recorded_state'], 'pending');
    expect(((d['history'] as List).last as Map)['state'], 'pending',
        reason: 'history stays as recorded');
  });

  test('authorization without a proposal: no assignment registered, nothing '
      'started', () async {
    final id = await raise();
    final path = '/monitor/api/approvals/demo/$id';
    final (_, shown) = await send('GET', path);
    final (_, r) = await send('POST', path, body: approveBody(shown, 'flutter-3'));
    final after = (r['decision'] as Map)['after'] ?? (await send('GET', path)).$2['after'];
    expect((after as Map)['work_started'], isFalse);
    expect(after['state'], 'blocked');
    expect(after['blocked_by'], 'no_proposal');
    expect(h.manager.activeFor('demo'), isNull);
    expect(launches, isEmpty);
    final (_, automation) = await send(
      'GET',
      '/monitor/api/projects/demo/automation',
    );
    expect(automation['active_execution'], isNull);
  });

  group('the planned assignment as it stands', () {
    Map<String, Object?> plan({
      String status = 'planned',
      String mode = 'autonomous',
      Map approval = const {'state': 'pending'},
    }) => {
      'proposal_id': 'proposal_x',
      'status': status,
      'continuation_mode': mode,
      'approval': approval,
      'execution_id': 'exec_x',
    };

    test('a launched autonomous plan is not awaiting approval; its stored '
        'field is kept', () async {
      final running = h.manager.start(
        'demo',
        'Long work. MODE=sleep DELAY=30',
        allowRepeat: true,
      );
      var v = plannedAssignmentView(plan(status: 'launched'), execution: running)!;
      expect((v['approval'] as Map)['state'], 'not_required');
      expect(v['recorded_approval'], {'state': 'pending'});
      expect(v['assignment_state'], anyOf('queued', 'running'));
      await h.manager.stopAll();
      final done = await h.run('Short work.');
      v = plannedAssignmentView(plan(status: 'launched'), execution: done)!;
      expect(v['assignment_state'], 'completed');
      expect((v['approval'] as Map)['state'], 'not_required');
    });

    test('an owner-approved plan launched with its approval keeps it', () {
      final v = plannedAssignmentView(
        plan(status: 'launched', mode: 'owner_approved', approval: {'state': 'approved'}),
      )!;
      expect(v['approval'], {'state': 'approved'});
      expect(v.containsKey('recorded_approval'), isFalse);
      expect(v['assignment_state'], 'launched');
    });

    test('a planned assignment: awaiting the owner, queued, or blocked by a '
        'named check', () {
      expect(
        plannedAssignmentView(
          plan(mode: 'owner_approved'),
          continuation: {
            'planned': {'proposal_id': 'proposal_x', 'needs_user_confirmation': true},
          },
        )!['assignment_state'],
        'awaiting_owner',
      );
      expect(
        plannedAssignmentView(
          plan(approval: {'state': 'approved'}),
          continuation: {'planned': {'proposal_id': 'proposal_x'}},
        )!['assignment_state'],
        'queued',
      );
      final blocked = plannedAssignmentView(
        plan(),
        continuation: {
          'planned': {
            'proposal_id': 'proposal_x',
            'launch_blocked_because': 'protected_operation: production_deploy is not authorized',
          },
        },
      )!;
      expect(blocked['assignment_state'], 'blocked');
      expect(blocked['blocked_because'], contains('production_deploy'));
      expect(blocked['approval'], {'state': 'pending'}, reason: 'still planned: truly pending');
    });

    test('an older stored plan without a proposal id (acme-legacy, '
        'bridge-selftest) is shown, not a failure', () {
      final legacy = {'status': 'launched', 'execution_id': 'exec_x'};
      expect(plannedAssignmentView(legacy)!['assignment_state'], 'launched');
      expect(
        plannedAssignmentView(legacy, continuation: {})!['assignment_state'],
        'launched',
      );
      expect(
        plannedAssignmentView(
          {'status': 'planned'},
          continuation: {
            'planned': {'launch_blocked_because': 'x'},
          },
        )!['assignment_state'],
        'queued',
        reason: 'no proposal id on either side is not a match',
      );
    });

    test('the approvals list loads with a plan stored without a proposal id',
        () async {
      // As stored by an older Bridge (this harness's own state directory).
      final file = File('${h.config.stateDir}/automation/demo.json');
      final stored = file.existsSync()
          ? (jsonDecode(file.readAsStringSync()) as Map).cast<String, Object?>()
          : <String, Object?>{};
      file
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(jsonEncode({
          ...stored,
          'planned': {'status': 'launched', 'execution_id': 'exec_missing'},
        }));
      expect(
        h.automation.status('demo')['planned_assignment'],
        isNotNull,
        reason: 'the stored plan is read',
      );
      final (status, body) = await send('GET', '/monitor/api/approvals');
      expect(status, 200, reason: '$body');
    });
  });
}
