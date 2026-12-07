import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/execution/milestone_identity.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Automation control (enabled / paused / stopped) and execution control
/// (one exact execution) are independent: Stop Automation never cancels,
/// Stop Execution never changes the automation state, queued work is held
/// rather than cancelled, and the engineering milestone identity is
/// explicit or unambiguous, never invented.
final _cycle = RegExp(r'\bcycle\s+#?(\d{1,4})\b', caseSensitive: false);
int? _infer(String? t) => MilestoneIdentity.inferNumber(t, _cycle);

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<String> launch(
    String text, {
    Map<String, Object?> extra = const {},
  }) async {
    final out = await h.call('run_claude_task', {'assignment': text, ...extra});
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

  Matcher refusedWith(String text) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(text)),
  );

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  test('1. Stop Automation with no execution is idempotent and keeps the '
      'first actor', () async {
    final a = await h.automation.stop('demo', by: 'first');
    expect(a['state'], 'stopped');
    expect(a['active_execution'], isNull);
    final b = await h.automation.stop('demo', by: 'second');
    expect(b['already_stopped'], isTrue);
    expect(b['by'], 'first');
    expect(b['at'], a['at']);
    expect(h.manager.recent('demo'), isEmpty);
  });

  for (final mode in ['stop', 'pause']) {
    test('${mode == 'stop' ? '2' : '3'}. ${mode == 'stop' ? 'Stop' : 'Pause'} '
        'Automation while running never cancels the execution', () async {
      final id = await launch('Running during $mode. MODE=replay');
      await running(id);
      if (mode == 'stop') {
        await h.automation.stop('demo', by: 'test');
      } else {
        h.automation.pause('demo', by: 'test');
      }
      final e = h.manager.get(id)!;
      expect(e.cancelRequested, isFalse);
      expect(e.cancellation, isNull);
      await h.manager.waitFor(id, const Duration(seconds: 30));
      expect(h.manager.get(id)!.state, ExecutionState.completed);
      expect(
        h.automation.stateOf('demo'),
        mode == 'stop' ? 'stopped' : 'paused',
      );
      await expectLater(
        launch('No successor while ${mode}ed, please.'),
        refusedWith(mode == 'stop' ? 'STOPPED' : 'PAUSED'),
      );
    });
  }

  test('4. Resume after a completed execution starts nothing and does not '
      'duplicate a successor', () async {
    final a = await finish(await launch('Completed before stop. MODE=edit'));
    await h.automation.stop('demo', by: 'test');
    final r = await h.automation.resume(
      'demo',
      by: 'test',
      userRequest: 'Resume Acme App automation please.',
    );
    expect(r['state'], 'enabled');
    expect(r['started_anything'], isFalse);
    expect(r['released_held_executions'], isEmpty);
    expect(h.manager.recent('demo'), hasLength(1));
    expect(h.manager.get(a.id)!.state, ExecutionState.completed);
  });

  for (final state in ['enabled', 'paused', 'stopped']) {
    test('${{'enabled': '5', 'paused': '6', 'stopped': '7'}[state]}. Stop '
        'Execution while automation is $state cancels only that execution '
        'and leaves the automation state alone', () async {
      // Start the work first: a paused/stopped project cannot start any.
      final id = await launch('Cancel me while $state. MODE=sleep please.');
      await running(id);
      if (state == 'paused') h.automation.pause('demo', by: 'test');
      if (state == 'stopped') await h.automation.stop('demo', by: 'test');
      final before = h.automation.read('demo')['state'];
      final e = await h.automation.cancelExecution(
        id,
        by: 'owner test',
        reason: 'Owner asked.',
      );
      expect(e.state, ExecutionState.cancelled);
      expect(h.automation.read('demo')['state'], before);
      expect(e.cancellation, isNotNull);
      expect(e.cancellation!['by'], 'owner test');
      expect(e.cancellation!['target'], id);
      expect(e.cancellation!['reason'], 'Owner asked.');
      expect(e.cancellation!['at'], isNotNull);
      expect(File(e.evidencePath).existsSync(), isTrue);
      // Idempotent: a repeat changes nothing.
      final again = await h.automation.cancelExecution(id, by: 'someone else');
      expect(again.cancellation!['by'], 'owner test');
      // Nothing restarts it: same prompt is refused, even once enabled.
      await h.automation.resume(
        'demo',
        by: 'test',
        userRequest: 'resume please',
      );
      await expectLater(
        launch('Cancel me while $state. MODE=sleep please.'),
        refusedWith('cancelled by the owner'),
      );
      expect(h.manager.recent('demo'), hasLength(1));
    });
  }

  test('8. Stop Automation while a task is queued holds it, never cancels '
      'it, and Resume releases it once', () async {
    final id = await launch('Queued when stop arrives. MODE=sleep please.');
    expect(h.manager.get(id)!.state, ExecutionState.queued);
    await h.automation.stop('demo', by: 'test');
    for (var i = 0; i < 400 && h.manager.get(id)!.heldReason == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    final e = h.manager.get(id)!;
    expect(e.state, ExecutionState.queued);
    expect(e.cancelRequested, isFalse);
    expect(e.pid, isNull);
    final s = h.automation.controlSummary('demo');
    expect(s['held_executions'], [id]);
    expect(s['notice'], contains('held'));
    final r1 = await h.automation.resume(
      'demo',
      by: 'test',
      userRequest: 'resume please',
    );
    final r2 = await h.automation.resume(
      'demo',
      by: 'test',
      userRequest: 'resume please',
    );
    expect(r1['released_held_executions'], [id]);
    expect(r2['released_held_executions'], isEmpty);
    await running(id);
    expect(h.manager.recent('demo'), hasLength(1), reason: 'no duplicate');
    await h.automation.cancelExecution(id, by: 'cleanup');
  });

  test(
    '8b. cancelling a held queued task is explicit and kills nothing',
    () async {
      final id = await launch('Held then cancelled. MODE=sleep please.');
      await h.automation.stop('demo', by: 'test');
      for (var i = 0; i < 400 && h.manager.get(id)!.heldReason == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      final e = await h.automation.cancelExecution(id, by: 'owner');
      expect(e.state, ExecutionState.cancelled);
      expect(e.pid, isNull);
      expect(h.automation.stateOf('demo'), 'stopped');
    },
  );

  test('10. duplicate Stop requests are safe', () async {
    final id = await launch('Running through duplicate stops. MODE=sleep');
    await running(id);
    await Future.wait([
      for (var i = 0; i < 4; i++) h.automation.stop('demo', by: 'dup$i'),
    ]);
    expect(h.manager.get(id)!.state, ExecutionState.running);
    await Future.wait([
      for (var i = 0; i < 3; i++) h.automation.cancelExecution(id, by: 'o$i'),
    ]);
    expect(h.manager.get(id)!.state, ExecutionState.cancelled);
    expect(h.automation.stateOf('demo'), 'stopped');
    final history = h.automation.read('demo')['owner_cancellations'] as List;
    expect(history, hasLength(1));
    expect((history.single as Map)['by'], 'o0');
    expect(h.manager.get(id)!.cancellation!['by'], 'o0');
  });

  test('11/15. completion, duplicate completion events and independent '
      'review all work while stopped, and start nothing', () async {
    final id = await launch('Finishes while stopped. MODE=replay');
    await running(id);
    await h.automation.stop('demo', by: 'test');
    final e = await finish(id);
    expect(e.state, ExecutionState.completed);
    // Duplicate / delayed completion processing changes nothing.
    final r1 = await h.store.record(e);
    final r2 = await h.store.record(e);
    expect(r2!['recorded_at'], r1!['recorded_at']);
    for (var i = 0; i < 3; i++) {
      final ho = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect(ho['action'], anyOf('review', 'wait'));
      expect(h.automation.stateOf('demo'), 'stopped');
    }
    await h.call('set_review_status', {
      'execution_id': id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    expect(h.store.reviewOf(e)['status'], 'reviewed');
    expect(h.automation.stateOf('demo'), 'stopped');
    expect(h.manager.recent('demo'), hasLength(1));
    final s = h.automation.controlSummary('demo');
    expect(s['latest_review'], isNot('pending'));
    expect(s['next_action'], 'Automation stopped');
  });

  test('12/13. a restart keeps a stop and a still-running execution', () async {
    final id = await launch('Survives a restart while stopped. MODE=sleep');
    await running(id);
    await h.automation.stop('demo', by: 'test');
    await h.restart();
    expect(h.automation.stateOf('demo'), 'stopped');
    final e = h.manager.get(id)!;
    expect(e.cancelRequested, isFalse);
    expect(e.state, isNot(ExecutionState.cancelled));
    await expectLater(launch('After restart, please.'), refusedWith('STOPPED'));
    if (isActive(e.state)) {
      await h.automation.cancelExecution(id, by: 'cleanup');
    }
  });

  test('14. owner-cancelled work reports recovery needs authorization and '
      'is not relaunched', () async {
    final id = await launch('Owner cancels this. MODE=sleep please.');
    await running(id);
    await h.call('stop_claude_task', {'execution_id': id});
    final s = h.automation.controlSummary('demo');
    expect(
      s['notice'],
      'Execution cancelled by owner. Recovery requires '
      'explicit authorization.',
    );
    expect(s['next_action'], 'Recovery needs explicit authorization');
    expect(h.automation.stateOf('demo'), 'enabled', reason: 'unchanged');
    await expectLater(
      launch('Owner cancels this. MODE=sleep please.'),
      refusedWith('cancelled by the owner'),
    );
  });

  test(
    '16. correction identity is separate from milestone numbering',
    () async {
      final id = await launch(
        'Milestone work. MODE=edit',
        extra: {'milestone_number': 79, 'milestone_name': 'Native embedding'},
      );
      final a = await finish(id);
      expect(a.milestoneNumber, 79);
      expect(
        MilestoneIdentity.of(a, h.manager.get, noun: 'Cycle').label,
        'Cycle 79',
      );
      // Pure resolution of corrections and a later non-correction.
      Execution mk(String i, {String? follows, String? kind, int? attempt}) =>
          Execution(
              id: i,
              projectId: 'demo',
              dir: a.dir,
              createdAt: DateTime.now().toUtc(),
              promptSha256: i,
              promptChars: 1,
              sessionMode: 'continue',
            )
            ..followsExecutionId = follows
            ..correctionAttempt = attempt
            ..continuation = kind == null ? null : {'kind': kind};
      final byId = <String, Execution>{a.id: a};
      final c1 = mk('c1', follows: a.id, kind: 'correction');
      byId['c1'] = c1;
      final c2 = mk('c2', follows: 'c1', kind: 'correction');
      byId['c2'] = c2;
      final next = mk('n1', follows: 'c2', kind: 'next');
      expect(
        MilestoneIdentity.of(c1, (String i) => byId[i], noun: 'Cycle').label,
        'Cycle 79 — Correction 1',
      );
      expect(
        MilestoneIdentity.of(c2, (String i) => byId[i], noun: 'Cycle').label,
        'Cycle 79 — Correction 2',
      );
      final n = MilestoneIdentity.of(
        next,
        (String i) => byId[i],
        noun: 'Cycle',
      );
      expect(n.number, isNull, reason: 'a successor never inherits the number');
      expect(n.label, 'n1');
    },
  );

  test('17. missing or ambiguous legacy cycle metadata is never guessed', () {
    expect(_infer('Cycle 78: native embedding'), 78);
    expect(_infer('Cycle 78 follows Cycle 77'), isNull);
    expect(_infer('Cycle 5 then cycle 5 again'), 5);
    expect(_infer('No numbering here'), isNull);
    expect(_infer(null), isNull);
    expect(_infer('Bicycle 12 repair'), isNull);
  });

  test('18. Monitor and ChatGPT report the same control facts', () async {
    final id = await launch('Running for consistency. MODE=sleep please.');
    await running(id);
    await h.automation.stop('demo', by: 'test');
    h.monitor.automation = h.automation;
    final viaTool = await h.tool('get_automation_status', {'project': 'demo'});
    final viaMonitor = (h.monitor.overview()['projects'] as List)
        .cast<Map>()
        .firstWhere((p) => p['id'] == 'demo')['control'];
    expect(viaMonitor, viaTool['control']);
    final c = viaTool['control'] as Map;
    expect(c['automation_state'], 'stopped');
    expect((c['current_execution'] as Map)['id'], id);
    expect(
      c['notice'],
      'Automation stopped. The current execution '
      'continues. No successor will start automatically.',
    );
    await h.automation.cancelExecution(id, by: 'cleanup');
  });
}
