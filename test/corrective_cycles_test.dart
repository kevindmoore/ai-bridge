import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Ten consecutive corrective cycles on the isolated demo project (fake
/// `claude`): no count of corrective attempts stops development, while
/// every genuine gate keeps working (independent fenced review, one
/// successor, protected denials, pause and stop, the user's runtime and
/// daily limits, restarts).
void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  String run(String name, List<(String, String, bool)> calls) =>
      bashRun(h.tp.root.path, name, calls);

  Future<Map<String, Object?>> handoff() => h.tool('get_pending_handoff', {
    'project': 'demo',
    'source': 'scheduled_task',
  });

  Matcher refused(String why) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(why)),
  );

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  Future<String> correct(String text, String follows, {bool? excluded}) async {
    final out = await h.call('run_claude_task', {
      'assignment': text,
      'follows_execution_id': follows,
      'continuation_kind': 'correction',
      'correction_reason': 'Fix the failures the independent review found.',
      'tests_to_rerun': 'flutter test test/a_test.dart',
      'protected_operations_excluded': ?excluded,
    });
    return out.structured['execution_id'] as String;
  }

  /// The scheduled-task review path: claim (token), then a fenced decision.
  Future<void> review(
    Execution e, {
    required bool accept,
    List<String> issues = const ['a_test.dart fails'],
  }) async {
    final pending = await handoff();
    expect(pending['action'], 'review', reason: '${pending['instructions']}');
    final token =
        (pending['review_coordination'] as Map)['review_token'] as int;
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': accept ? 'reviewed' : 'needs_correction',
      'acceptance_met': accept,
      if (!accept) 'open_issues': issues,
      'review_token': token,
    });
  }

  test('ten consecutive corrective cycles: succession after 3, 5 and 10, '
      'progress and no progress, every gate intact', () async {
    h.autonomy.enable('demo', by: 'test', maxTaskMinutes: 9);
    final first = await h.call('run_claude_task', {
      'assignment':
          'Implement the feature and run its tests. '
          '${run('c0', [failingTest])}',
    });
    var prev = await finish(first.structured['execution_id'] as String);
    expect(prev.deadlineMinutes, 9, reason: 'user runtime limit applies');
    await review(
      prev,
      accept: false,
      issues: ['a fails', 'b fails', 'c fails'],
    );

    // Problems per cycle: progress (fewer issues) or none (same issues).
    const plan = <int, List<String>>{
      1: ['a fails', 'b fails', 'c fails'], // no progress
      2: ['a fails', 'b fails', 'c fails'], // no progress
      3: ['a fails', 'b fails', 'c fails'], // no progress
      4: ['a fails', 'b fails'], // progress
      5: ['a fails', 'b fails'], // no progress
      6: ['a fails', 'b fails'], // no progress
      7: ['a fails'], // progress (this run also hits a protected step)
      8: ['a fails'], // no progress
      9: ['a fails'], // no progress
    };
    for (var i = 1; i <= 10; i++) {
      final next = await handoff();
      expect(
        next['action'],
        'start_correction_cycle',
        reason: 'cycle $i: ${next['instructions']}',
      );
      final calls = [
        if (i < 10) failingTest else passingTest,
        if (i == 7) deniedPush,
      ];
      final excluded = i == 8 ? true : null;
      if (i == 8) {
        // The protected step from cycle 7 must be excluded, never retried.
        await expectLater(
          correct('Correction $i without excluding the push.', prev.id),
          refused('protected step'),
        );
      }
      final id = await correct(
        'Corrective cycle $i, approach $i. ${run('c$i', calls)}',
        prev.id,
        excluded: excluded,
      );
      expect(h.manager.get(id)!.launchAuthority, 'autonomous_correction');
      expect(h.manager.get(id)!.deadlineMinutes, 9);
      // Exactly one successor per predecessor.
      await expectLater(
        correct('A second successor of ${prev.id}, cycle $i.', prev.id),
        throwsA(isA<ToolError>()),
      );
      final e = await finish(id);
      if (i == 7) expect(h.store.read(e)!['denials_needing_user'], 1);
      if (i == 10) {
        await review(e, accept: true);
      } else {
        await review(e, accept: false, issues: plan[i]!);
      }
      if (i == 3 || i == 6 || i == 9) {
        expect(
          h.autonomy.unproductiveCorrections(e),
          greaterThanOrEqualTo(2),
          reason: 'diagnostic history only, never a stop',
        );
      }
      if (i == 4 || i == 7) {
        expect(h.autonomy.unproductiveCorrections(e), 0, reason: 'progress');
      }
      if (i == 4) {
        // The user pauses: nothing starts; only the user resumes.
        await h.call('pause_automation', {'project': 'demo'});
        expect((await handoff())['action'], 'paused');
        await expectLater(
          correct('Correction while paused.', e.id),
          throwsA(isA<ToolError>()),
        );
        await h.automation.resume('demo', by: 'test', userRequest: 'resume');
      }
      if (i == 5) await h.restart(); // Bridge restart mid-chain.
      prev = e;
    }
    expect(
      h.manager
          .recent('demo', limit: 50)
          .where((x) => x.launchAuthority == 'autonomous_correction'),
      hasLength(10),
    );
    // Accepted after ten corrections (eleven cycles today): there is no
    // daily cap, so normal development continues.
    final after = await handoff();
    expect(
      after['action'],
      'start_next_cycle',
      reason: '${after['instructions']}',
    );
    // The user's stop holds everything.
    await h.call('stop_automation', {'project': 'demo'});
    expect((await handoff())['action'], 'stopped');
  }, timeout: const Timeout(Duration(minutes: 4)));

  test(
    'no correction-count setting exists any more; an old one is ignored',
    () {
      h.autonomy.enable('demo', by: 'test');
      expect(
        h.autonomy.read('demo').containsKey('max_unproductive_corrections'),
        isFalse,
      );
    },
  );
}
