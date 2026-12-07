import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

/// The flood of 2026-10-29: 23 completions were reviewed and continued by
/// the MCP Events automation while the displays slept, and each left a
/// local report owed; on wake, all were replayed into the owner's
/// conversation. Queued notifications are now reconciled against the
/// current project state: history is superseded (kept, never sent), and
/// only a current owner decision or an unreported current state goes out.
void main() {
  late Harness h;
  late FakeMac mac;
  late String state;
  ChatgptHandoffAgent? agent;

  setUp(() async {
    h = await Harness.create();
    state = h.config.stateDir;
    mac = FakeMac();
    ChatgptHandoffAgent.enable(
      state,
      HandoffSettings(conversationUrl: handoffUrl),
      by: 'test',
    );
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
  });
  tearDown(() async {
    await agent?.stop();
    agent = null;
    await h.shutdown();
    h.dispose();
  });

  Future<void> startAgent() async {
    agent = ChatgptHandoffAgent(
      state,
      settings: HandoffSettings(conversationUrl: handoffUrl),
      channel: ChromeChat(
        helper: '/nonexistent',
        conversationUrl: handoffUrl,
        windows: mac,
        runHelper: mac.helper,
        readyTimeout: const Duration(milliseconds: 200),
        poll: const Duration(milliseconds: 10),
      ),
      retryDelays: const [Duration(milliseconds: 50)],
      sessionRecheck: const Duration(milliseconds: 100),
      notify: (title, message) async {},
      log: (_) {},
    );
    await agent!.start();
  }

  Future<Map<String, Object?>> until(
    String id,
    bool Function(Map<String, Object?> r) ok,
  ) async {
    for (var i = 0; i < 600; i++) {
      final r = agent!.record(id);
      if (r != null && ok(r)) return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return agent!.record(id) ?? {};
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 500));

  /// The MCP Events automation: claims, reviews with its token, and (when
  /// it may) launches the one successor, as the cloud run does.
  Future<Map<String, Object?>> cloudReview(
    Execution e, {
    bool decision = false,
  }) async {
    final p = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
    expect(p['action'], 'review', reason: '${p['instructions']}');
    return h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      if (decision) ...{
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': 'Choose the next ranking experiment.',
      },
      'review_token': (p['review_coordination'] as Map)['review_token'],
    });
  }

  /// Twenty cycles complete while the Mac is locked and Chrome is closed;
  /// each is reviewed in the cloud and continued.
  Future<List<Execution>> twentyCloudCycles({bool reportLast = true}) async {
    final out = <Execution>[];
    String? prev;
    for (var i = 1; i <= 20; i++) {
      final e = prev == null
          ? await h.run('Cycle $i of the night.')
          : h.manager.start('demo', 'Cycle $i of the night.', follows: prev);
      await h.manager.waitFor(e.id, const Duration(seconds: 30));
      final done = h.manager.get(e.id)!;
      await h.completion(done);
      await until(eventIdFor(e.id), (r) => r['state'] == 'waiting');
      await cloudReview(done);
      if (i < 20 || reportLast) {
        await h.tool('record_owner_report', {
          'execution_id': e.id,
          'summary': 'Cycle $i accepted; continued.',
        });
      }
      out.add(done);
      prev = e.id;
    }
    return out;
  }

  int states(String s) => agent!.records().where((r) => r['state'] == s).length;

  test('twenty locked-Mac cycles: on return nothing old is replayed; a '
      'restart recreates nothing', () async {
    mac
      ..locked = true
      ..chrome = false;
    await startAgent();
    final runs = await twentyCloudCycles();
    // Back home: unlocked, Chrome running.
    mac
      ..locked = false
      ..chrome = true;
    await agent!.scan();
    await settle();
    expect(
      mac.submitted,
      isEmpty,
      reason:
          'every report is history or '
          'already posted in the Work chat',
    );
    expect(states('superseded'), 20);
    final last = agent!.record(eventIdFor(runs.last.id))!;
    expect('${last['reason']}', contains('Work chat'));
    final first = agent!.record(eventIdFor(runs.first.id))!;
    expect('${first['reason']}', contains('already continued as'));
    // Restart: no old actionable notification comes back.
    await agent!.stop();
    await startAgent();
    await agent!.scan();
    await settle();
    expect(mac.submitted, isEmpty);
    expect(states('superseded'), 20);
  }, timeout: const Timeout.factor(4)); // Twenty Claude processes.

  test('only the current state is reported: the latest cycle without a Work '
      'report gets one message; history stays silent', () async {
    mac.locked = true;
    await startAgent();
    final runs = await twentyCloudCycles(reportLast: false);
    mac.locked = false;
    final r = await until(
      eventIdFor(runs.last.id),
      (r) => r['state'] == 'delivered' || r['state'] == 'acknowledged',
    );
    expect(r['notification'], 'report');
    await settle();
    expect(mac.submitted, hasLength(1));
    expect(mac.submitted.single, contains(runs.last.id));
    expect(states('superseded'), 19);
  });

  test('a current owner decision stays actionable; a resolved historical '
      'decision is suppressed', () async {
    mac.locked = true;
    await startAgent();
    // An earlier cycle needed the owner, who decided; it was continued.
    final a = await h.run('Cycle with a decision the owner resolved.');
    await h.completion(a);
    await until(eventIdFor(a.id), (r) => r['state'] == 'waiting');
    final old = await cloudReview(a, decision: true);
    await h.call('resolve_user_decision', {
      'decision_id': old['decision_id'],
      'user_request': 'I choose the first ranking experiment.',
    });
    final b = h.manager.start('demo', 'The decided experiment.', follows: a.id);
    await h.manager.waitFor(b.id, const Duration(seconds: 30));
    await h.completion(h.manager.get(b.id)!);
    await until(eventIdFor(b.id), (r) => r['state'] == 'waiting');
    // The latest cycle needs a decision now, also reported in the Work chat.
    final now = await cloudReview(h.manager.get(b.id)!, decision: true);
    await h.tool('record_owner_report', {
      'execution_id': b.id,
      'summary': 'Accepted; owner decision required.',
      'decision_id': now['decision_id'],
    });
    mac.locked = false;
    await until(eventIdFor(b.id), (r) => r['submitted'] == true);
    await settle();
    expect(mac.submitted, hasLength(1));
    expect(
      mac.submitted.single,
      contains('OWNER APPROVAL REQUIRED: decision ${now['decision_id']}'),
    );
    expect(mac.submitted.single, isNot(contains('${old['decision_id']}')));
    expect(agent!.record(eventIdFor(a.id))!['state'], 'superseded');
  });

  test('delayed and duplicate events never start a second successor', () async {
    h.autonomy.enable('demo', by: 'test');
    final a = await h.run('Cycle before a duplicated event.');
    await h.completion(a);
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    Future<Map<String, Object?>> launch() async =>
        (await h.call('run_claude_task', {
          'assignment': 'The one successor of the cycle, routine work.',
          'follows_execution_id': a.id,
          'objective': 'Routine work.',
          'acceptance_criteria': 'Tests pass.',
          'shown_to_user': true,
        })).structured;
    final first = await launch();
    final again = await launch();
    expect(again['already_started'], isTrue);
    expect(again['execution_id'], first['execution_id']);
    expect(
      h.manager.recent('demo').where((x) => x.followsExecutionId == a.id),
      hasLength(1),
    );
  });

  group('standing authorization of routine development operations', () {
    Future<String> protectedDecision(String operation) async {
      final e = await h.run('Cycle that asks for an operation.');
      await h.completion(e);
      final out = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': operation,
      });
      return out['decision_id'] as String;
    }

    Future<Map<String, Object?>> apply(String id, String category) =>
        h.tool('apply_standing_authorization', {
          'decision_id': id,
          'category': category,
          'reason': 'Only the project\'s own development server restart.',
        });

    test('a restart of the project\'s own development server is covered; '
        'development continues', () async {
      h.autonomy.enable('demo', by: 'test');
      final id = await protectedDecision(
        'Gracefully stop only the existing Acme App development server, '
        'relaunch that development server with the new flags, and rerun '
        'the smoke checks once.',
      );
      expectScopedDecision(
        await h.tool('get_pending_handoff', {'source': 'conversation'}),
      );
      final d = await apply(id, 'project_dev_services');
      expect(d['state'], 'covered_by_standing_authorization');
      final next = await h.tool('get_pending_handoff', {
        'source': 'conversation',
      });
      expect(
        next['action'],
        'start_next_cycle',
        reason: '${next['instructions']}',
      );
    });

    test('an unrelated process termination is refused', () async {
      final id = await protectedDecision(
        'Kill the unrelated Xcode and Simulator processes, then restart the '
        'development server.',
      );
      await expectLater(
        apply(id, 'project_dev_services'),
        throwsA(isA<ToolError>()),
      );
    });

    test('production database and source-authority changes still need the '
        'owner', () async {
      for (final op in [
        'Run the production database migration after the development server restart.',
        'Publish source authority after the development server restart.',
        'Restart the production server after the development server update.',
      ]) {
        final id = await protectedDecision(op);
        await expectLater(
          apply(id, 'project_dev_services'),
          throwsA(isA<ToolError>()),
          reason: op,
        );
      }
    });

    test(
      'an operation that does not match its category stays pending',
      () async {
        final id = await protectedDecision(
          'Rebuild the release candidate archive for TestFlight.',
        );
        await expectLater(
          apply(id, 'project_dev_services'),
          throwsA(isA<ToolError>()),
        );
      },
    );
  });
}
