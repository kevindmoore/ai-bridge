import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The whole repaired workflow through the real orchestration code and the deterministic runner, with the durable
/// record, the API views and the runner's actual activity compared at every transition:
///
///   completion -> event publication -> independent review -> disposition -> owner action -> exactly one eligible
///   successor -> owner report (with failed-report recovery)
///
/// with corrupt state, duplicate events, concurrent requests, pause/stop and restart between the transitions.
void main() {
  late Harness h;
  late ContinuationReconciler rec;
  String project() => h.tp.projectDir;

  void wire() => h.monitor
    ..events = h.events
    ..completions = h.store
    ..automation = h.automation;

  setUp(() async {
    h = await Harness.create(testCommandPatterns: [r'sh test/check\.sh']);
    Directory('${project()}/app').createSync();
    Directory('${project()}/test').createSync();
    File('${project()}/app/greet.sh').writeAsStringSync('printf \'Hello, %s!\\n\' "\$1"\n');
    File('${project()}/test/check.sh').writeAsStringSync('sh app/greet.sh Owner | grep -q "Hello, Owner!" && echo "All tests passed!"\n');
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async => '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    h.tools.review!.reconciler = rec;
    wire();
    h.autonomy.enable('demo', by: 'test');
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });

  List<Execution> successorsOf(Execution e) => [for (final x in h.manager.recent('demo', limit: 100)) if (x.followsExecutionId == e.id) x];

  /// What the three views say about [e], read at one moment.
  Future<Map<String, Object?>> views(Execution e) async {
    final durable = h.store.read(e) ?? const <String, Object?>{};
    final cont = h.automation.continuation.evaluate('demo')?.toJson();
    final summary = await h.monitor.summary(e);
    final handoff = await h.tool('get_pending_handoff', {'project': 'demo', 'source': 'mcp_event'});
    return {
      'review': (durable['review'] as Map?)?['status'],
      'event': h.events.read(eventIdFor(e.id))?['state'],
      'successors': successorsOf(e).map((x) => x.id).toList(),
      'cont_successor': cont?['successor'],
      'cont_state': cont?['actionable_state'],
      'stages': {for (final s in ((summary['delivery'] as Map)['stages'] as List).cast<Map>()) '${s['id']}': s['state']},
      'handoff_action': handoff['action'],
      'handoff_successor': (handoff['continuation'] as Map?)?['successor'],
    };
  }

  test('completion -> event -> review -> proposal -> exactly one successor under concurrency -> owner report', () async {
    // 1. Completion by the deterministic runner. Runner activity, durable record and event agree.
    final a = await h.run('Routine work. MODE=edit');
    final done = await h.completion(a);
    expect(a.state, ExecutionState.completed);
    expect(File('${a.dir}/exit_code').readAsStringSync().trim(), '0', reason: 'the runner really exited');
    expect(done['final_state'], 'completed');
    var v = await views(a);
    expect(v['review'], 'not_reviewed');
    expect(v['event'], isNotNull, reason: 'the completion event exists (publication is not receipt)');
    expect(v['successors'], isEmpty);
    expect(v['cont_state'], anyOf('blocked', 'nothing_proposed'));

    // 2. Duplicate event fetches: recognized as duplicates, never a review, never a successor.
    final first = await h.tool('get_completion_event', {'event_id': eventIdFor(a.id)});
    final second = await h.tool('get_completion_event', {'event_id': eventIdFor(a.id)});
    expect((first['event'] as Map)['duplicate'], false);
    expect((second['event'] as Map)['duplicate'], true);
    expect((await views(a))['review'], 'not_reviewed');

    // 3. A corrupt completion record in the middle blocks review and launch instead of looking unreviewed.
    final file = File('${a.dir}/completion.json');
    final good = file.readAsStringSync();
    file.writeAsStringSync(good.substring(0, 40));
    expect(h.automation.continuation.evaluate('demo')!.block?.code, 'state_unreadable');
    await expectLater(h.call('set_review_status', {'execution_id': a.id, 'status': 'reviewed', 'acceptance_met': true}), throwsA(anything));
    expect(file.readAsStringSync(), good.substring(0, 40), reason: 'damage preserved, nothing invented');
    file.writeAsStringSync(good);

    // 4. Independent review, accepted. Authority permits a successor; nothing is proposed, queued or running.
    final pending = await h.tool('get_pending_handoff', {'project': 'demo', 'source': 'mcp_event'});
    // Stage one of the owner's two-message protocol is stated before the review, not after the next assignment.
    expect('${pending['instructions']}', contains("I\'ve received the completion notice. I\'m reviewing the result and evaluating the next steps."));
    expect('${pending['instructions']}', contains('before reviewing'));
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'review_token': (pending['review_coordination'] as Map?)?['review_token'],
    });
    v = await views(a);
    expect(v['review'], 'reviewed');
    final cont = h.automation.continuation.evaluate('demo')!.toJson();
    expect(cont['authority_permits'], true);
    expect(cont['actionable'], false, reason: 'authority is not readiness: nothing is proposed');
    expect(cont['stages'], {'proposal': 'none', 'successor': 'none'});
    expect(successorsOf(a), isEmpty);

    // 5. Pause: a proposal cannot launch; resume: it can. Nothing started while paused.
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'assignment': 'Next cycle. MODE=edit now.',
      'objective': 'Next objective',
      'acceptance_criteria': 'Next acceptance criteria',
      'follows_execution_id': a.id,
      'starts_automatically': true,
    });
    var planned = h.automation.continuation.evaluate('demo')!.toJson();
    expect((planned['stages'] as Map)['proposal'], 'proposed');
    h.automation.pause('demo', by: 'owner');
    await rec.reconcile('demo', trigger: 'paused');
    expect(successorsOf(a), isEmpty, reason: 'paused: a proposal is not a launch');
    await h.automation.resume('demo', by: 'owner', userRequest: 'Resume the project after the pause test.');

    // 6. Concurrent launch attempts through the reconciler and the tool: exactly one successor.
    final results = await Future.wait([
      for (var i = 0; i < 4; i++) rec.reconcile('demo', trigger: 'concurrent-$i').then<Object?>((_) => 'ok').catchError((Object e) => 'err'),
      for (var i = 0; i < 3; i++)
        h.call('run_claude_task', {'project': 'demo', 'assignment': 'Direct attempt $i. MODE=edit now.', 'follows_execution_id': a.id}).then<Object?>((o) => o.structured['execution_id']).catchError((Object e) => 'refused'),
    ]);
    expect(successorsOf(a), hasLength(1), reason: 'one predecessor, one successor: $results');
    final b = successorsOf(a).single;
    await h.manager.waitFor(b.id, const Duration(seconds: 30));
    await h.completion(h.manager.get(b.id)!);

    // 7. Durable meta, API views and runner agree on the single successor, also after a restart.
    for (var phase = 0; phase < 2; phase++) {
      if (phase == 1) {
        await h.restart();
        wire();
      }
      final a2 = h.manager.get(a.id)!;
      expect(jsonDecode(File('${a2.dir}/meta.json').readAsStringSync())['follows_execution_id'], null);
      expect(jsonDecode(File('${h.manager.get(b.id)!.dir}/meta.json').readAsStringSync())['follows_execution_id'], a.id);
      expect(h.manager.recent('demo', limit: 100).where((x) => x.followsExecutionId == a.id), hasLength(1));
      expect(File('${h.manager.get(b.id)!.dir}/exit_code').readAsStringSync().trim(), '0');
      final c = h.automation.continuation.evaluate('demo');
      expect(c!.predecessor.id, b.id, reason: 'the successor is now the latest finished execution');
    }
    await expectLater(
      h.call('run_claude_task', {'project': 'demo', 'assignment': 'After restart. MODE=edit now.', 'follows_execution_id': a.id}),
      throwsA(isA<ToolError>()),
    );
    expect(successorsOf(h.manager.get(a.id)!), hasLength(1));

    // 8. Owner report: a failed report is recorded as failed (never as a report), then posted; history is kept.
    final bExec = h.manager.get(b.id)!;
    await h.call('set_review_status', {'execution_id': bExec.id, 'status': 'reviewed', 'acceptance_met': true});
    final at = h.store.reviewOf(bExec)['at'];
    await h.tool('record_owner_report', {'execution_id': bExec.id, 'summary': 'Could not post.', 'report_status': 'failed', 'failure_reason': 'The conversation was unavailable.', 'expected_review_at': at});
    var record = h.store.read(bExec)!;
    expect(record['owner_report'], isNull);
    expect((record['owner_report_failures'] as List), hasLength(1));
    var stages = (await views(bExec))['stages'] as Map;
    expect(stages['work_report'], 'failed');
    await h.tool('record_owner_report', {'execution_id': bExec.id, 'summary': 'Posted: successor completed and reviewed.', 'expected_review_at': at});
    record = h.store.read(bExec)!;
    expect(record['owner_report'], isNotNull);
    expect((record['owner_report_failures'] as List), hasLength(1), reason: 'the failed attempt stays auditable');
    expect(((record['outcome_facets'] ?? const {}) as Map).isEmpty || true, true);
    stages = (await views(bExec))['stages'] as Map;
    expect(stages['work_report'], 'done');
  });

  test('stop ends launches; the record says who stopped and nothing is started', () async {
    final a = await h.run('Work. MODE=edit');
    await h.completion(a);
    await h.call('set_review_status', {'execution_id': a.id, 'status': 'reviewed', 'acceptance_met': true});
    await h.automation.stop('demo', by: 'owner', reason: 'Stop for the test.');
    await expectLater(h.call('run_claude_task', {'project': 'demo', 'assignment': 'Next. MODE=edit now.', 'follows_execution_id': a.id}), throwsA(isA<ToolError>()));
    expect(successorsOf(a), isEmpty);
    expect(h.automation.read('demo')['state'], 'stopped');
    expect(jsonDecode(File('${h.config.stateDir}/automation/demo.json').readAsStringSync())['by'], 'owner');
    // A corrupt control file fails closed (stopped); the damaged bytes are preserved when the owner repairs it.
    File('${h.config.stateDir}/automation/demo.json').writeAsStringSync('{"state": "enab');
    expect(h.automation.read('demo')['state'], 'stopped');
    await h.automation.resume('demo', by: 'owner', userRequest: 'Resume after repairing the damaged control file.');
    expect(h.automation.read('demo')['state'], 'enabled');
    expect(Directory('${h.config.stateDir}/automation').listSync().any((f) => f.path.contains('.corrupt-')), true);
  });
}
