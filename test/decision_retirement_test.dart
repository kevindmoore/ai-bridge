import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_review.dart';

const _owner = {'channel': 'monitor', 'authenticated': true, 'access': 'local'};

/// Retiring old decisions and projects (2026-11-21): "No longer needed" on an
/// open decision, closing all of a project's open decisions behind one
/// confirmation, the stored state following an owner authorization (and its
/// idempotent backfill), the "may be out of date" suggestion, and the
/// `retired` project setting. Everything is additive: nothing is deleted and
/// nothing is authorized or started by closing a decision.
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late OwnerDecisionCenter center;

  Future<void> boot({Map<String, Object?> otherExtra = const {}}) async {
    h = await Harness.create(otherExtra: otherExtra);
    h.autonomy.enable('demo', by: 'test');
    center = OwnerDecisionCenter(h.decisions);
    h.monitor.approvals = center;
    server = BridgeHttpServer(
      config: h.config,
      mcp: McpProtocol(h.tools),
      oauth: OAuthServer(
        storePath: '${h.config.stateDir}/oauth.json',
        passphrase: OwnerPassphrase('${h.config.stateDir}/owner.json')
          ..set('retirement passphrase'),
        allowedRedirectPrefixes: h.config.allowedRedirectPrefixes,
      ),
    );
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: legacyMonitorWebRoot,
      port: () => server.port,
    );
    await server.start();
    client = HttpClient();
  }

  setUp(() => boot());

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
    req.followRedirects = false;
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
    Map<String, Object?> json;
    try {
      json = (jsonDecode(text) as Map).cast<String, Object?>();
    } catch (_) {
      json = {'raw': text};
    }
    return (res.statusCode, json);
  }

  /// A finished execution whose review raised a decision.
  Future<String> raise(
    String operation, {
    String kind = 'judgment',
    List<String> blocks = const [],
    String project = 'demo',
  }) async {
    final e = await h.run('Work that raises a decision.', project: project);
    await h.completion(e);
    final out = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'note': 'Rationale for: $operation',
      'user_decision_required': true,
      'decision_kind': kind,
      'decision_operation': operation,
      'decision_blocks': blocks,
    });
    return out['decision_id'] as String;
  }

  Future<Map<String, Object?>> shown(String id) async {
    final (status, d) = await send('GET', '/monitor/api/approvals/demo/$id');
    expect(status, 200);
    return d;
  }

  Map<String, Object?> action(Map<String, Object?> d, String outcome) =>
      (d['actions'] as List).cast<Map<String, Object?>>().firstWhere(
        (a) => a['outcome'] == outcome,
      );

  Future<(int, Map<String, Object?>)> act(
    Map<String, Object?> d,
    Map<String, Object?> a, {
    String? comment,
    String? requestId,
    String? version,
    String? confirmation,
  }) => send(
    'POST',
    '/monitor/api/approvals/demo/${d['id']}',
    body: {
      'outcome': a['outcome'],
      'expected_version': version ?? d['version'],
      'confirmation': confirmation ?? a['confirmation'],
      'comment': ?comment,
      'request_id': ?requestId,
    },
  );

  Map<String, Object?> storedRecord(String id, {String project = 'demo'}) {
    final file = File('${h.config.stateDir}/decisions/$project.json');
    final all =
        (jsonDecode(file.readAsStringSync()) as Map)['decisions'] as List;
    return (all.cast<Map>().firstWhere(
      (d) => d['id'] == id,
    )).cast<String, Object?>();
  }

  String grantsFile({String project = 'demo'}) => File(
    '${h.config.stateDir}/decisions/$project-authorizations.json',
  ).readAsStringSync();

  const direction =
      'Choose which answer direction future work follows: A or B.';
  const operation = 'Authorize the bounded host-only experiment in run_one.';

  group('No longer needed', () {
    test('is offered on an open decision, records the owner action, keeps '
        'the record, authorizes nothing and starts nothing', () async {
      final id = await raise(direction);
      final runsBefore = h.manager.recent(null, limit: null).length;
      final d = await shown(id);
      final close = action(d, 'close');
      expect(close['label'], 'No longer needed');
      expect(close['confirmation'], contains('closed by the owner'));
      expect(close['confirmation'], contains('Nothing is authorized'));

      final (status, r) = await act(
        d,
        close,
        comment: 'Superseded by the newer plan.',
        requestId: 'close-1',
      );
      expect(status, 200, reason: '$r');
      final after = (r['decision'] as Map).cast<String, Object?>();
      expect(after['state'], 'closed_by_owner');
      expect(after['state_label'], 'Closed by the owner (no longer needed)');
      expect(after['needs_owner'], false);
      expect(after['actions'], isEmpty);
      expect(
        (after['recorded_outcome'] as Map)['label'],
        'Closed by the owner: no longer needed',
      );

      // History keeps the record, the reason and the owner's identity.
      final stored = storedRecord(id);
      expect(stored['state'], 'closed_by_owner');
      expect(stored['operation'], isNotEmpty);
      final last = (stored['history'] as List).last as Map;
      expect(last['state'], 'closed_by_owner');
      expect(last['reason'], 'Superseded by the newer plan.');
      expect((last['owner_action'] as Map)['outcome'], 'close');
      expect(
        ((last['owner_action'] as Map)['identity'] as Map)['channel'],
        'monitor',
      );
      // It moved to history and is no longer pending.
      final overview = center.overview(project: 'demo');
      expect(overview['pending_count'], 0);
      expect(
        (overview['history'] as List).any((x) => (x as Map)['id'] == id),
        isTrue,
      );
      expect(center.pendingCounts()['demo'], 0);
      // Nothing authorized, nothing started.
      expect(h.decisions.authorizations.forDecision('demo', id), isNull);
      expect(h.manager.recent(null, limit: null).length, runsBefore);
    });

    test('is offered on a protected operation without approving it', () async {
      final id = await raise(
        operation,
        kind: 'protected_operation',
        blocks: ['architecture_change'],
      );
      final d = await shown(id);
      expect(
        (d['actions'] as List).map((a) => (a as Map)['outcome']),
        containsAll(['approve', 'reject', 'defer', 'close']),
      );
      final (status, r) = await act(d, action(d, 'close'));
      expect(status, 200, reason: '$r');
      expect((r['decision'] as Map)['state'], 'closed_by_owner');
      expect(h.decisions.authorizations.forDecision('demo', id), isNull);
      expect(h.decisions.forProject('demo').single['state'], 'closed_by_owner');
    });

    test('has the same version, confirmation and repeat checks as approve '
        'and reject', () async {
      final id = await raise(direction);
      final d = await shown(id);
      final close = action(d, 'close');

      var (status, r) = await act(d, close, version: 'stale-version');
      expect(status, 409, reason: '$r');
      expect(storedRecord(id)['state'], 'pending');

      (status, r) = await act(d, close, confirmation: 'Close something else.');
      expect(status, 409, reason: '$r');
      expect(storedRecord(id)['state'], 'pending');

      (status, r) = await act(d, close, requestId: 'same');
      expect(status, 200, reason: '$r');
      final history = (storedRecord(id)['history'] as List).length;
      // The identical request again is recorded once.
      (status, r) = await act(d, close, requestId: 'same');
      expect(status, 200);
      expect(r['unchanged'], true);
      expect((storedRecord(id)['history'] as List).length, history);
      // A different request on a handled decision is refused.
      (status, r) = await act(d, close, requestId: 'other');
      expect(status, 409, reason: '$r');
    });

    test('is refused without an authenticated owner', () async {
      final id = await raise(direction);
      final d = await shown(id);
      expect(
        () => center.submit(
          'demo',
          id,
          outcome: 'close',
          expectedVersion: '${d['version']}',
          userRequest: 'Close it, no longer needed.',
          caller: {'channel': 'nobody'},
          source: 'monitor',
        ),
        throwsA(anything),
      );
      expect(storedRecord(id)['state'], 'pending');
    });
  });

  group('Close all open decisions', () {
    test('one confirmation lists exactly what is closed; stale lists and '
        'changed text close nothing', () async {
      final a = await raise(direction);
      final b = await raise(
        operation,
        kind: 'protected_operation',
        blocks: ['architecture_change'],
      );
      final other = await raise(
        'Other project choice: A or B?',
        project: 'other',
      );
      final settled = await raise('A third choice: A or B?');
      await h.decisions.decideByUser(
        'demo',
        settled,
        userRequest: 'I choose option A for this.',
        by: 'owner',
      );

      final (s0, preview) = await send(
        'GET',
        '/monitor/api/approvals/demo/close-all',
      );
      expect(s0, 200);
      expect((preview['items'] as List).map((i) => (i as Map)['id']).toSet(), {
        a,
        b,
      });
      final text = '${preview['confirmation']}';
      expect(text, contains('Close all 2 open decisions'));
      expect(text, contains('1. '));
      expect(text, contains('2. '));
      expect(text, contains('Nothing is authorized and nothing is started'));

      Future<(int, Map<String, Object?>)> post(
        String version,
        String confirmation, {
        String? requestId,
        String? reason,
      }) => send(
        'POST',
        '/monitor/api/approvals/demo/close-all',
        body: {
          'expected_version': version,
          'confirmation': confirmation,
          'request_id': ?requestId,
          'comment': ?reason,
        },
      );

      var (status, r) = await post('stale', text);
      expect(status, 409, reason: '$r');
      (status, r) = await post('${preview['version']}', 'Close everything.');
      expect(status, 409, reason: '$r');
      expect(storedRecord(a)['state'], 'pending');
      expect(storedRecord(b)['state'], 'pending');

      // A decision raised after the list was shown changes the list.
      final late = await raise('A fourth choice: A or B?');
      (status, r) = await post('${preview['version']}', text);
      expect(status, 409, reason: '$r');
      expect(storedRecord(late)['state'], 'pending');

      final (s1, fresh) = await send(
        'GET',
        '/monitor/api/approvals/demo/close-all',
      );
      expect(s1, 200);
      expect((fresh['items'] as List).length, 3);
      (status, r) = await post(
        '${fresh['version']}',
        '${fresh['confirmation']}',
        requestId: 'all-1',
        reason: 'Old work.',
      );
      expect(status, 200, reason: '$r');
      expect((r['closed'] as List).toSet(), {a, b, late});
      expect(r['skipped'], isEmpty);
      for (final id in [a, b, late]) {
        final rec = storedRecord(id);
        expect(rec['state'], 'closed_by_owner');
        expect((rec['history'] as List).last['reason'], 'Old work.');
      }
      // The decided one and the other project are untouched.
      expect(storedRecord(settled)['state'], 'decided_by_user');
      expect(storedRecord(other, project: 'other')['state'], 'pending');
      expect(h.decisions.authorizations.forProject('demo'), isEmpty);
      // The same request again changes nothing.
      (status, r) = await post(
        '${fresh['version']}',
        '${fresh['confirmation']}',
        requestId: 'all-1',
      );
      expect(status, 200, reason: '$r');
      expect(r['unchanged'], true);
    });
  });

  group('Stored state follows an owner authorization', () {
    test('approving in the Monitor updates the stored decision, keeps the '
        'authorization record and still reopens on revoke', () async {
      final id = await raise(
        operation,
        kind: 'protected_operation',
        blocks: ['architecture_change'],
      );
      expect(storedRecord(id)['state'], 'pending');
      final d = await shown(id);
      final (status, r) = await act(d, action(d, 'approve'));
      expect(status, 200, reason: '$r');

      final stored = storedRecord(id);
      expect(stored['state'], 'authorized_by_owner');
      expect(stored['state_reason'], contains('Authorized by the owner'));
      final grant = h.decisions.authorizations.forDecision('demo', id)!;
      expect(grant['state'], 'granted');
      expect(stored['state_reason'], contains('${grant['id']}'));
      expect(center.pendingCounts()['demo'], 0);

      // Revoking the authorization reopens it (the state is still derived).
      h.decisions.authorizations.revoke(
        'demo',
        '${grant['id']}',
        userRequest: 'Withdrawn for the test.',
        caller: _owner,
        by: 'owner',
      );
      final reopened = h.decisions.forProject('demo').single;
      expect(reopened['state'], 'pending');
      expect(center.pendingCounts()['demo'], 1);
    });

    test(
      'authorizeDecision (ChatGPT / CLI path) updates the stored state too',
      () async {
        final id = await raise(
          operation,
          kind: 'protected_operation',
          blocks: ['architecture_change'],
        );
        h.decisions.authorizeDecision(
          'demo',
          id,
          userRequest: 'I authorize exactly this operation, owner words.',
          caller: _owner,
          by: 'owner',
        );
        expect(storedRecord(id)['state'], 'authorized_by_owner');
      },
    );

    test('backfill updates only state and reason, never the authorization '
        'records, and is idempotent', () async {
      final granted = <String>[];
      for (var i = 0; i < 3; i++) {
        final id = await raise(
          '$operation Variant $i.',
          kind: 'protected_operation',
          blocks: ['architecture_change'],
        );
        // As before the fix: the grant exists, the stored state stays pending.
        h.decisions.authorizations.grant(
          'demo',
          operations: {'architecture_change'},
          scope: 'Exactly decision $id',
          userRequest: 'Confirmed in the Bridge Monitor: authorize it.',
          caller: _owner,
          by: 'the owner in the Bridge Monitor (local)',
          decisionId: id,
          decisionOperation: '$operation Variant $i.',
        );
        granted.add(id);
      }
      final noGrant = await raise(
        '$operation Ungranted.',
        kind: 'protected_operation',
        blocks: ['architecture_change'],
      );
      final judgment = await raise(direction);
      final revoked = await raise(
        '$operation Revoked.',
        kind: 'protected_operation',
        blocks: ['architecture_change'],
      );
      final revokedGrant = h.decisions.authorizations.grant(
        'demo',
        operations: {'architecture_change'},
        scope: 'Exactly decision $revoked',
        userRequest: 'Confirmed in the Bridge Monitor: authorize it.',
        caller: _owner,
        by: 'owner',
        decisionId: revoked,
        decisionOperation: '$operation Revoked.',
      );
      h.decisions.authorizations.revoke(
        'demo',
        '${revokedGrant['id']}',
        userRequest: 'Withdrawn for the test.',
        caller: _owner,
        by: 'owner',
      );
      for (final id in granted) {
        expect(storedRecord(id)['state'], 'pending');
      }

      final grantsBefore = grantsFile();
      final historyBefore = {
        for (final id in [...granted, noGrant, judgment, revoked])
          id: jsonEncode(storedRecord(id)['history']),
      };

      final dry = h.decisions.backfillAuthorizedState('demo', dryRun: true);
      expect((dry['updated'] as List).toSet(), granted.toSet());
      expect(storedRecord(granted.first)['state'], 'pending');

      final first = h.decisions.backfillAuthorizedState('demo');
      expect((first['updated'] as List).toSet(), granted.toSet());
      for (final id in granted) {
        final rec = storedRecord(id);
        expect(rec['state'], 'authorized_by_owner');
        expect(rec['state_reason'], contains('Authorized by the owner'));
        expect(rec['state_backfilled_at'], isNotNull);
      }
      // Not covered by a live authorization: left exactly as they were.
      expect(storedRecord(noGrant)['state'], 'pending');
      expect(storedRecord(judgment)['state'], 'pending');
      expect(storedRecord(revoked)['state'], 'pending');
      // Authorization records and every history entry are byte-identical.
      expect(grantsFile(), grantsBefore);
      for (final entry in historyBefore.entries) {
        expect(jsonEncode(storedRecord(entry.key)['history']), entry.value);
      }
      // The store no longer reports the authorized ones as pending.
      expect(center.pendingCounts()['demo'], 3);

      final stable = File(
        '${h.config.stateDir}/decisions/demo.json',
      ).readAsStringSync();
      final second = h.decisions.backfillAuthorizedState('demo');
      expect(second['updated'], isEmpty);
      expect(
        File('${h.config.stateDir}/decisions/demo.json').readAsStringSync(),
        stable,
      );
    });
  });

  group('May be out of date', () {
    Future<String> followUp(String after, {required bool accepted}) async {
      final e = h.manager.start(
        'demo',
        'Later run continuing the work.',
        allowRepeat: true,
        follows: after,
      );
      await h.manager.waitFor(e.id, const Duration(seconds: 30));
      final done = h.manager.get(e.id)!;
      await h.completion(done);
      await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': accepted,
        'note': 'Reviewed.',
      });
      return e.id;
    }

    test('a later accepted run that continues the work adds a suggestion '
        'only', () async {
      final id = await raise(direction);
      var d = center.get('demo', id)!;
      expect(d['may_be_out_of_date'], false);
      expect(d['out_of_date_note'], isNull);

      final origin = h.decisions.forProject('demo').single['execution_id'];
      final later = await followUp('$origin', accepted: true);
      d = center.get('demo', id)!;
      expect(d['may_be_out_of_date'], true);
      expect('${d['out_of_date_note']}', contains('may be out of date'));
      expect('${d['out_of_date_note']}', contains('only a suggestion'));
      expect(
        ((d['technical_details'] as Map)['later_accepted_execution']),
        later,
      );
      // Only a suggestion: still open, same actions, nothing closed.
      expect(d['open'], true);
      expect(d['state'], 'pending');
      expect(storedRecord(id)['state'], 'pending');
      expect(
        (d['actions'] as List).map((a) => (a as Map)['outcome']),
        contains('close'),
      );
    });

    test('a later run that is not accepted, or does not continue the work, '
        'adds nothing', () async {
      final id = await raise(direction);
      final origin = '${h.decisions.forProject('demo').single['execution_id']}';
      await followUp(origin, accepted: false);
      expect(center.get('demo', id)!['may_be_out_of_date'], false);

      // An accepted run that does not follow this work.
      final unrelated = await h.run('Unrelated accepted work.');
      await h.completion(unrelated);
      await h.tool('set_review_status', {
        'execution_id': unrelated.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'note': 'Accepted.',
      });
      expect(center.get('demo', id)!['may_be_out_of_date'], false);
    });
  });

  group('Closing from the Mac (local CLI)', () {
    test('the Mac identity goes through the same checks and is recorded as '
        'the Mac, not the Monitor', () async {
      final id = await raise(direction);
      final d = center.get('demo', id)!;
      final close = (d['actions'] as List).cast<Map>().firstWhere(
        (a) => a['outcome'] == 'close',
      );
      // A stale version is refused and nothing is recorded.
      expect(
        () => center.submit(
          'demo',
          id,
          outcome: 'close',
          expectedVersion: 'stale',
          userRequest: 'x',
          caller: const {'channel': 'local_cli'},
          source: 'local_cli',
        ),
        throwsA(isA<DecisionConflict>()),
      );
      expect(storedRecord(id)['state'], 'pending');
      center.submit(
        'demo',
        id,
        outcome: 'close',
        expectedVersion: '${d['version']}',
        confirmation: '${close['confirmation']}',
        userRequest: 'Confirmed on the Mac.',
        caller: const {'channel': 'local_cli'},
        source: 'local_cli',
        comment: 'Retired with its project.',
      );
      final last = (storedRecord(id)['history'] as List).last as Map;
      expect(last['state'], 'closed_by_owner');
      expect(last['reason'], 'Retired with its project.');
      expect(
        ((last['owner_action'] as Map)['identity'] as Map)['channel'],
        'local_cli',
      );
      expect(last['by'], contains('the owner on the Mac'));
      expect(h.decisions.authorizations.forDecision('demo', id), isNull);
    });

    test(
      './bridge decisions close-all lists first, closes exactly that list '
      'with the version, refuses a wrong one, and keeps every record',
      () async {
        final a = await raise(direction);
        final b = await raise('Choose the second direction: C or D.');
        final before = File(
          '${h.config.stateDir}/decisions/demo.json',
        ).readAsStringSync();
        Future<ProcessResult> cli(List<String> args) =>
            Process.run(Platform.resolvedExecutable, [
              'run',
              'bin/bridge_server.dart',
              'decisions',
              ...args,
              '--config',
              h.configPath,
            ]);

        final listed = await cli(['close-all', '--project', 'demo']);
        expect(listed.exitCode, 0, reason: '${listed.stderr}');
        final out = '${listed.stdout}';
        expect(out, contains('"count": 2'));
        expect(out, contains('Nothing was closed'));
        expect(storedRecord(a)['state'], 'pending');
        expect(storedRecord(b)['state'], 'pending');
        final version = RegExp(
          r'--confirm ([0-9a-f]{16})',
        ).firstMatch(out)![1]!;

        final wrong = await cli([
          'close-all',
          '--project',
          'demo',
          '--confirm',
          '0000000000000000',
        ]);
        expect(wrong.exitCode, 2);
        expect('${wrong.stderr}', contains('Nothing was closed'));
        expect(storedRecord(a)['state'], 'pending');

        final done = await cli([
          'close-all',
          '--project',
          'demo',
          '--confirm',
          version,
          '--reason',
          'Project retired.',
        ]);
        expect(done.exitCode, 0, reason: '${done.stderr}');
        for (final id in [a, b]) {
          final stored = storedRecord(id);
          expect(stored['state'], 'closed_by_owner');
          expect(stored['operation'], isNotEmpty);
          expect((stored['history'] as List).length, greaterThan(1));
          expect(
            ((stored['history'] as List).last as Map)['reason'],
            'Project retired.',
          );
        }
        // Nothing was deleted: the file still holds both records plus history.
        final after =
            jsonDecode(
                  File(
                    '${h.config.stateDir}/decisions/demo.json',
                  ).readAsStringSync(),
                )
                as Map;
        expect(
          (after['decisions'] as List).length,
          (jsonDecode(before) as Map)['decisions'].length,
        );
        // A repeat lists nothing and closes nothing.
        final again = await cli(['close-all', '--project', 'demo']);
        expect('${again.stdout}', contains('"count": 0'));
      },
      timeout: const Timeout(Duration(minutes: 4)),
    );
  });

  group('Retired projects and worktrees', () {
    Map<String, Object?> config(List<Map<String, Object?>> projects) => {
      'port': 0,
      'state_dir': h.config.stateDir,
      'auth': {'mode': 'oauth'},
      'claude': {'executable': fakeClaudePath},
      'projects': projects,
    };
    Map<String, Object?> entry(String id, {bool? retired}) => {
      'id': id,
      'name': id,
      'path': h.tp.projectDir,
      'retired': ?retired,
    };

    test('a retired project may keep the worktree an active project now uses; '
        'restoring it is refused until the worktree is free', () {
      final loaded = BridgeConfig.fromJson(
        config([entry('current'), entry('old', retired: true)]),
      );
      expect(loaded.activeProjects.map((p) => p.id), ['current']);
      expect(loaded.project('old')!.retired, isTrue);
      // Either order loads.
      expect(
        BridgeConfig.fromJson(
          config([entry('old', retired: true), entry('current')]),
        ).activeProjects.map((p) => p.id),
        ['current'],
      );
      // Two active projects still may not share a worktree.
      expect(
        () => BridgeConfig.fromJson(config([entry('current'), entry('old')])),
        throwsA(predicate((e) => '$e'.contains('share a worktree'))),
      );
    });
  });

  group('Retired projects', () {
    test('the flag parses as a boolean, defaulting to not retired', () {
      expect(h.config.project('other')!.retired, isFalse);
      expect(h.config.activeProjects.map((p) => p.id), ['demo', 'other']);
      Map<String, Object?> json(Object? retired) => {
        'port': 0,
        'state_dir': h.config.stateDir,
        'auth': {'mode': 'oauth'},
        'claude': {'executable': fakeClaudePath},
        'projects': [
          {
            'id': 'x',
            'name': 'X',
            'path': h.tp.projectDir,
            'retired': ?retired,
          },
        ],
      };
      expect(BridgeConfig.fromJson(json(true)).project('x')!.retired, isTrue);
      expect(BridgeConfig.fromJson(json(false)).project('x')!.retired, isFalse);
      expect(() => BridgeConfig.fromJson(json('yes')), throwsA(anything));
    });

    test(
      'hides the project from the Monitor list, approvals and automation '
      'while its data stays on disk and returns with the flag removed',
      () async {
        // The other project, retired from the start: its data still exists.
        client.close(force: true);
        await server.close();
        await h.shutdown();
        h.dispose();
        await boot(otherExtra: {'retired': true});

        final hidden = await raise(
          'Hidden project choice: A or B?',
          project: 'other',
        );
        final visible = await raise(direction);
        final data = File('${h.config.stateDir}/decisions/other.json');
        final before = data.readAsStringSync();

        expect(h.config.project('other')!.retired, isTrue);
        expect(h.config.activeProjects.map((p) => p.id), ['demo']);
        expect(
          (h.monitor.overview()['projects'] as List).map(
            (p) => (p as Map)['id'],
          ),
          ['demo'],
        );
        expect(center.overview()['pending_count'], 1);
        expect(
          (center.overview()['needs_decision'] as List).map(
            (d) => (d as Map)['id'],
          ),
          [visible],
        );
        expect(center.pendingCounts().keys, ['demo']);
        expect(
          MonitorOwnerActions(
            h.monitor,
            allowLaunch: true,
          ).overview().map((p) => p['project']),
          ['demo'],
        );
        // MCP tools no longer accept it; the Monitor routes do not know it.
        await expectLater(
          h.call('get_project_status', {'project': 'other'}),
          throwsA(isA<ToolError>()),
        );
        final (status, _) = await send(
          'GET',
          '/monitor/api/approvals/other/$hidden',
        );
        expect(status, 404);
        // Behaviour for the other project is unchanged.
        expect(center.get('demo', visible), isNotNull);
        // Nothing was deleted or rewritten.
        expect(data.existsSync(), isTrue);
        expect(data.readAsStringSync(), before);

        // Removing the flag restores it, with its data.
        final json = jsonDecode(File(h.configPath).readAsStringSync()) as Map;
        for (final p in (json['projects'] as List).cast<Map>()) {
          p.remove('retired');
        }
        final restored = BridgeConfig.fromJson(json.cast<String, dynamic>());
        expect(restored.activeProjects.map((p) => p.id), ['demo', 'other']);
        final back = OwnerDecisionCenter(
          UserDecisions(
            ExecutionManager(restored),
            recordOf: h.store.read,
            configPath: h.configPath,
          ),
        );
        expect(back.overview(project: 'other')['pending_count'], 1);
      },
    );
  });
}
