import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/request_queue.dart';
import 'package:ai_bridge/src/state_lock.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Real process crashes (SIGKILL, no cleanup) around the atomic promotion of a waiting request, and a
/// Bridge restart after launch: no request is lost or duplicated, no stale lock or half-written record
/// remains, FIFO order, selected cancellation and the one-successor fence still hold afterwards.
void main() {
  late Harness h;
  const owner = {
    'authenticated': true,
    'principal': 'crash-owner',
    'oauth_client': 'test',
  };

  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  String recordPath() => '${h.config.stateDir}/automation/demo.json';
  String record() => File(recordPath()).readAsStringSync();
  Map<String, Object?> saved() => h.automation.read('demo');
  List<Map> queue() => ((saved()['queue'] as List?) ?? const []).cast<Map>();
  List<String> waiting() => [
    for (final r in h.automation.requests.view('demo')['waiting'] as List)
      '${(r as Map)['title']}',
  ];

  Map add(String title) => h.automation.requests.enqueue(
    'demo',
    title: title,
    text: 'Full text of "$title": do exactly this, keeping every detail.',
    requestId: 'crash-id-$title',
    caller: owner,
  );

  Future<Execution> reviewedRoot() async {
    final e = await h.run('Root work');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    return e;
  }

  Future<Map<String, Object?>> propose(String queueId, String follows) =>
      h.tool('propose_next_assignment', {
        'project': 'demo',
        'queue_id': queueId,
        'follows_execution_id': follows,
        'acceptance_criteria': 'The request is done exactly as written.',
      });

  /// Runs the crash child against the harness's state directory; returns what it printed and how it died.
  Future<({int code, String out})> crash(
    String mode,
    String queueId,
    String follows,
  ) async {
    final p = await Process.start(Platform.resolvedExecutable, [
      'run',
      'test/fixtures/queue_crash_child.dart',
      mode,
      h.configPath,
      queueId,
      follows,
    ]);
    final out = p.stdout.transform(utf8.decoder).join();
    final err = p.stderr.transform(utf8.decoder).join();
    final code = await p.exitCode.timeout(const Duration(seconds: 120));
    final text = await out;
    expect(
      code,
      -9,
      reason: 'killed by SIGKILL, not a clean exit: ${await err}',
    );
    return (code: code, out: text);
  }

  test(
    'crash BEFORE the promotion commit: the record is byte-identical, the lock is free, and the request is proposed exactly once afterwards',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final root = await reviewedRoot();
      final a = add('Alpha before crash'), b = add('Bravo before crash');
      final before = record();
      final died = await crash('before_commit', '${a['queue_id']}', root.id);
      expect(died.out, contains('crashing-before-commit'));
      expect(died.out, isNot(contains('committed')));
      expect(record(), before, reason: 'nothing was half written');
      expect(
        Directory(
          '${h.config.stateDir}/automation',
        ).listSync().where((f) => f.path.contains('.tmp-')),
        isEmpty,
        reason: 'no temporary file left behind',
      );
      final lock = StateLock.tryAcquire('${recordPath()}.lock');
      expect(lock, isNotNull, reason: 'the dead process left no stale lock');
      lock!.release();
      await h.restart();
      expect(saved()['planned'], isNull);
      expect(waiting(), ['Alpha before crash', 'Bravo before crash']);
      // Recovery: the same request proposes normally, once; FIFO still holds for the second.
      await expectLater(
        propose('${b['queue_id']}', root.id),
        throwsA(anything),
        reason: 'FIFO: Bravo cannot jump Alpha',
      );
      await propose('${a['queue_id']}', root.id);
      expect(
        (saved()['planned'] as Map)['queued_request']['queue_id'],
        a['queue_id'],
      );
      expect(queue(), hasLength(2), reason: 'no request lost or duplicated');
      expect(waiting(), ['Bravo before crash']);
    },
  );

  test(
    'crash AFTER the promotion commit: plan and promotion exist together, once; a repeat is refused; selected cancellation still works',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final root = await reviewedRoot();
      final a = add('Alpha after crash'), b = add('Bravo after crash');
      final died = await crash('after_commit', '${a['queue_id']}', root.id);
      expect(died.out, contains('committed'));
      await h.restart();
      final plan = saved()['planned'] as Map;
      expect((plan['queued_request'] as Map)['queue_id'], a['queue_id']);
      final entry = queue().firstWhere((e) => e['queue_id'] == a['queue_id']);
      expect(RequestQueue.linkVerified(saved(), entry.cast()), isTrue);
      expect(
        h.automation.requests.view('demo')['planned'],
        hasLength(1),
        reason: 'one promotion, linked to its plan',
      );
      expect(waiting(), ['Bravo after crash']);
      final after = record();
      await expectLater(
        propose('${a['queue_id']}', root.id),
        throwsA(anything),
        reason: 'the promoted request is not proposed a second time',
      );
      expect(record(), after, reason: 'the refused repeat changed nothing');
      // The waiting request can still be cancelled alone, and the plan is unaffected.
      final cancelled = h.automation.requests.cancel(
        'demo',
        '${b['queue_id']}',
        version: RequestQueue.versionOf(b.cast()),
        requestId: 'crash-cancel-b',
        caller: owner,
      );
      expect(cancelled['state'], 'cancelled');
      expect((saved()['planned'] as Map)['proposal_id'], plan['proposal_id']);
      expect(
        h.manager.activeFor('demo'),
        isNull,
        reason: 'a crash grants no launch',
      );
    },
  );

  test(
    'restart AFTER launch: the started request is not waiting again, is not launched twice, and the next one stays behind the review',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      final root = await reviewedRoot();
      final a = add('Alpha launched'), b = add('Bravo behind it');
      final plan = await propose('${a['queue_id']}', root.id);
      final proposalId =
          '${plan['proposal_id'] ?? (saved()['planned'] as Map)['proposal_id']}';
      await h.tools.call('submit_assignment_decision', {
        'project': 'demo',
        'proposal_id': proposalId,
        'outcome': 'approve',
        'user_request': 'I approve this exact proposed assignment.',
      }, caller: owner);
      final launched = await h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': proposalId,
      });
      expect(launched.text, isNotEmpty);
      final executionsBefore = h.manager.recent('demo', limit: null).length;
      await h.restart(); // the Bridge dies and comes back after launch
      final view = h.automation.requests.view('demo');
      expect(
        view['started'],
        isNotEmpty,
        reason: 'the launched request is recorded as started',
      );
      expect(waiting(), [
        'Bravo behind it',
      ], reason: 'it is not a waiting request again');
      expect(
        h.manager.recent('demo', limit: null),
        hasLength(executionsBefore),
        reason: 'recovery launched nothing new',
      );
      expect(queue(), hasLength(2));
      final next = view['next_for_reviewer'] as Map;
      expect(next['queue_id'], b['queue_id']);
      expect(
        next['eligible'],
        isFalse,
        reason: 'one successor: it waits for the started work and its review',
      );
      await expectLater(
        propose('${b['queue_id']}', root.id),
        throwsA(anything),
      );
    },
  );
}
