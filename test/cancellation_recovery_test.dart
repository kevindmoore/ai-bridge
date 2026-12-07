import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Cancellation recovery (Cycle 31, 2026-10-27): the owner cancels a
/// running execution, an independent review records needs_correction, and
/// the owner then explicitly authorizes recovery. The cancellation and the
/// review stay recorded as they happened; one corrective successor becomes
/// eligible, and every tool reports the same continuation.
void main() {
  late Harness h;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
    h.autonomy.enable('demo', by: 'test');
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  /// Waits until Claude Code is really running [id] (its process spawned),
  /// so a stop cancels a started run whose evidence is then finalized.
  Future<void> running(String id) async {
    for (var i = 0; i < 200; i++) {
      final e = h.manager.get(id)!;
      if (e.state == ExecutionState.running && e.pid != null) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw StateError('$id never started running');
  }

  Future<String> launch(String text, {String? follows}) async {
    final args = <String, Object?>{
      'assignment': text,
      'follows_execution_id': ?follows,
    };
    final out = follows == null && !h.autonomy.enabled('demo')
        ? await h.tools.runOwnerTask({
            'project': 'demo',
            'objective': 'Test objective',
            'acceptance_criteria': 'Test acceptance criteria',
            'shown_to_user': true,
            ...args,
          })
        : await h.call('run_claude_task', args);
    return out.structured['execution_id'] as String;
  }

  Future<ToolOutput> correct(String text, String follows) =>
      h.call('run_claude_task', {
        'assignment': text,
        'follows_execution_id': follows,
        'continuation_kind': 'correction',
        'correction_reason': 'Reconcile the cancelled cycle\'s partial work.',
      });

  Future<Map<String, Object?>> pending([String source = 'conversation']) =>
      h.tool('get_pending_handoff', {'project': 'demo', 'source': source});

  Object? tokenOf(Map<String, Object?> p) =>
      (p['review_coordination'] as Map?)?['review_token'];

  Future<Map<String, Object?>> authorize(Execution e, {String? words}) =>
      h.tool('authorize_cancelled_execution_recovery', {
        'project': 'demo',
        'execution_id': e.id,
        'user_request': words ?? 'Recover the cancelled cycle and run it.',
      });

  Matcher refused(String why) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(why)),
  );

  /// An accepted cycle, then a running successor the owner cancels with
  /// stop_claude_task, then the independent MCP-event review of the
  /// partial work (needs_correction, no user decision).
  Future<Execution> cancelledAndReviewed() async {
    final a = await finish(await launch('Cycle 30: accepted routine work.'));
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    final b = await launch(
      'Cycle 31: long routine work. MODE=sleep please.',
      follows: a.id,
    );
    await running(b);
    await h.call('stop_claude_task', {'execution_id': b});
    final cancelled = await finish(b);
    expect(cancelled.state, ExecutionState.cancelled);
    final review = await pending('mcp_event');
    expect(review['action'], 'review');
    await h.call('set_review_status', {
      'execution_id': b,
      'status': 'needs_correction',
      'acceptance_met': false,
      'user_decision_required': false,
      'open_issues': ['reconcile STATUS with the cancellation'],
      'review_token': tokenOf(review),
    });
    return h.manager.get(b)!;
  }

  Map<String, Object?> continuationOf(Map<String, Object?> d) =>
      (d['continuation'] as Map).cast<String, Object?>();

  test('1-12. Cycle 31: cancel, review, explicit owner recovery, exactly '
      'one corrective successor, restart, records unchanged', () async {
    final b = await cancelledAndReviewed();
    final reviewBefore = jsonEncode(h.store.read(b)!['review']);
    final metaBefore = File('${b.dir}/meta.json').readAsStringSync();

    // The exact Cycle 31 sequence: handoff needs_user, resume, propose,
    // launch refused. (Before the fix this was a dead end: nothing could
    // ever lift the refusal.)
    final first = await pending('mcp_event');
    expect(first['action'], 'needs_user');
    final resumed = await h.tool('resume_automation', {
      'project': 'demo',
      'user_request': 'Please execute the recovery assignment now.',
    });
    final proposal = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'assignment': 'Recover cancelled Cycle 31 and reconcile its STATUS.',
      'objective': 'Recover Cycle 31',
      'acceptance_criteria': 'Partial work reconciled; STATUS accurate.',
    });
    await expectLater(
      correct('Recover cancelled Cycle 31 and reconcile its STATUS.', b.id),
      refused('cancelled'),
    );
    expect(h.manager.recent('demo'), hasLength(2));

    // 1-3. Cancellation stops automatic continuation; every answer names
    // the owner's recovery decision, not a generic "needs the user". Resume
    // never lifts it, and the proposal shows its real eligibility.
    final blocked = continuationOf(first);
    expect(blocked['authorized'], isFalse);
    expect(blocked['authorization'], 'owner_recovery_required');
    expect(blocked['state'], 'blocked');
    expect(blocked['blocked_because'], contains('cancelled by the owner'));
    expect(
      first['instructions'],
      contains('authorize_cancelled_execution_recovery'),
    );
    expect(
      (resumed['checks'] as Map)['continuation'],
      containsPair('authorization', 'owner_recovery_required'),
    );
    expect(proposal['launch_eligible'], isFalse);
    expect(proposal['launch_blocked_because'], contains('cancelled by'));
    await expectLater(
      correct('Recover cancelled Cycle 31 and reconcile its STATUS.', b.id),
      refused('authorize_cancelled_execution_recovery'),
    );

    // 4-5. The owner's explicit recovery authorization, recorded durably.
    final auth = await authorize(b);
    expect(auth['state'], 'authorized');
    expect(auth['unchanged'], isFalse);
    expect(auth['execution_id'], b.id);
    expect(
      File('${h.config.stateDir}/recovery/demo.json').existsSync(),
      isTrue,
    );
    // Duplicate authorization requests are idempotent.
    final again = await authorize(b, words: 'Yes, recover it, I said so.');
    expect(again['unchanged'], isTrue);
    expect(again['authorized_at'], auth['authorized_at']);

    // 6-7. Every tool now agrees: correction authorized and ready.
    final ready = await pending('mcp_event');
    expect(ready['action'], 'start_correction_cycle');
    final c = continuationOf(ready);
    expect(c['authorized'], isTrue);
    expect(c['kind'], 'correction');
    expect(c['authorization'], 'owner_recovery_authorized');
    expect(c['state'], 'ready');
    expect(c['planned'], containsPair('eligible', true));
    final status = await h.tool('get_automation_status', {'project': 'demo'});
    expect(continuationOf(status)['authorized'], isTrue);
    final summary = await h.tool('get_execution_summary', {
      'execution_id': b.id,
    });
    expect(continuationOf(summary)['authorized'], isTrue);
    final reproposed = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'assignment': 'Recover cancelled Cycle 31 and reconcile its STATUS.',
      'objective': 'Recover Cycle 31',
      'acceptance_criteria': 'Partial work reconciled; STATUS accurate.',
    });
    expect(reproposed['launch_eligible'], isTrue);
    expect(reproposed['launch_blocked_because'], isNull);

    // 8-9. Exactly one correction launches; concurrent and repeated
    // launches return that successor and start nothing else.
    const text = 'Recover cancelled Cycle 31 and reconcile its STATUS.';
    final outs = await Future.wait([correct(text, b.id), correct(text, b.id)]);
    final ids = {for (final o in outs) o.structured['execution_id']};
    expect(ids, hasLength(1));
    expect(
      outs.where((o) => o.structured['already_started'] == true),
      hasLength(1),
    );
    final successor = ids.single as String;
    expect(h.manager.get(successor)!.followsExecutionId, b.id);
    expect(
      h.manager.get(successor)!.continuation?['owner_recovery'],
      isNotNull,
    );
    await expectLater(
      correct('A different second correction of Cycle 31.', b.id),
      refused(successor),
    );
    expect(h.manager.recent('demo'), hasLength(3));
    final launched = continuationOf(await pending());
    expect(launched['state'], 'launched');
    expect(launched['successor'], successor);
    expect((await authorize(b))['state'], 'used');

    // 10. A restart restores neither the cancellation blocker nor a second
    // eligibility.
    await finish(successor);
    await h.restart();
    final afterRestart = await h.tool('get_execution_summary', {
      'execution_id': b.id,
    });
    expect(continuationOf(afterRestart)['successor'], successor);
    await expectLater(
      correct('Recover cancelled Cycle 31 once more.', b.id),
      refused(successor),
    );

    // 11. The cancellation and its review are unchanged historical facts.
    final kept = h.manager.get(b.id)!;
    expect(kept.state, ExecutionState.cancelled);
    expect(File('${b.dir}/meta.json').readAsStringSync(), metaBefore);
    expect(jsonEncode(h.store.read(kept)!['review']), reviewBefore);
    expect(
      (h.store.read(kept)!['recovery'] as Map)['classification'],
      'cancelled_by_user',
    );
  });

  test('restart between authorization and launch keeps the recovery; '
      'authorization before the review waits for the review', () async {
    final a = await finish(await launch('Accepted routine cycle first.'));
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    final b = await launch('Long cycle. MODE=sleep please.', follows: a.id);
    await running(b);
    // A proposal cannot bind to an unfinished/unreviewed predecessor.
    await expectLater(
      h.tool('propose_next_assignment', {
        'project': 'demo',
        'assignment': 'The cycle after the long one, proposed early.',
        'objective': 'Next cycle',
        'acceptance_criteria': 'Whatever the long cycle leaves.',
      }),
      throwsA(isA<ToolError>()),
    );
    await h.call('stop_claude_task', {'execution_id': b});
    final e = await finish(b);
    // That proposal predates the cancellation: it is not the recovery's
    // assignment and carries no eligibility.
    expect(continuationOf(await pending('local_cli'))['planned'], isNull);
    // Cancellation before review: recovery may be authorized, but the
    // independent review still comes first.
    await authorize(e);
    final early = await pending('mcp_event');
    expect(early['action'], 'review');
    expect(continuationOf(early)['blocked_because'], contains('review'));
    await h.call('set_review_status', {
      'execution_id': b,
      'status': 'needs_correction',
      'acceptance_met': false,
      'review_token': tokenOf(early),
    });
    await h.restart();
    final p = await pending('mcp_event');
    expect(p['action'], 'start_correction_cycle');
    expect(continuationOf(p)['authorization'], 'owner_recovery_authorized');
    // Repeated event delivery during recovery changes nothing.
    final ev = await h.tool('get_completion_event', {
      'event_id': eventIdFor(b),
    });
    expect((ev['next'] as Map)['action'], 'start_correction_cycle');
    final s = (await correct(
      'Correct the cancelled cycle after restart.',
      b,
    )).structured['execution_id'];
    await h.manager.waitFor('$s', const Duration(seconds: 30));
  });

  test('stale and out-of-scope authorizations are refused', () async {
    final a = await finish(await launch('Accepted cycle, never cancelled.'));
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    // Not cancelled: nothing to recover.
    await expectLater(authorize(a), refused('was not cancelled'));
    final b = await launch('Long cycle. MODE=sleep please.', follows: a.id);
    await running(b);
    await h.call('stop_claude_task', {'execution_id': b});
    final e = await finish(b);
    // The owner's own words are required.
    await expectLater(
      h.call('authorize_cancelled_execution_recovery', {
        'project': 'demo',
        'execution_id': b,
        'user_request': 'ok',
      }),
      refused('own words'),
    );
    // A later execution (one the user started locally, following nothing)
    // makes the cancelled one stale.
    final later = await h.run('A local run after the cancellation.');
    await h.completion(later);
    await expectLater(authorize(e), refused('not the latest'));
    // A cancelled execution the user already continued by hand (autonomy
    // off) cannot be authorized afterwards.
    h.autonomy.disable('demo', by: 'test');
    final c = await launch('Another long cycle. MODE=sleep please.');
    await running(c);
    await h.call('stop_claude_task', {'execution_id': c});
    final cancelled = await finish(c);
    // Simulate an existing legacy/manual successor record; new MCP launches
    // require exact approval and separate cancellation recovery.
    final legacy = h.manager.start(
      'demo',
      'A legacy manual continuation record.',
      follows: cancelled.id,
    );
    await finish(legacy.id);
    await expectLater(authorize(cancelled), refused('already continued'));
    expect(
      Directory('${h.config.stateDir}/recovery').existsSync() &&
          File('${h.config.stateDir}/recovery/demo.json').existsSync(),
      isFalse,
    );
  });

  test('recovery never authorizes a protected operation or a decision the '
      'review left to the owner', () async {
    final a = await finish(await launch('Accepted cycle before the stop.'));
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    final b = await launch('Long cycle. MODE=sleep please.', follows: a.id);
    await running(b);
    // The owner stops automation AND (separately) cancels this execution.
    await h.call('stop_automation', {'project': 'demo'});
    expect(h.manager.get(b)!.state, ExecutionState.running);
    await h.call('stop_claude_task', {'execution_id': b});
    final e = await finish(b);
    await authorize(e);
    // Stopped automation still wins: recovery is not a resume.
    final stopped = await pending('mcp_event');
    // Review is never blocked by the stop; nothing may start.
    expect(stopped['action'], 'review');
    expect(continuationOf(stopped)['automation_control'], 'stopped');
    expect(continuationOf(stopped)['authorized'], isFalse);
    await h.tool('resume_automation', {
      'project': 'demo',
      'user_request': 'Resume automation for the demo project.',
    });
    final review = await pending('mcp_event');
    expect(review['action'], 'review');
    await h.call('set_review_status', {
      'execution_id': b,
      'status': 'needs_correction',
      'acceptance_met': false,
      'user_decision_required': true,
      'decision_kind': 'judgment',
      'decision_operation': 'a domain rules interpretation',
      'review_token': tokenOf(review),
    });
    // The judgment decision still needs the owner's own decision.
    final p = await pending();
    expectScopedDecision(p);
    await expectLater(
      correct('Correct the cancelled cycle anyway.', b),
      refused('user decision'),
    );
    expect(h.manager.recent('demo'), hasLength(2));
  });

  test('the monitor names cancellation and recovery stages', () async {
    final b = await cancelledAndReviewed();
    Future<Map> next() async {
      final s = await h.monitor.summary(b);
      return ((s['delivery'] as Map)['stages'] as List).cast<Map>().firstWhere(
        (x) => x['id'] == 'next',
      );
    }

    expect((await next())['state'], 'owner_recovery_required');
    expect((await next())['detail'], contains('cancelled by the owner'));
    await authorize(b);
    expect((await next())['state'], 'authorized');
    final s = (await correct(
      'Recover cancelled Cycle 31 for the monitor.',
      b.id,
    )).structured['execution_id'];
    expect((await next())['state'], 'launched');
    expect((await next())['detail'], contains('$s'));
    await h.manager.waitFor('$s', const Duration(seconds: 30));
  });
}
