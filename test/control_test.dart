import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The user's control over automation on an isolated demo project (fake
/// `claude` that really runs as a process tree): prompt visibility, pause,
/// stop (including a stop racing a launch), resume, persistence across
/// restarts and protection against runaway or duplicate launches.
void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  bool alive(int pid) {
    final r = Process.runSync('ps', ['-o', 'stat=', '-p', '$pid']);
    final s = (r.stdout as String).trim();
    return r.exitCode == 0 && s.isNotEmpty && !s.startsWith('Z');
  }

  Future<String> launch(
    String text, {
    Map<String, Object?> extra = const {},
  }) async {
    final args = {
      'project': 'demo',
      'assignment': text,
      'objective': 'Test objective',
      'acceptance_criteria': 'Test acceptance criteria',
      'shown_to_user': true,
      ...extra,
    };
    final out = h.batches.active('demo') != null
        ? await h.call('run_claude_task', args)
        : await h.tools.runOwnerTask(args);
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

  test('1. every launched prompt is recorded in full and retrievable', () async {
    final long =
        'Implement the change described here. ${'Detail line. ' * 900}MODE=edit';
    final id = await launch(
      long,
      extra: {
        'objective': 'Add the feature',
        'acceptance_criteria': 'Tests pass; STATUS.md updated',
      },
    );
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final p = await h.tool('get_current_prompt', {'execution_id': id});
    expect(p['prompt'], long.trim());
    expect(p['prompt_chars'], long.trim().length);
    expect(p['objective'], 'Add the feature');
    expect(p['acceptance_criteria'], 'Tests pass; STATUS.md updated');
    // Persisted with the execution: still there after a restart.
    await h.restart();
    expect(
      ControlTools.currentPrompt(h.manager.get(id)!)['prompt'],
      long.trim(),
    );
  });

  test(
    '2. visibility is required, but the bridge cannot see ChatGPT messages',
    () async {
      // The integration cannot read or post ChatGPT messages, so it cannot
      // prove a prompt was shown there; it enforces the declaration instead.
      final defs = {for (final d in h.tools.definitions()) d['name']: d};
      expect(defs['run_claude_task']!['description'], contains('complete'));
      expect(
        serverInstructions,
        contains('never launch work the user cannot read'),
      );
      h.batches.start('demo');
      await expectLater(
        h.tools.call('run_claude_task', {
          'project': 'demo',
          'assignment': 'A batch cycle without stating what it is for.',
        }),
        refusedWith('must be visible'),
      );
      expect(h.manager.recent('demo'), isEmpty);
      // The next planned assignment is published before launch.
      await h.call('propose_next_assignment', {
        'assignment': 'Planned assignment text that the user can read first.',
        'objective': 'Visible plan',
        'acceptance_criteria': 'Visible',
        'starts_automatically': true,
      });
      final s = await h.tool('get_automation_status', {'project': 'demo'});
      final planned = s['planned_assignment'] as Map;
      expect(
        planned['assignment'],
        'Planned assignment text that the user can read first.',
      );
      expect(planned['starts_automatically'], true);
      final id = await launch(
        'Planned assignment text that the user can read first.',
      );
      expect(
        ((await h.tool('get_automation_status', {}))['planned_assignment']
            as Map)['status'],
        'launched',
      );
      await h.manager.waitFor(id, const Duration(seconds: 30));
    },
  );

  test(
    '3. pause lets the running task finish and starts nothing new',
    () async {
      final id = await launch('Slow work that may finish. MODE=replay');
      await running(id);
      await h.call('pause_automation', {'project': 'demo'});
      await expectLater(
        launch('Another task while paused, please.'),
        refusedWith('PAUSED'),
      );
      final done = await (() async {
        await h.manager.waitFor(id, const Duration(seconds: 60));
        return h.manager.get(id)!;
      })();
      expect(
        done.state,
        ExecutionState.completed,
        reason: 'pause does not cancel',
      );
      final ho = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'scheduled_task',
      });
      expect(ho['action'], anyOf('review', 'paused'));
      expect((ho['automation'] as Map)['state'], 'paused');
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test('4. Stop Automation leaves the running task alone; it finishes, is '
      'reviewable and nothing new starts', () async {
    final id = await launch('Task running while automation stops. MODE=replay');
    await running(id);
    final r = await h.tool('stop_automation', {'project': 'demo'});
    expect(r['state'], 'stopped');
    expect(r['active_execution'], id);
    expect(r.containsKey('stopped_execution'), isFalse);
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final done = h.manager.get(id)!;
    expect(done.state, ExecutionState.completed, reason: 'never cancelled');
    expect(done.cancelRequested, isFalse);
    expect(File('${h.tp.projectDir}/created.txt').existsSync(), true);
    expect(File(done.evidencePath).existsSync(), true);
    await expectLater(
      launch('Anything after stop, please.'),
      refusedWith('STOPPED'),
    );
    // The completed work is still handed over for independent review.
    final rec = await h.completion(done);
    expect(rec['review'], {'status': 'not_reviewed'});
    final ho = await h.tool('get_pending_handoff', {
      'project': 'demo',
      'source': 'scheduled_task',
    });
    expect(ho['action'], 'review');
    expect(h.automation.stateOf('demo'), 'stopped');
  });

  test('5. stop wins against a simultaneous scheduled launch', () async {
    for (var round = 0; round < 5; round++) {
      await h.automation.resume(
        'demo',
        by: 'test',
        userRequest: 'resume for the next round',
      );
      // The scheduled trigger and the user's Stop arrive together.
      final results = await Future.wait([
        launch(
          'Scheduled cycle $round racing a stop. MODE=sleep please.',
        ).then<Object?>((id) => id).catchError((Object e) => e),
        h
            .call('stop_automation', {'project': 'demo'})
            .then<Object?>((_) => null),
      ]);
      final launched = results.first;
      if (launched is String) {
        // Stop Automation does not cancel work; a launch that won the race
        // is either running or held, never cancelled by the Stop.
        final e = h.manager.get(launched)!;
        expect(e.cancelRequested, isFalse, reason: 'round $round');
        await h.automation.cancelExecution(launched, by: 'test cleanup');
        await h.manager.waitFor(launched, const Duration(seconds: 30));
        if (e.pid != null) expect(alive(e.pid!), false);
      } else {
        expect(launched, isA<ToolError>());
      }
      expect(h.manager.activeFor('demo'), isNull, reason: 'round $round');
      expect(h.automation.stateOf('demo'), 'stopped');
    }
  });

  test(
    '5b. a stop during launch preparation holds the queued task: no process, '
    'not cancelled, released by Resume',
    () async {
      final id = await launch(
        'Stop arrives while the snapshot is taken. MODE=sleep',
      );
      expect(h.manager.get(id)!.state, ExecutionState.queued);
      await h.automation.stop('demo', by: 'test');
      for (var i = 0; i < 400 && h.manager.get(id)!.heldReason == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      final e = h.manager.get(id)!;
      expect(e.state, ExecutionState.queued);
      expect(e.heldReason, contains('STOPPED'));
      expect(e.pid, isNull, reason: 'Claude Code was never started');
      expect(e.cancelRequested, isFalse);
      // A restart keeps it held, not failed.
      await h.restart();
      final again = h.manager.get(id)!;
      expect(again.state, ExecutionState.queued);
      expect(again.heldReason, isNotNull);
      final r = await h.automation.resume(
        'demo',
        by: 'test',
        userRequest: 'resume for the held task',
      );
      expect(r['released_held_executions'], [id]);
      await running(id);
      await h.automation.cancelExecution(id, by: 'test cleanup');
    },
  );

  test('6. resume requires an explicit request and starts nothing', () async {
    await h.call('stop_automation', {'project': 'demo'});
    await expectLater(
      h.call('resume_automation', {'project': 'demo'}),
      refusedWith('user_request'),
    );
    expect(h.automation.stateOf('demo'), 'stopped');
    final r = await h.tool('resume_automation', {
      'project': 'demo',
      'user_request': 'Resume Acme App automation.',
    });
    expect(r['state'], 'enabled');
    expect(r['started_anything'], false);
    expect(h.manager.recent('demo'), isEmpty);
    // Local-only resume when configured.
    await h.automation.stop('demo', by: 'test');
    final local = ControlTools(h.automation, resumeRequiresLocal: true);
    await expectLater(
      local.call(
        'resume_automation',
        {'project': 'demo', 'user_request': 'Resume Acme App automation.'},
        project: (_) => h.config.project('demo')!,
        execution: (_) => throw StateError('unused'),
        arg: <T>(Map<String, Object?> a, String k) => a[k] as T?,
      ),
      refusedWith('only on the Mac'),
    );
    expect(h.automation.stateOf('demo'), 'stopped');
  });

  test('7. repeated stop requests are safe', () async {
    final id = await launch(
      'Running when several stops arrive. MODE=sleep please',
    );
    await running(id);
    await Future.wait([
      for (var i = 0; i < 4; i++)
        h.call('stop_automation', {'project': 'demo'}),
    ]);
    await h.call('stop_automation', {'project': 'demo'});
    expect(h.manager.get(id)!.state, ExecutionState.running);
    expect(h.automation.stateOf('demo'), 'stopped');
    await h.automation.cancelExecution(id, by: 'test cleanup');
  });

  test('8. a bridge restart preserves pause and stop', () async {
    await h.call('pause_automation', {'project': 'demo'});
    await h.restart();
    await expectLater(
      launch('After restart while paused, please.'),
      refusedWith('PAUSED'),
    );
    await h.call('stop_automation', {'project': 'demo'});
    await h.restart();
    await expectLater(
      launch('After restart while stopped, please.'),
      refusedWith('STOPPED'),
    );
    // A corrupt control file fails closed.
    File(
      '${h.config.stateDir}/automation/demo.json',
    ).writeAsStringSync('{not json');
    await expectLater(
      launch('With a corrupt control file, please.'),
      refusedWith('STOPPED'),
    );
  });

  test('9. a batch has no total time; a completed batch cannot restart '
      'itself', () async {
    final b = h.batches.start('demo', maxCycles: 2);
    final first = await launch(
      'First cycle of a batch about to expire. MODE=edit',
    );
    await h.manager.waitFor(first, const Duration(seconds: 30));
    await h.completion(h.manager.get(first)!);
    await h.call('set_review_status', {
      'execution_id': first,
      'status': 'reviewed',
    });
    // Pretend the batch began two hours ago.
    final f = File('${h.config.stateDir}/batches/demo.json');
    final j = jsonDecode(f.readAsStringSync()) as Map;
    j['created_at'] = b.createdAt
        .subtract(const Duration(hours: 2))
        .toIso8601String();
    f.writeAsStringSync(jsonEncode(j));
    final second = await launch('Second cycle, two hours later. MODE=edit');
    await h.manager.waitFor(second, const Duration(seconds: 30));
    await h.completion(h.manager.get(second)!);
    await h.call('set_review_status', {
      'execution_id': second,
      'status': 'reviewed',
    });
    await expectLater(
      launch('A third cycle beyond the two requested, please.'),
      refusedWith('approved cycles have run'),
    );
    expect(h.batches.read('demo')!.status, 'complete');
    // It stays complete: repeated triggers stay refused.
    for (var i = 0; i < 3; i++) {
      await expectLater(
        launch('Retry $i after completion, please.'),
        throwsA(isA<ToolError>()),
      );
    }
    expect(h.manager.recent('demo'), hasLength(2));
    final ho = await h.tool('get_pending_handoff', {
      'project': 'demo',
      'source': 'scheduled_task',
    });
    expect(ho['action'], 'needs_user');
  });

  test(
    '10. a cancelled assignment is not restarted by duplicate scheduler events',
    () async {
      const prompt = 'The assignment that the user stopped. MODE=sleep please.';
      final id = await launch(prompt);
      await running(id);
      await h.call('stop_claude_task', {'execution_id': id});
      await h.call('resume_automation', {
        'project': 'demo',
        'user_request': 'Resume Acme App automation please.',
      });
      // Duplicate scheduler events re-sending the same assignment.
      for (var i = 0; i < 3; i++) {
        await expectLater(
          launch(prompt),
          refusedWith('cancelled by the owner'),
        );
      }
      expect(h.manager.recent('demo'), hasLength(1));
      // Only a deliberate repeat (after the user asks) can run it again.
      final again = await launch(prompt, extra: {'allow_repeat': true});
      await running(again);
      await h.automation.cancelExecution(again, by: 'test');
    },
  );
}
