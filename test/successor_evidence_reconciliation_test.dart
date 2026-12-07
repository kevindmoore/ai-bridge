import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// A finished experiment whose review left three evidence items open, and a verification successor launched from that
/// review to re-run them (the acme-app exec_20261116_035409_9027f6 / exec_20261116_040308_fa1758 shape, in isolated
/// fixture state): a read-only inline script that crashed in its own code, a failed listing, and a compound
/// `test; analyze | tail` whose status the Bridge could not attribute. The successor's Bridge-verified passes close the
/// items they exactly re-ran; everything else stays open with its exact reason. No identifier is special-cased.
void main() {
  late Harness h;
  late String root;

  /// A replayable stream of Bash calls (command, output, failed) stamped with the current time.
  String stream(String name, List<(String, String, bool)> calls) {
    final now = DateTime.now().toUtc().toIso8601String();
    final lines = <Map<String, Object?>>[
      {'type': 'system', 'subtype': 'init', 'session_id': 's-$name', 'model': 'm', 'permissionMode': 'auto', 'apiKeySource': 'none'},
      for (final (i, (cmd, out, failed)) in calls.indexed) ...[
        {
          'type': 'assistant',
          'timestamp': now,
          'message': {
            'content': [
              {'type': 'tool_use', 'id': 'b$i', 'name': 'Bash', 'input': {'command': cmd}},
            ],
          },
        },
        {
          'type': 'user',
          'timestamp': now,
          'message': {
            'content': [
              {'type': 'tool_result', 'tool_use_id': 'b$i', 'content': out, 'is_error': failed},
            ],
          },
        },
      ],
      {'type': 'result', 'subtype': 'success', 'is_error': false, 'result': 'Done.', 'session_id': 's-$name', 'num_turns': calls.length + 1},
    ];
    final f = File('${h.tp.root.path}/$name.jsonl')..writeAsStringSync('${lines.map(jsonEncode).join('\n')}\n');
    return 'MODE=replayfile FILE=${f.path} DELAY=0';
  }

  const inline = "python3 - <<'EOF'\nimport json\nprint(json.load(open('notes/input.json'))['claims'])\nEOF";
  String listing() => 'cd $root; ls -l notes/input.json notes/other.json';
  const compound = 'flutter test test/a_test.dart; dart analyze lib | tail -1';

  late Execution original;
  late Map<String, Object?> reviewed;

  Future<void> reviewOriginal() async {
    original = await h.run(
      'Trigger polarity experiment ${stream('orig', [
        (inline, 'Exit code 1\nTraceback (most recent call last):\n  File "<stdin>", line 2, in <module>\nKeyError: \'claims\'', true),
        (listing(), 'Exit code 1\n-rw-r--r-- notes/input.json\nls: notes/other.json: No such file or directory', true),
        (compound, 'No issues found!', false),
      ])}',
    );
    await h.completion(original);
    await h.call('set_review_status', {
      'execution_id': original.id,
      'status': 'reviewed',
      'acceptance_met': false,
      'note': 'Independent review: a valid rejected experiment; three evidence items stay open for a verification run.',
    });
    reviewed = h.store.read(original)!;
  }

  Future<Execution> successor(List<(String, String, bool)> calls, {Map<String, Object?>? continuation, String? follows, bool wait = true}) async {
    final s = h.manager.start(
      'demo',
      'Verify the three open evidence items ${calls.isEmpty ? 'MODE=sleep' : stream('succ${DateTime.now().microsecondsSinceEpoch}', calls)}',
      allowRepeat: true,
      follows: follows ?? original.id,
      continuation:
          continuation ??
          {
            'kind': 'next',
            'predecessor': original.id,
            'predecessor_review': {'at': (reviewed['review'] as Map)['at']},
          },
    );
    if (!wait) return s;
    await h.manager.waitFor(s.id, const Duration(seconds: 30));
    final done = h.manager.get(s.id)!;
    await h.completion(done);
    return done;
  }

  Future<Map<String, Object?>> reconcile(
    Execution s,
    List<Map<String, Object?>> bindings, {
    bool apply = false,
    String? preview,
    String id = 'successor-reconciliation',
  }) async {
    final r = await h.tools.call(
      'reconcile_execution_evidence',
      {
        'execution_id': original.id,
        'apply': apply,
        'preview_identity': ?preview,
        'reconciliation_id': id,
        'reason': 'The linked verification successor re-ran the open checks; bind its verified passes to the original items.',
        'verification_successor': {'execution_id': s.id, 'bindings': bindings},
      },
      caller: const {'authenticated': true, 'oauth_client_id': 'local-cli'},
    );
    return (jsonDecode(r.text.substring(r.text.indexOf('{'))) as Map).cast<String, Object?>();
  }

  /// The call as a client with the older tool list makes it: no verification_successor argument at all.
  Future<Map<String, Object?>> legacy({bool apply = false, String? preview, String id = 'legacy-reconciliation'}) async {
    final r = await h.tools.call(
      'reconcile_execution_evidence',
      {
        'execution_id': original.id,
        'apply': apply,
        'preview_identity': ?preview,
        'reconciliation_id': id,
        'reason': 'Reconcile the original from the evidence its verification run retained.',
      },
      caller: const {'authenticated': true, 'oauth_client_id': 'local-cli'},
    );
    return (jsonDecode(r.text.substring(r.text.indexOf('{'))) as Map).cast<String, Object?>();
  }

  Future<String> refusal(Future<Object?> f) async {
    try {
      await f;
    } on ToolError catch (error) {
      return error.message;
    }
    fail('expected a refusal');
  }

  List<String> blockerIds(Map<String, Object?> record) => [
    for (final b in ((record['verification'] as Map)['blockers'] as List? ?? const []).whereType<Map>()) '${b['evidence_id']}',
  ];

  /// What the Monitor shows for the original: its live evidence reconciliation, summary progress and stored record.
  Future<({List<String> unresolved, List<String> corrected, String headline})> monitor() async {
    final now = await h.monitor.currentEvidence(h.manager.get(original.id)!);
    final summary = await h.monitor.summary(h.manager.get(original.id)!);
    final tests = (summary['progress'] as Map)['tests'] as Map;
    expect((tests['reconciliation'] as Map)['counts'], now['counts'], reason: 'the detail view and the live headline agree');
    List<String> ids(Object? xs) => [for (final x in (xs as List? ?? const []).whereType<Map>()) '${x['event_id'] ?? x['id']}'];
    return (
      unresolved: [...ids(now['current_failures']), ...ids(now['unknown_checks']), ...ids(now['other_errors'])],
      corrected: ids(now['corrected_failures']),
      headline: '${now['headline']}',
    );
  }

  setUp(() async {
    h = await Harness.create();
    root = h.tp.projectDir;
    Directory('$root/notes').createSync(recursive: true);
    File('$root/notes/input.json').writeAsStringSync('{"a":1}');
    File('$root/notes/other.json').writeAsStringSync('{"b":2}');
    await reviewOriginal();
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  test('the reported shape: a linked verification successor closes exactly the items it re-ran, audited and idempotent, and launches nothing', () async {
    expect(blockerIds(reviewed), ['ev_200', 'ev_400', 'ev_600']);
    // Before the extension this refusal was the only answer once the successor existed.
    final s = await successor([
      (inline.replaceFirst("['claims']", "['a']"), '1', false),
      (listing(), '-rw-r--r-- notes/input.json\n-rw-r--r-- notes/other.json', false),
      ('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false),
      ('dart analyze lib', 'Analyzing lib...\nNo issues found!', false),
    ]);
    // A caller that does not name the successor (an older tool list) is no longer stopped by the occupying-successor
    // guard: the linked successor is detected, and each open item is reported on its own.
    final plain = await legacy(apply: false, id: 'plain');
    expect(plain['verification_successor'], s.id);
    expect(plain['verification_successor_detected'], isTrue);

    final executions = h.manager.recent('demo', limit: null).length;
    final stdout = File(original.stdoutPath).readAsStringSync();
    final bindings = [
      {'original_event_id': 'ev_200', 'replacement_event_ids': ['ev_200']},
      {'original_event_id': 'ev_400', 'replacement_event_ids': ['ev_400']},
      {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_600', 'ev_800']},
    ];
    final preview = await reconcile(s, bindings);
    expect(h.store.read(original), reviewed, reason: 'a preview writes nothing');
    expect(File('${original.dir}/successor_verifications.json').existsSync(), isFalse);
    final verdicts = {for (final b in (preview['successor_bindings'] as List).cast<Map>()) b['original_event_id']: b};
    expect(verdicts['ev_400']!['verified'], isTrue);
    expect((verdicts['ev_400']!['facts'] as Map)['match'], 'identical_command');
    expect(verdicts['ev_600']!['verified'], isTrue);
    expect((verdicts['ev_600']!['facts'] as Map)['match'], 'plain_form_segments');
    expect(verdicts['ev_200']!['verified'], isFalse, reason: 'a substitute inspection is not the original command');
    expect('${verdicts['ev_200']!['problems']}', contains('No replacement re-ran'));
    expect([for (final b in (preview['remaining_blockers'] as List).cast<Map>()) b['evidence_id']], ['ev_200']);

    final applied = await reconcile(s, bindings, apply: true, preview: preview['preview_identity'] as String);
    expect(applied['launch_state'], 'not_launched');
    final after = h.store.read(original)!;
    expect(blockerIds(after), ['ev_200'], reason: 'the unmatched item stays open with its own reason');
    expect(after['review'], reviewed['review'], reason: 'the review and its acceptance verdict are untouched');
    expect((after['review'] as Map)['acceptance_met'], isFalse);
    final audit = (after['evidence_reconciliations'] as List).single as Map;
    expect(audit['verification_successor'], s.id);
    final recorded = jsonDecode(File('${original.dir}/successor_verifications.json').readAsStringSync()) as List;
    expect(recorded.single['id'], 'successor-reconciliation');
    expect([for (final b in recorded.single['bindings'] as List) b['original_event_id']], ['ev_400', 'ev_600']);
    final resolutions = {
      for (final r in ((after['verification'] as Map)['check_resolutions'] as List).cast<Map>()) r['event_id']: r['resolution'] as Map,
    };
    expect(resolutions['ev_600']!['successor_execution_id'], s.id);
    expect(File(original.stdoutPath).readAsStringSync(), stdout, reason: 'execution history is never rewritten');
    expect(h.manager.recent('demo', limit: null).length, executions, reason: 'reconciliation never launches work');

    final shown = await monitor();
    expect(shown.unresolved, ['ev_200']);
    expect(shown.corrected, containsAll(['ev_400', 'ev_600']));

    // Retry: the same request is a no-op, and a forced reclassification re-verifies the bindings to the same result.
    final again = await reconcile(s, bindings, apply: true, preview: preview['preview_identity'] as String);
    expect(again['unchanged'], isTrue);
    await h.store.reclassify(h.manager.get(original.id)!, force: true);
    expect(blockerIds(h.store.read(original)!), ['ev_200']);
    expect((jsonDecode(File('${original.dir}/successor_verifications.json').readAsStringSync()) as List).length, 1);
    await h.restart();
    expect(blockerIds(h.store.read(h.manager.get(original.id)!)!), ['ev_200'], reason: 'the closure survives a restart');
  });

  test('without naming the successor: open items are matched automatically, reported one by one, and applied once', () async {
    const hashes = 'shasum -a 256 -c <(head -1 notes/sums.sha256)';
    final s = await successor([
      (inline.replaceFirst("['claims']", "['a']"), '1', false),
      (listing(), '-rw-r--r-- notes/input.json\n-rw-r--r-- notes/other.json', false),
      ('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false),
      // The hash check re-run inside a pipeline: its status is unknown, exactly like the reported ev_3500.
      ('$hashes | tail -1', 'notes/input.json: OK', false),
    ]);
    final executions = h.manager.recent('demo', limit: null).length;
    final preview = await legacy();
    expect(h.store.read(original), reviewed, reason: 'a preview writes nothing');
    final verdicts = {for (final b in (preview['successor_bindings'] as List).cast<Map>()) b['original_event_id']: b};
    expect(verdicts.keys, ['ev_200', 'ev_400', 'ev_600'], reason: 'every open item is reported individually');
    expect(verdicts['ev_200']!['verified'], isFalse);
    expect('${verdicts['ev_200']!['problems']}', contains('No check or command in ${s.id} re-ran ev_200'));
    expect(verdicts['ev_400']!['verified'], isTrue);
    expect(verdicts['ev_400']!['replacement_event_ids'], ['ev_400']);
    expect(verdicts['ev_600']!['verified'], isFalse, reason: 'the analyzer segment was never re-run');
    expect('${verdicts['ev_600']!['problems']}', contains('No replacement re-ran: "dart analyze lib"'));
    expect([for (final b in (preview['remaining_blockers'] as List).cast<Map>()) b['evidence_id']], ['ev_200', 'ev_600']);

    final applied = await legacy(apply: true, preview: preview['preview_identity'] as String);
    expect(applied['launch_state'], 'not_launched');
    final after = h.store.read(original)!;
    expect(blockerIds(after), ['ev_200', 'ev_600']);
    expect(after['review'], reviewed['review']);
    // Repeated apply: no second audit entry and no second binding record.
    final again = await legacy(apply: true, preview: preview['preview_identity'] as String);
    expect(again['unchanged'], isTrue);
    expect((h.store.read(original)!['evidence_reconciliations'] as List).length, 1);
    final recorded = jsonDecode(File('${original.dir}/successor_verifications.json').readAsStringSync()) as List;
    expect(recorded.length, 1);
    expect([for (final b in recorded.single['bindings'] as List) b['original_event_id']], ['ev_400']);
    expect(h.manager.recent('demo', limit: null).length, executions, reason: 'reconciliation never launches work');
    final shown = await monitor();
    expect(shown.unresolved, ['ev_600', 'ev_200']);
    expect(shown.corrected, ['ev_400']);
  });

  test('an unknown re-run of a hash check (the ev_3500 shape) is reported unverified, never counted', () async {
    // An original whose compound check includes a hash verification, reviewed, then re-run by its verification successor:
    // the tests pass plainly, but the hash check's retained exit status belongs to a process substitution, so the Bridge
    // cannot establish its result.
    const hash = 'shasum -a 256 -c <(head -1 notes/sums.sha256)';
    File('$root/notes/sums.sha256').writeAsStringSync('x  notes/input.json\n');
    original = await h.run('Hash experiment ${stream('hash-orig', [('flutter test test/a_test.dart; $hash; wc -l notes/input.json', 'notes/input.json: OK\n1 notes/input.json', false)])}');
    await h.completion(original);
    await h.call('set_review_status', {
      'execution_id': original.id,
      'status': 'reviewed',
      'acceptance_met': false,
      'note': 'Independent review: the hash verification result is not established; verify it in a follow-up run.',
    });
    reviewed = h.store.read(original)!;
    expect(blockerIds(reviewed), ['ev_200']);
    final s = await successor([
      ('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false),
      ('$hash > .runs/hash.out 2>&1; echo "exit=\$?" >> .runs/hash.out', '', false),
    ]);
    File('$root/.runs/hash.out')
      ..createSync(recursive: true)
      ..writeAsStringSync('notes/input.json: OK\nexit=0\n')
      ..setLastModifiedSync(s.finishedAt!.subtract(const Duration(milliseconds: 1)));
    final step = (await h.review.facts(s)).checks.firstWhere((c) => c['derived_from'] != null);
    expect(step['status'], 'unknown', reason: 'the successor\'s own classification of the re-run hash check');
    final preview = await legacy();
    final v = (preview['successor_bindings'] as List).cast<Map>().single;
    expect(v['original_event_id'], 'ev_200');
    expect(v['replacement_event_ids'], ['ev_200', 'ev_400/${step['step']}']);
    expect(v['verified'], isFalse);
    expect('${v['problems']}', contains('ev_400/${step['step']} in ${s.id} is unknown, not a Bridge-verified pass'));
    expect('${v['problems']}', contains('No replacement re-ran: "wc -l notes/input.json"'), reason: 'every problem of the item is reported, not only the first');
    expect(await refusal(legacy(apply: true, preview: preview['preview_identity'] as String)), contains('No binding to ${s.id} is verified'));
    expect(h.store.read(original), reviewed);
    expect((await monitor()).unresolved, ['ev_200']);
  });

  test('a wrapped re-run, a mismatched command or changed inputs leave the item open with the exact reason', () async {
    final s = await successor([
      ('flutter test test/a_test.dart | tail -3', 'done', false),
      ('dart analyze lib/other', 'Analyzing other...\nNo issues found!', false),
      (listing(), '-rw-r--r-- notes/input.json\n-rw-r--r-- notes/other.json', false),
    ]);
    // The successor's change record names an input of the listing.
    File(s.diffPath).writeAsStringSync('diff --git a/notes/other.json b/notes/other.json\n--- a/notes/other.json\n+++ b/notes/other.json\n');
    final preview = await reconcile(s, [
      {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200', 'ev_400']},
      {'original_event_id': 'ev_400', 'replacement_event_ids': ['ev_600']},
    ]);
    final verdicts = {for (final b in (preview['successor_bindings'] as List).cast<Map>()) b['original_event_id']: b};
    expect('${verdicts['ev_600']!['problems']}', contains('is unknown, not a Bridge-verified pass'));
    expect('${verdicts['ev_400']!['problems']}', contains('changed inputs of ev_400'));
    expect(preview['remaining_blockers'], hasLength(3));
    final message = await refusal(reconcile(s, [
      {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_400']},
    ], apply: true, preview: preview['preview_identity'] as String));
    expect(message, anyOf(contains('preview again'), contains('No binding')));
    final unverified = await reconcile(s, [
      {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_400']},
    ]);
    expect(
      '${((unverified['successor_bindings'] as List).single as Map)['problems']}',
      allOf(contains('No replacement re-ran'), contains('not part of the original command')),
    );
    expect(
      await refusal(reconcile(s, [
        {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_400']},
      ], apply: true, preview: unverified['preview_identity'] as String)),
      contains('No binding to ${s.id} is verified'),
    );
    expect(h.store.read(original), reviewed, reason: 'nothing was recorded');
    expect(File('${original.dir}/successor_verifications.json').existsSync(), isFalse);
    expect((await monitor()).unresolved, containsAll(['ev_200', 'ev_400', 'ev_600']));
  });

  test('a missing retained output never closes an item, and a recorded binding lapses when its artifact disappears', () async {
    const retained = 'dart analyze lib > .runs/analyze.out 2>&1; echo "exit=\$?" >> .runs/analyze.out';
    final s = await successor([
      ('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false),
      (retained, '', false),
    ]);
    final out = File('$root/.runs/analyze.out');
    final checks = (await h.review.facts(s)).checks;
    final step = checks.firstWhere((c) => c['derived_from'] != null)['step'];
    final binding = [
      {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200', 'ev_400/$step']},
    ];
    final missing = await reconcile(s, binding);
    expect('${((missing['successor_bindings'] as List).single as Map)['problems']}', contains('ev_400/$step'));
    out
      ..createSync(recursive: true)
      ..writeAsStringSync('Analyzing lib...\nNo issues found!\nexit=0\n')
      ..setLastModifiedSync(s.finishedAt!.subtract(const Duration(milliseconds: 1)));
    final preview = await reconcile(s, binding);
    expect(((preview['successor_bindings'] as List).single as Map)['verified'], isTrue, reason: '${preview['successor_bindings']}');
    final facts = (((preview['successor_bindings'] as List).single as Map)['facts'] as Map)['replacements'] as List;
    expect((facts.last as Map)['retained_output'], containsPair('path', '.runs/analyze.out'));
    await reconcile(s, binding, apply: true, preview: preview['preview_identity'] as String);
    expect(blockerIds(h.store.read(original)!), ['ev_200', 'ev_400']);
    out.deleteSync();
    await h.store.reclassify(h.manager.get(original.id)!, force: true);
    expect(blockerIds(h.store.read(original)!), ['ev_200', 'ev_400', 'ev_600'], reason: 'the binding lapses and the item blocks again');
  });

  test('a successor that follows the original without being launched from its review is unrelated', () async {
    final manual = await successor([('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false)], continuation: {'kind': 'next'});
    expect(await refusal(reconcile(manual, const [{'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200']}])), contains('is not a successor of ${original.id}'));
    // Without naming it, the existing guard still refuses, now saying why this successor cannot supply evidence.
    final guarded = await refusal(legacy());
    expect(guarded, contains('Reconciliation requires the latest finished execution without an active task or occupying successor.'));
    expect(guarded, contains('${manual.id} cannot supply evidence for ${original.id}: ${manual.id} is not a successor'));
    expect(h.store.read(original), reviewed);
  });

  test('a successor launched from a different review cannot supply evidence', () async {
    final stale = await successor(
      [('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false)],
      continuation: {'kind': 'next', 'predecessor': original.id, 'predecessor_review': {'at': '2026-01-01T00:00:00Z'}},
    );
    expect(await refusal(reconcile(stale, const [{'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200']}])), contains('was not launched from the current review'));
  });

  test('a linked successor that is no longer the latest work cannot supply evidence', () async {
    final linked = await successor([('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false)]);
    await successor([('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false)], follows: linked.id, continuation: {'kind': 'next', 'predecessor': linked.id});
    expect(await refusal(reconcile(linked, const [{'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200']}])), contains('moved on past the verification run'));
  });

  test('an active verification successor cannot supply evidence', () async {
    final running = await successor(const [], wait: false);
    for (var i = 0; i < 100 && h.manager.get(running.id)!.state != ExecutionState.running; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(await refusal(reconcile(running, const [{'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200']}])), contains('A task is active'));
    expect(h.store.read(original), reviewed);
  });

  test('a refused apply leaves nothing behind and the same request succeeds on retry', () async {
    final s = await successor([
      ('flutter test test/a_test.dart', '00:02 +4: All tests passed!', false),
      ('dart analyze lib', 'Analyzing lib...\nNo issues found!', false),
    ]);
    const bindings = [
      {'original_event_id': 'ev_600', 'replacement_event_ids': ['ev_200', 'ev_400']},
    ];
    final preview = await reconcile(s, bindings, id: 'retry-me');
    // A disposition refused inside the same audited step rolls the binding back with the record.
    final r = h.tools.call('reconcile_execution_evidence', {
      'execution_id': original.id,
      'apply': true,
      'preview_identity': preview['preview_identity'],
      'reconciliation_id': 'retry-me',
      'reason': 'The linked verification successor re-ran the open checks; bind its verified passes to the original items.',
      'verification_successor': {'execution_id': s.id, 'bindings': bindings},
      'record_rejected_experiment': {'hypothesis_id': '', 'candidate_disposition': 'reverted'},
    }, caller: const {'authenticated': true, 'oauth_client_id': 'local-cli'});
    expect(await refusal(r), contains('hypothesis_id'));
    expect(h.store.read(original), reviewed);
    expect(File('${original.dir}/successor_verifications.json').existsSync(), isFalse);
    final retried = await reconcile(s, bindings, apply: true, preview: preview['preview_identity'] as String, id: 'retry-me');
    expect(retried['launch_state'], 'not_launched');
    expect(blockerIds(h.store.read(original)!), ['ev_200', 'ev_400']);
  });
}
