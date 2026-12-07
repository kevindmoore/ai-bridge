import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The ChatGPT ↔ Claude Code handoff on an isolated demo project (fake
/// `claude`): completion detection, the handoff answer a ChatGPT scheduled
/// task polls, duplicate-proof continuation, restarts, tunnel outages,
/// notifications and batch stop conditions.
void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<Map<String, Object?>> handoff({String source = 'scheduled_task'}) =>
      h.tool('get_pending_handoff', {'project': 'demo', 'source': source});

  Future<String> launch(String text, {String? follows}) async {
    final out = await h.call('run_claude_task', {
      'assignment': text,
      'follows_execution_id': ?follows,
    });
    return out.structured['execution_id'] as String;
  }

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  test(
    'success: detected, handed to ChatGPT, continued exactly once',
    () async {
      expect((await handoff())['action'], 'none');
      final first = await launch('First cycle of demo work. MODE=edit please.');
      expect((await handoff())['action'], anyOf('wait', 'review'));
      await finish(first);

      final h1 = await handoff();
      expect(h1['action'], 'review');
      expect((h1['awaiting_review'] as List).single['execution_id'], first);
      expect(h1['instructions'], contains('set_review_status'));
      expect(h.sent, hasLength(1));

      await h.call('set_review_status', {
        'execution_id': first,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      // A direct successor needs standing autonomous authority (manual authority needs an approved proposal).
      h.autonomy.enable('demo', by: 'test');
      final h2 = await handoff();
      expect(h2['action'], anyOf('propose_next', 'start_next_cycle'));
      expect(h2['instructions'], contains('follows_execution_id="$first"'));

      final second = await launch(
        'Second cycle continuing the first one.',
        follows: first,
      );
      expect(h.manager.get(second)!.followsExecutionId, first);
      // A retried or repeated continuation never starts a duplicate.
      await expectLater(
        launch('Second cycle submitted again by a retry.', follows: first),
        throwsA(
          isA<ToolError>().having((e) => e.message, 'm', contains(second)),
        ),
      );
      await finish(second);
      expect(h.sent, hasLength(2));
      // The scheduled-task checks are visible to the user.
      final polls = h.review.completions == null
          ? null
          : ReviewTools(h.review).handoff!.polls;
      expect(
        (polls!['scheduled_task'] as Map)['count'],
        greaterThanOrEqualTo(4),
      );
    },
  );

  test('a failed run is handed over with its unresolved error', () async {
    final id = await launch('This run fails. MODE=fail please.');
    final e = await finish(id);
    expect(e.state, ExecutionState.failed);
    expect((await handoff())['action'], 'review');
    final r = await h.tool('get_error_report', {'execution_id': id});
    final failure = (r['errors'] as List).cast<Map>().singleWhere(
      (x) => x['category'] == 'execution_failure',
    );
    expect(failure['classification'], 'active_unresolved');
    expect(failure['origin'], 'new');
    expect(h.sent.single, contains('1 unresolved error'));
  });

  test('permission denials are classified and surfaced', () async {
    final e = await h.runReviewStream();
    final r = await h.completion(e);
    expect(r['denials_needing_user'], 1);
    final report = await h.tool('get_error_report', {
      'execution_id': e.id,
      'category': 'permission_denial',
    });
    final denial = (report['errors'] as List).single as Map;
    expect((denial['evidence'] as Map)['denial_kind'], 'irreversible_git');
    expect((denial['evidence'] as Map)['needs_user'], true);
    expect(h.sent.single, contains('1 permission denial'));
  });

  test(
    'a bridge restart during execution re-adopts it; one record, one notification',
    () async {
      final e = h.manager.start(
        'demo',
        'Long replay while the bridge restarts. MODE=replay',
      );
      for (
        var i = 0;
        i < 100 && h.manager.get(e.id)!.state != ExecutionState.running;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await h.restart();
      expect(h.manager.get(e.id)!.state, isNot(ExecutionState.failed));
      final done = await finish(e.id);
      expect(done.state, ExecutionState.completed, reason: done.error);
      await h.restart();
      await h.store.reconcile();
      expect(h.sent, hasLength(1));
      expect((await handoff())['action'], 'review');
    },
  );

  test(
    'completion while ChatGPT cannot connect: noted, then handed over on reconnect',
    () async {
      h.offline = 'the tunnel is down';
      final id = await launch(
        'Work while the tunnel is down. MODE=edit please.',
      );
      await finish(id);
      expect(
        h.sent.single,
        contains('ChatGPT cannot reach the bridge yet: the tunnel is down'),
      );
      // Tunnel back: ChatGPT's next check (scheduled or typed) gets the review.
      h.offline = null;
      final back = await handoff();
      expect(back['action'], 'review');
      expect((back['awaiting_review'] as List).single['execution_id'], id);
      expect(h.sent, hasLength(1)); // Reconnecting does not notify again.
    },
  );

  test(
    'notification click opens the ChatGPT conversation with a review prompt',
    () async {
      await h.shutdown();
      h.chatgptUrl =
          'https://chatgpt.com/c/68f0aa11-2222-4333-8444-555566667777';
      await h.boot();
      final id = await launch('Clickable notification run. MODE=edit please.');
      await finish(id);
      final click = h.clicks.single!;
      expect(click.url, h.chatgptUrl);
      expect(click.clipboard, contains(id));
      expect(click.clipboard, contains('get_pending_handoff'));
      final args = clickArgs(click);
      expect(args.first, '-execute');
      expect(args.last, contains('pbcopy'));
      // Anything that could alter the shell command falls back to -open.
      expect(
        clickArgs(
          NotificationClick('x', click.url, clipboard: "a'; rm -rf ~; '"),
        ),
        ['-open', click.url],
      );
      expect(
        () => BridgeConfig.fromJson({
          'projects': [
            {'id': 'p', 'path': h.tp.projectDir},
          ],
          'notifications': {'chatgpt_url': 'https://evil.example/c/1'},
        }),
        throwsA(isA<ConfigException>()),
      );
    },
  );

  test('review needs finalized evidence', () async {
    File('${h.tp.projectDir}/.fake_auth_api').writeAsStringSync('');
    final e = h.manager.start('demo', 'Blocked by the subscription policy.');
    await h.manager.waitFor(e.id, const Duration(seconds: 30));
    expect(h.manager.get(e.id)!.error, contains('subscription-only'));
    await expectLater(
      h.call('set_review_status', {'execution_id': e.id, 'status': 'reviewed'}),
      throwsA(
        isA<ToolError>().having(
          (x) => x.message,
          'm',
          contains('no finalized evidence'),
        ),
      ),
    );
  });

  group('batches', () {
    test('cycles chain to the latest cycle and stop for the user', () async {
      h.batches.start('demo', maxCycles: 3, cycleMinutes: 20);
      final c1 = await launch('Batch cycle one, demo work. MODE=edit please.');
      await finish(c1);
      expect((await handoff())['action'], 'review');
      await h.call('set_review_status', {
        'execution_id': c1,
        'status': 'reviewed',
      });
      final next = await handoff();
      expect(next['action'], 'start_next_cycle');
      expect(next['instructions'], contains('follows_execution_id="$c1"'));
      expect((next['batch'] as Map)['next_cycle_allowed'], true);
      // Inside a batch the next cycle must follow the latest one.
      await expectLater(
        launch(
          'Batch cycle following the wrong run.',
          follows: 'exec_20990101_000000_aaaaaa',
        ),
        throwsA(isA<ToolError>()),
      );
      final c2 = await launch('Batch cycle two, continuing. MODE=fail please.');
      expect(h.manager.get(c2)!.followsExecutionId, c1);
      await finish(c2);
      await h.call('set_review_status', {
        'execution_id': c2,
        'status': 'needs_correction',
      });
      // A failure is corrected inside the batch, never a stop.
      final fix = await handoff();
      expect(fix['action'], 'start_correction_cycle');
      final c3 = await launch('Batch cycle three corrects the failure.');
      expect(h.manager.get(c3)!.followsExecutionId, c2);
      await finish(c3);
      await h.call('set_review_status', {
        'execution_id': c3,
        'status': 'reviewed',
      });
      // The owner asked for three cycles: the batch is complete.
      final done = await handoff();
      expect(done['action'], 'needs_user');
      expect(
        (done['batch'] as Map)['blocked_because'],
        contains('approved cycles have run'),
      );
      await expectLater(
        launch('A fourth cycle beyond the batch.'),
        throwsA(isA<ToolError>()),
      );
      expect(h.batches.read('demo')!.status, 'complete');
    });

    test('carried-over errors are told apart from new ones', () async {
      final a = await h.runReviewStream();
      await h.completion(a);
      final b = await h.runReviewStream();
      await h.completion(b);
      Map analyzer(Map r) => (r['errors'] as List).cast<Map>().firstWhere(
        (x) => x['category'] == 'analyzer_error',
      );
      final ra = await h.tool('get_error_report', {'execution_id': a.id});
      final rb = await h.tool('get_error_report', {'execution_id': b.id});
      expect(analyzer(ra)['origin'], 'new');
      expect(analyzer(rb)['origin'], 'carried_over');
      final record = h.store.read(b)!;
      // The analyzer warning and the test run whose failing names match the configured list (a claim, not evidence) both carry over.
      expect(record['unresolved_carried_over'], 2);
      expect(record['unresolved_new'], 0);
    });

    test('new unresolved errors and unmet acceptance lead to a correction, '
        'not a stop', () async {
      h.batches.start('demo');
      final c1 = await launch('Cycle that fails. MODE=fail please, cycle one.');
      await finish(c1);
      await h.call('set_review_status', {
        'execution_id': c1,
        'status': 'needs_correction',
        'acceptance_met': false,
      });
      final r = await handoff();
      expect(r['action'], 'start_correction_cycle');
      expect((r['batch'] as Map)['next_cycle_allowed'], true);
      expect(h.batches.read('demo')!.status, 'active');
    });
  });

  test('the Mac is kept awake only while a task runs', () async {
    final config = BridgeConfig.fromJson({
      'state_dir': '${h.tp.root.path}/awake_state',
      'claude': {
        'executable': '${Directory.current.path}/test/fixtures/fake_claude.sh',
      },
      'projects': [
        {'id': 'demo', 'path': h.tp.projectDir},
      ],
    });
    expect(config.keepAwake, true);
    final m = ExecutionManager(
      config,
      pollInterval: const Duration(milliseconds: 100),
    );
    await m.init();
    final e = m.start('demo', 'Sleep a while. MODE=sleep please now.');
    for (var i = 0; i < 100 && m.get(e.id)!.pid == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final pid = m.get(e.id)!.pid!;
    bool held() =>
        Process.runSync('/usr/bin/pgrep', [
          '-f',
          'caffeinate -i -w $pid\$',
        ]).exitCode ==
        0;
    for (var i = 0; i < 40 && !held(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(held(), true);
    await m.stop(e.id);
    for (var i = 0; i < 40 && held(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(held(), false);
    m.dispose();
  });

  test('handoff answers are cheap and sanitized', () async {
    final id = await launch(
      'Demo work for the sanitized check. MODE=edit please.',
    );
    await finish(id);
    final sw = Stopwatch()..start();
    final r = await handoff();
    expect(sw.elapsedMilliseconds, lessThan(2000));
    final text = jsonEncode(r);
    expect(text, isNot(contains('MODE=edit')), reason: 'no assignment text');
    expect(text, isNot(contains('All done')), reason: 'no Claude output');
  });
}
