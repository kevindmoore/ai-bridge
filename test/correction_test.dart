import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Automatic corrective development on the isolated demo project (fake
/// `claude`): after a needs_correction review, persistent autonomy allows
/// exactly one corrective successor, keeps the rejection as recorded,
/// carries the failure evidence forward and stops at real boundaries.
void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  void enable() => h.autonomy.enable('demo', by: 'test');

  String run(String name, List<(String, String, bool)> calls) =>
      bashRun(h.tp.root.path, name, calls);

  Future<String> launch(
    String text, {
    String? follows,
    String? kind,
    String? reason = 'Fix the failing test/a_test.dart from the review.',
    bool? excluded,
    Map<String, Object?> extra = const {},
  }) async {
    final args = <String, Object?>{
      'assignment': text,
      'follows_execution_id': ?follows,
      'continuation_kind': ?kind,
      if (kind == 'correction') 'correction_reason': ?reason,
      'protected_operations_excluded': ?excluded,
      ...extra,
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

  Future<String> correct(String text, String follows, {bool? excluded}) =>
      launch(
        text,
        follows: follows,
        kind: 'correction',
        excluded: excluded,
        extra: {'tests_to_rerun': 'flutter test test/a_test.dart'},
      );

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  Future<void> review(
    String id,
    String status, {
    bool? met,
    List<String>? issues,
    Map<String, Object?> extra = const {},
  }) => h.call('set_review_status', {
    'execution_id': id,
    'status': status,
    'acceptance_met': ?met,
    'open_issues': ?issues,
    ...extra,
  });

  Future<void> reject(String id) =>
      review(id, 'needs_correction', met: false, issues: ['a_test.dart fails']);

  Future<Map<String, Object?>> handoff() => h.tool('get_pending_handoff', {
    'project': 'demo',
    'source': 'scheduled_task',
  });

  Matcher refused(String why) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(why)),
  );

  /// A first autonomous cycle whose test fails, reviewed needs_correction.
  Future<Execution> rejectedCycle([String name = 'fail0']) async {
    final e = await finish(
      await launch(
        'Implement the feature and run its tests. ${run(name, [failingTest])}',
      ),
    );
    await reject(e.id);
    return e;
  }

  test('1. accepted work starts exactly one normal successor', () async {
    enable();
    final a = await finish(await launch('Accepted milestone of routine work.'));
    await review(a.id, 'reviewed', met: true);
    expect((await handoff())['action'], 'start_next_cycle');
    final b = await launch('Next milestone after acceptance.', follows: a.id);
    expect(h.manager.get(b)!.launchAuthority, 'autonomous');
    expect(h.manager.get(b)!.continuation!['kind'], 'next');
    await expectLater(
      launch('Second next milestone.', follows: a.id),
      throwsA(isA<ToolError>()),
    );
    await finish(b);
  });

  test(
    '2-4. a correctable rejection starts one corrective successor that '
    'inherits the failure evidence; the rejection stays as recorded',
    () async {
      enable();
      final a = await rejectedCycle();
      final before = h.store.read(a)!;
      expect(before['unresolved_items'], isNotEmpty);
      final hn = await handoff();
      expect(hn['action'], 'start_correction_cycle');
      expect(hn['instructions'], contains('continuation_kind="correction"'));
      expect(hn['instructions'], contains('follows_execution_id="${a.id}"'));

      final c = await correct('Correct the failing test properly.', a.id);
      final e = h.manager.get(c)!;
      expect(e.launchAuthority, 'autonomous_correction');
      expect(e.followsExecutionId, a.id);
      final cont = e.continuation!;
      expect(cont['kind'], 'correction');
      expect(cont['predecessor'], a.id);
      expect((cont['predecessor_review'] as Map)['status'], 'needs_correction');
      expect(cont['open_issues'], ['a_test.dart fails']);
      expect(cont['tests_to_rerun'], 'flutter test test/a_test.dart');
      expect(
        (cont['unresolved_items'] as List).map((x) => (x as Map)['key']),
        (before['unresolved_items'] as List).map((x) => (x as Map)['key']),
      );
      await finish(c);
      final args = File(
        '${h.tp.root.path}/fake_args_$c.txt',
      ).readAsStringSync();
      expect(args, contains('CORRECTIVE run for ${a.id}'));
      expect(args, contains('a_test.dart fails'));
      expect(args, contains('Tests to rerun'));

      // 3. The original rejection is unchanged and now final.
      final after = h.store.read(a)!;
      expect(after['review'], before['review']);
      await expectLater(
        review(a.id, 'reviewed', met: true),
        refused('is final'),
      );
      expect(h.store.read(a)!['review'], before['review']);
      expect(
        h.autonomy.read('demo')['last_decision'],
        containsPair('decision', 'correction_started'),
      );
    },
  );

  test('earlier review decisions are kept in review_history', () async {
    final a = await finish(await launch('Work reviewed twice by ChatGPT.'));
    await review(a.id, 'reviewed', met: true);
    await reject(a.id);
    final r = h.store.read(a)!;
    expect((r['review'] as Map)['status'], 'needs_correction');
    expect(((r['review_history'] as List).single as Map)['status'], 'reviewed');
  });

  test('5. a correction needs objective, criteria, a reason and a rejected '
      'predecessor; it cannot masquerade as new work', () async {
    enable();
    final a = await rejectedCycle();
    await expectLater(
      launch(
        'Correction without its reason.',
        follows: a.id,
        kind: 'correction',
        reason: null,
      ),
      refused('correction_reason'),
    );
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'assignment': 'Correction without objective or criteria.',
        'follows_execution_id': a.id,
        'continuation_kind': 'correction',
        'correction_reason': 'Fix the failing test/a_test.dart please.',
      }),
      refused('must be visible'),
    );
    // An ordinary successor of rejected work is refused ...
    await expectLater(
      launch('New feature work after a rejection.', follows: a.id),
      refused('needs correction'),
    );
    // ... and a "correction" of accepted work is refused.
    h.autonomy.disable('demo', by: 'test');
    final b = await finish(await launch('Manual accepted work, then fake.'));
    enable();
    await review(b.id, 'reviewed', met: true);
    await expectLater(
      correct('Unrelated work disguised as a correction.', b.id),
      refused('needs a needs_correction review'),
    );
  });

  test('6-7. duplicate and concurrent corrective launches give one', () async {
    enable();
    final a = await rejectedCycle();
    final results = await Future.wait([
      for (var i = 0; i < 5; i++)
        correct(
          'Concurrent corrective attempt number $i.',
          a.id,
        ).then<Object>((id) => id, onError: (Object e) => e),
    ]);
    expect(results.whereType<String>(), hasLength(1));
    expect(results.whereType<ToolError>(), hasLength(4));
    await finish(results.whereType<String>().single);
    await expectLater(
      correct('A late duplicate correction.', a.id),
      throwsA(isA<ToolError>()),
    );
    expect(
      h.manager.recent('demo').where((e) => e.followsExecutionId == a.id),
      hasLength(1),
    );
  });

  test('8. pause, stop and disable prevent corrective launches', () async {
    enable();
    final a = await rejectedCycle();
    h.automation.pause('demo', by: 'test');
    expect((await handoff())['action'], 'paused');
    await expectLater(
      correct('Correction while paused.', a.id),
      throwsA(isA<ToolError>()),
    );
    await h.automation.resume('demo', by: 'test', userRequest: 'resume');
    await h.automation.stop('demo', by: 'test');
    await expectLater(
      correct('Correction while stopped.', a.id),
      throwsA(isA<ToolError>()),
    );
    await h.automation.resume('demo', by: 'test', userRequest: 'resume');
    h.autonomy.disable('demo', by: 'test');
    expect((await handoff())['action'], 'propose_next');
    await expectLater(
      correct('Correction with autonomy off.', a.id),
      throwsA(isA<ToolError>()),
    );
    final plan = await h.tool('propose_next_assignment', {
      'assignment': 'Correction with autonomy off.',
      'objective': 'Fix the verified failure',
      'acceptance_criteria': 'The failing test passes.',
      'follows_execution_id': a.id,
      'continuation_kind': 'correction',
      'correction_reason': 'Fix the failing test/a_test.dart from the review.',
    });
    final approved = await h.tools.call(
      'submit_assignment_decision',
      {
        'project': 'demo',
        'proposal_id': plan['proposal_id'],
        'outcome': 'approve',
        'user_request': 'I approve this exact corrective assignment.',
      },
      caller: const {'channel': 'local_cli'},
    );
    final manual = approved.structured['execution_id'] as String;
    expect(h.manager.get(manual)!.launchAuthority, 'manual');
    expect(h.manager.recent('demo'), hasLength(2));
    await finish(manual);
  });

  test('9-10. a protected denial blocks until the work excludes it; the '
      'denied command is passed on as excluded, never retried', () async {
    enable();
    final a = await finish(
      await launch(
        'Feature work whose tests fail and that tries a push. '
        '${run('push', [failingTest, deniedPush])}',
      ),
    );
    expect(h.store.read(a)!['denials_needing_user'], 1);
    await reject(a.id);
    final hn = await handoff();
    expect(hn['action'], 'start_correction_cycle');
    expect(hn['instructions'], contains('protected_operations_excluded=true'));
    expect(hn['instructions'], contains('git push origin main'));
    await expectLater(
      correct('Correction that ignores the denial.', a.id),
      refused('protected step'),
    );
    final c = await correct(
      'Correction of the test only; no push.',
      a.id,
      excluded: true,
    );
    expect(
      h.manager.get(c)!.continuation!['excluded_denied_commands'],
      contains('git push origin main'),
    );
    await finish(c);
    final args = File('${h.tp.root.path}/fake_args_$c.txt').readAsStringSync();
    expect(args, contains('excluded from this run'));
    expect(args, contains('- git push origin main'));
    expect(args, contains('irreversible Git'), reason: 'protected list kept');
  });

  test(
    '11. architecture and domain-interpretation decisions stop for the user',
    () async {
      enable();
      final a = await rejectedCycle();
      await review(
        a.id,
        'needs_correction',
        met: false,
        extra: {'architecture_concerns': true},
      );
      // An architecture concern holds only the protected architecture operation, not a routine correction.
      expect((await handoff())['action'], 'start_correction_cycle');
      expect(
        h.autonomy
            .check(
              'demo',
              a.id,
              kind: 'correction',
              scope: const AssignmentScope(protectedOperations: {'architecture_change'}, target: 'Core engine'),
            )
            ?.code,
        'owner_judgment',
      );
      expect(h.autonomy.check('demo', a.id, kind: 'correction', scope: const AssignmentScope()), isNull);
      await review(
        a.id,
        'needs_correction',
        met: false,
        extra: {'user_decision_required': true},
      );
      expectScopedDecision(await handoff());
      await expectLater(
        correct('Correct despite domain question.', a.id),
        refused('user decision'),
      );
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    '12. missing review or unfinalized evidence prevents continuation',
    () async {
      enable();
      final a = await finish(
        await launch('Unreviewed work. ${run('u', [failingTest])}'),
      );
      expect((await handoff())['action'], 'review');
      await expectLater(
        correct('Correct before any review.', a.id),
        refused('not been independently reviewed'),
      );
      await reject(a.id);
      final path = '${h.config.stateDir}/executions/${a.id}/completion.json';
      final r = jsonDecode(File(path).readAsStringSync()) as Map;
      (r['verification'] as Map)['evidence_finalized'] = false;
      File(path).writeAsStringSync(jsonEncode(r));
      await expectLater(
        correct('Correct without evidence.', a.id),
        refused('not finalized'),
      );
    },
  );

  test('13-14. unproductive repairs never stop development by count: they '
      'are diagnostic history, an identical repeat is refused, and a real '
      'repair resumes normal development', () async {
    enable();
    var prev = await rejectedCycle();
    for (var i = 1; i <= 3; i++) {
      final c = await finish(
        await correct(
          'Corrective attempt $i, same failure. ${run('again$i', [failingTest])}',
          prev.id,
        ),
      );
      await reject(c.id);
      expect(h.autonomy.unproductiveCorrections(c), i);
      prev = c;
    }
    final hn = await handoff();
    expect(hn['action'], 'start_correction_cycle');
    expect(hn['instructions'], contains('reconsider the engineering approach'));
    expect(hn['instructions'], contains('last 3 corrective attempt(s)'));
    await expectLater(
      correct(
        'Corrective attempt 3, same failure. ${run('again3', [failingTest])}',
        prev.id,
      ),
      refused('identical to'),
    );
    // A changed fix makes the test pass.
    final fixed = await finish(
      await correct(
        'Corrective attempt with a new fix. ${run('fixed', [passingTest])}',
        prev.id,
      ),
    );
    expect(h.store.read(fixed)!['unresolved_items'], isEmpty);
    expect(
      h.autonomy.status('demo')['correction'],
      allOf(
        containsPair('successor', fixed.id),
        containsPair('resolution', 'awaiting independent review'),
        containsPair('remaining_problems', 0),
      ),
    );
    await review(fixed.id, 'reviewed', met: true);
    expect(h.autonomy.unproductiveCorrections(fixed), 0);
    expect(
      (h.autonomy.status('demo')['correction'] as Map)['resolution'],
      'accepted by the independent review',
    );
    expect((await handoff())['action'], 'start_next_cycle');
    final next = await launch('Normal development resumes.', follows: fixed.id);
    expect(h.manager.get(next)!.launchAuthority, 'autonomous');
    await finish(next);
  });

  test('15. the subscription-only policy still applies: an authentication '
      'failure needs the owner (a real boundary, not a quota)', () async {
    enable();
    final a = await rejectedCycle();
    final c = await finish(
      await correct(
        'Corrective run that reports an API key. MODE=apiinit',
        a.id,
      ),
    );
    expect(c.state, ExecutionState.failed);
    expect(c.error, contains('subscription-only policy'));
    expect(
      File('${h.tp.root.path}/fake_env_${c.id}.txt').readAsStringSync().trim(),
      isEmpty,
    );
    await reject(c.id);
    final why = '${h.autonomy.status('demo')['next_cycle_blocked_because']}';
    expect(why, contains('authentication'));
    expect(why, isNot(contains('daily')));
    await expectLater(
      correct('Another correction while authentication is broken.', c.id),
      throwsA(isA<ToolError>()),
    );
  });

  test('16. a restart keeps corrective state and provenance', () async {
    enable();
    final a = await rejectedCycle();
    final c = await correct('Correction before a restart.', a.id);
    await finish(c);
    await h.restart();
    final e = h.manager.get(c)!;
    expect(e.launchAuthority, 'autonomous_correction');
    expect(e.continuation!['predecessor'], a.id);
    expect(
      (h.store.read(h.manager.get(a.id)!)!['review'] as Map)['status'],
      'needs_correction',
    );
    await expectLater(
      correct('Duplicate after restart.', a.id),
      throwsA(isA<ToolError>()),
    );
    await expectLater(review(a.id, 'reviewed', met: true), refused('is final'));
    await reject(c);
    expect(
      h.autonomy.status('demo')['correction'],
      containsPair('successor', c),
    );
  });

  test('17. bounded batches and ordinary autonomy still work', () async {
    enable();
    h.batches.start('demo', maxCycles: 2);
    final a = await finish(await launch('Batch cycle one with autonomy on.'));
    expect(a.launchAuthority, 'batch');
    await review(a.id, 'reviewed', met: true);
    final b = await finish(
      await launch('Batch cycle two of the batch.', follows: a.id),
    );
    expect(b.launchAuthority, 'batch');
    h.batches.end('demo');
    await reject(b.id);
    expect((await handoff())['action'], 'start_correction_cycle');
    final c = await finish(await correct('Correction after the batch.', b.id));
    expect(c.launchAuthority, 'autonomous_correction');
  });

  test('18. the browser handoff message offers the corrective path and '
      'stays a single line', () {
    final m = handoffMessage(
      eventId: 'evt-x',
      projectId: 'demo',
      executionId: 'exec_x',
      outcome: 'completed',
      exitCode: 0,
      test: false,
      autonomous: true,
    );
    expect(m, contains('start_correction_cycle'));
    expect(m, contains('continuation_kind="correction"'));
    expect(m, contains('user_decision_required'));
    expect(m, isNot(contains('\n')));
    // Delivery, duplicates and confirmations: autonomy_test.dart 11-12 and
    // chatgpt_handoff_test.dart (unchanged by this feature).
  });

}
