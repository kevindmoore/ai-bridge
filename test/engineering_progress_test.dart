import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/engineering_progress.dart';
import 'package:ai_bridge/src/monitor/evaluation_counter.dart';
import 'package:ai_bridge/src/monitor/monitor_events.dart';
import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:test/test.dart';

import 'support.dart';

const root = '/work/project';

String _ts(int s) => DateTime.utc(2026, 10, 26, 2, 0, s).toIso8601String();

String use(String id, String name, Map input, int s) => jsonEncode({
  'type': 'assistant',
  'timestamp': _ts(s),
  'message': {
    'content': [
      {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
    ],
  },
});

String result(String id, String content, int s, {bool err = false}) =>
    jsonEncode({
      'type': 'user',
      'timestamp': _ts(s),
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': id,
            'content': content,
            'is_error': err,
          },
        ],
      },
    });

ExecutionMetrics metricsOf(List<String> lines) {
  final p = EventParser(projectRoot: root);
  final m = ExecutionMetrics();
  for (var i = 0; i < lines.length; i++) {
    p.parseLine(lines[i], i + 1).forEach(m.apply);
  }
  return m;
}

/// The engineering milestones of Acme App Cycle 18 as the owner stated
/// them, with the evidence each one can have.
final cycle18 = normalizeMilestones([
  {'title': 'Analyze the three incorrect answers and remaining regressions'},
  {
    'title': 'Implement general grounding corrections',
    'evidence': [
      {'kind': 'edits', 'match': 'lib/'},
    ],
  },
  {'title': 'Recover previously correct answers'},
  {
    'title': 'Run offline capture-replay regression tests',
    'evidence': [
      {'kind': 'check', 'match': 'search_capture_replay_test'},
    ],
  },
  {
    'title': 'Complete the 204-question real-Gemma evaluation',
    'evidence': [
      {
        'kind': 'command',
        'match': 'live_search_acceptance.dart',
        'progress': {
          'root': 'runs',
          'file': 'traces.jsonl',
          'total': 204,
          'key': 'id',
          'group_by': 'trace.presentation',
        },
      },
    ],
  },
  {'title': 'Compare accuracy and latency against the baseline'},
  {
    'title': 'Run focused tests and update STATUS.md',
    'evidence': [
      {'kind': 'check'},
      {'kind': 'status_file'},
    ],
  },
  {
    'title': 'Await independent ChatGPT review',
    'evidence': [
      {'kind': 'review'},
    ],
  },
]);

void main() {
  late Directory tmp;
  late Execution e;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('eng-');
    e =
        Execution(
            id: 'exec_20261026_020000_abcdef',
            projectId: 'p',
            dir: tmp.path,
            createdAt: DateTime.utc(2026, 10, 26, 1, 59),
            promptSha256: 'x',
            promptChars: 1,
            sessionMode: 'new',
          )
          ..state = ExecutionState.running
          ..startedAt = DateTime.now().toUtc().subtract(
            const Duration(minutes: 1),
          );
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Map<String, Object?> judge(
    List<String> lines, {
    List<Map<String, Object?>>? milestones,
    Map<String, Object?> evidence = const {},
    Map? review,
    String? blocker,
    EvaluationCounter? counter,
  }) {
    final m = metricsOf(lines);
    return engineeringProgress(
      milestones: milestones ?? cycle18,
      source: 'registered by the owner',
      criteria: const [],
      cx: EvidenceContext(
        e: e,
        m: m,
        checks: m.checks(ended: !isActive(e.state)),
        evidence: evidence,
        review: review,
        decisionBlocker: blocker,
        statusFile: 'STATUS.md',
        projectRoot: tmp.path,
        counter: counter ?? EvaluationCounter(),
      ),
    );
  }

  Map<String, String> states(Map<String, Object?> g) => {
    for (final m in (g['milestones'] as List).cast<Map>())
      '${m['id']}': '${m['state']}',
  };

  group('1. extraction and registration', () {
    test('stable ids, validated evidence, nothing project-specific', () {
      expect(cycle18.map((m) => m['id']), [for (var i = 1; i <= 8; i++) 'm$i']);
      expect(cycle18.first['evidence'], [
        {'kind': 'none'},
      ]);
      expect(
        () => normalizeMilestones([
          {
            'title': 'x y z',
            'evidence': [
              {'kind': 'command'},
            ],
          },
        ]),
        throwsA(isA<ToolError>()),
      );
      expect(
        () => normalizeMilestones([
          {
            'title': 'x y z',
            'evidence': [
              {'kind': 'guess'},
            ],
          },
        ]),
        throwsA(isA<ToolError>()),
      );
      expect(() => normalizeMilestones([]), throwsA(isA<ToolError>()));
    });

    test('derived from an assignment\'s own structure', () {
      const prompt = '''
Context: read STATUS.md first.

Work:
1. Fix the parser so empty lines are kept.
2. Prefer one general correction.

Validation:
- Offline first: test/parser_test.dart over the samples.
- Then the full run with tool/run_eval.dart and the same ledger.
- Grade every unknown answer by hand.

Update STATUS.md with the results.
''';
      final m = deriveMilestones(prompt, 'STATUS.md');
      expect(m.map((x) => x['title']), [
        'Fix the parser so empty lines are kept',
        'Prefer one general correction',
        'Offline first: test/parser_test.dart over the samples',
        'Then the full run with tool/run_eval.dart and the same ledger',
        'Grade every unknown answer by hand',
        'Update STATUS.md',
        'Independent ChatGPT review',
      ]);
      expect(
        m.map((x) => (x['evidence'] as List).map((p) => p['kind']).join('+')),
        ['edits', 'none', 'check', 'command', 'none', 'status_file', 'review'],
      );
      expect((m[2]['evidence'] as List).single['match'], 'parser_test.dart');
      // Naming the status file is not updating it.
      final read = deriveMilestones(
        '1. Read STATUS.md and the evidence.\n2. Improve the cache.\n',
        'STATUS.md',
      );
      expect(read.map((x) => (x['evidence'] as List).single['kind']), [
        'none',
        'edits',
        'review',
      ]);
    });

    test('registered once; a replacement keeps history; restart-safe', () {
      MilestoneStore.register(
        e,
        cycle18,
        source: 'registered by the owner',
        by: 't',
      );
      expect(
        () => MilestoneStore.register(e, cycle18, source: 's', by: 't'),
        throwsA(isA<ToolError>()),
      );
      final again = MilestoneStore.of(e, 'STATUS.md')!;
      expect(again.source, 'registered by the owner');
      expect(jsonEncode(again.list), jsonEncode(cycle18));
      MilestoneStore.register(
        e,
        cycle18.sublist(0, 2),
        source: 'registered by the owner',
        by: 't',
        replace: true,
      );
      final r = MilestoneStore.read(e)!;
      expect((r['milestones'] as List).length, 2);
      expect(
        ((r['history'] as List).single as Map)['milestones'],
        hasLength(8),
      );
    });

    test('derived milestones are never written by a read', () {
      File(e.promptPath).writeAsStringSync('1. Fix the bug.\n');
      final m = MilestoneStore.of(e, 'STATUS.md')!;
      expect(m.source, 'derived');
      expect(File(MilestoneStore.pathOf(e)).existsSync(), isFalse);
    });
  });

  group('2-4. states, evidence and reopening', () {
    test('transitions follow evidence only', () {
      // Nothing started: pending, and steps without a Bridge check wait for
      // the review; none of it is an error.
      expect(states(judge([])), {
        'm1': 'review_pending',
        'm2': 'pending',
        'm3': 'review_pending',
        'm4': 'pending',
        'm5': 'pending',
        'm6': 'review_pending',
        'm7': 'pending',
        'm8': 'pending',
      });
      final working = judge([
        use('e1', 'Edit', {'file_path': '$root/lib/a.dart'}, 1),
        result('e1', 'ok', 2),
        use('t1', 'Bash', {
          'command': 'flutter test test/search_capture_replay_test.dart',
        }, 3),
      ]);
      expect(states(working)['m2'], 'in_progress');
      expect(states(working)['m4'], 'in_progress');
      expect(
        working['current_phase'],
        'Implement general grounding corrections',
      );
      // Edits complete only with the bridge's final snapshot.
      e
        ..state = ExecutionState.completed
        ..finishedAt = DateTime.utc(2026, 10, 26, 3);
      final done = judge(
        [
          use('e1', 'Edit', {'file_path': '$root/lib/a.dart'}, 1),
          result('e1', 'ok', 2),
        ],
        evidence: {
          'git': {
            'available': true,
            'changed_files': ['M lib/a.dart', 'M STATUS.md'],
          },
          'status_file': {'changed': true},
        },
      );
      expect(states(done)['m2'], 'completed');
      expect(states(done)['m8'], 'review_pending');
      final reviewed = judge(
        [],
        evidence: {
          'status_file': {'changed': true},
        },
        review: {'status': 'reviewed', 'acceptance_met': true, 'at': 't'},
      );
      expect(states(reviewed)['m8'], 'completed');
      // A step the Bridge cannot check completes only by the independent
      // review's acceptance, and says so.
      final m1 = (reviewed['milestones'] as List).cast<Map>().first;
      expect([m1['state'], m1['verifiable']], ['completed', false]);
      expect(m1['detail'], contains('Accepted by the independent ChatGPT'));
      final corrected = judge(
        [],
        evidence: {
          'status_file': {'changed': true},
        },
        review: {'status': 'needs_correction'},
      );
      expect(states(corrected)['m1'], 'not_accepted');
      expect(states(corrected)['m8'], 'failed');
      final blocked = judge(
        [],
        evidence: {
          'status_file': {'changed': true},
        },
        review: {'status': 'reviewed', 'user_decision_required': true},
        blocker: 'user decision dec-1 is pending (protected_operation)',
      );
      expect(states(blocked)['m8'], 'blocked');
      // No snapshot at all: an expected record missing, not a failure.
      expect(states(blocked)['m2'], 'unavailable');
      expect(blocked['next'], containsPair('id', 'm4'));
    });

    test('unverifiable steps and unverified outcomes never complete', () {
      final g = judge([
        use('c1', 'Bash', {
          'command': 'dart run tool/live_search_acceptance.dart run',
        }, 1),
        result('c1', 'done', 2),
        use('t1', 'Bash', {
          'command':
              'flutter test test/search_capture_replay_test.dart | tail -3',
        }, 3),
        result('t1', '(truncated)', 4),
      ]);
      final ms = (g['milestones'] as List).cast<Map>();
      expect(ms[0], containsPair('verifiable', false));
      expect(ms[0]['state'], 'review_pending');
      // Exit 0 alone, and a piped test run, are not evidence of success.
      expect(ms[4]['state'], 'in_progress');
      expect(ms[4]['detail'], contains('an exit status alone does not verify'));
      expect(ms[3]['state'], 'in_progress');
      expect(g['completed'], 0);
    });

    test('a later verified failure reopens a completed milestone', () {
      final passed = [
        use('t1', 'Bash', {
          'command': 'flutter test test/search_capture_replay_test.dart',
        }, 1),
        result('t1', '00:09 +203: All tests passed!', 2),
      ];
      expect(states(judge(passed))['m4'], 'completed');
      final g = judge([
        ...passed,
        use('t2', 'Bash', {
          'command': 'flutter test test/search_capture_replay_test.dart',
        }, 3),
        result('t2', '00:09 +201 -2: Some tests failed.', 4, err: true),
      ]);
      final m4 = (g['milestones'] as List).cast<Map>()[3];
      expect([m4['state'], m4['reopened']], ['failed', true]);
      expect(m4['detail'], startsWith('Reopened'));
      expect(g['next'], containsPair('id', 'm4'));
    });
  });

  test('a finished run reconciles every milestone: not done is distinct '
      'from evidence unavailable, and nothing stays in progress', () {
    e
      ..state = ExecutionState.completed
      ..finishedAt = DateTime.utc(2026, 10, 26, 3);
    final g = judge(
      [
        use('c1', 'Bash', {
          'command': 'dart run tool/live_search_acceptance.dart run',
        }, 1),
        result('c1', 'done', 2),
        use('t1', 'Bash', {'command': 'flutter test | tail -3'}, 3),
        result('t1', '(truncated)', 4),
      ],
      evidence: {
        'git': {
          'available': true,
          'changed_files': ['M lib/a.dart', 'M STATUS.md'],
        },
        'status_file': {'changed': true},
      },
    );
    final s = states(g);
    expect(s['m4'], 'failed', reason: 'capture replay never ran: not done');
    expect(s['m5'], 'review_pending', reason: 'ran; exit 0 is not evidence');
    expect(s['m7'], 'unavailable', reason: 'tests ran, none verified');
    expect(s['m8'], 'review_pending', reason: 'awaiting the review');
    expect(s.values, isNot(contains('in_progress')));
    final ms = (g['milestones'] as List).cast<Map>();
    expect(ms[3]['detail'], startsWith('Not done'));
    expect(ms[4]['detail'], contains('an exit status alone does not verify'));
    expect([g['completed'], g['unavailable'], g['failed']], [1, 1, 1]);
    expect((g['counts'] as Map)['review_pending'], 5);
  });

  group('5. restart and replay', () {
    test('identical states from a replayed and a duplicated stream', () {
      final lines = [
        use('e1', 'Edit', {'file_path': '$root/lib/a.dart'}, 1),
        result('e1', 'ok', 2),
        use('t1', 'Bash', {
          'command': 'flutter test test/search_capture_replay_test.dart',
        }, 3),
        result('t1', '00:09 +203: All tests passed!', 4),
      ];
      final once = jsonEncode(judge(lines));
      expect(jsonEncode(judge([...lines, ...lines])), once);
      expect(jsonEncode(judge([lines[0], ...lines, lines[3]])), once);
      final ids = ((jsonDecode(once) as Map)['milestones'] as List).map(
        (m) => m['id'],
      );
      expect(ids.toSet().length, ids.length);
    });
  });

  group('6. evaluation counters', () {
    File traces(String dir) =>
        File('${tmp.path}/runs/$dir/traces.jsonl')
          ..parent.createSync(recursive: true);
    String row(String id, String p) => jsonEncode({
      'id': id,
      'trace': {'presentation': p},
    });

    test('counts complete rows written during this execution only', () {
      final a = traces('cohort_a')
        ..writeAsStringSync(
          '${row('Q1', 'answer')}\n${row('Q2', 'sourceMaterial')}\n${row('Q3', 'answer')}\n'
          '{"id":"Q4","tra', // still being written
        );
      final old = traces('old')..writeAsStringSync('${row('X', 'answer')}\n');
      old.setLastModifiedSync(DateTime.utc(2020));
      final c = EvaluationCounter().count(
        projectRoot: tmp.path,
        spec: (cycle18[4]['evidence'] as List).single['progress'] as Map,
        since: e.startedAt!,
      );
      expect(c['available'], isTrue);
      expect([c['completed'], c['total']], [3, 204]);
      expect(c['groups'], {'answer': 2, 'sourceMaterial': 1});
      // A rerun of the same question replaces, never adds.
      // The harness finishes Q4's line, then reruns Q1.
      a.writeAsStringSync(
        'ce":{"presentation":"answer"}}\n${row('Q1', 'sourceMaterial')}\n',
        mode: FileMode.append,
      );
      final again = EvaluationCounter().count(
        projectRoot: tmp.path,
        spec: (cycle18[4]['evidence'] as List).single['progress'] as Map,
        since: e.startedAt!,
      );
      expect(again['completed'], 4); // Q1–Q4; Q1's rerun replaced it.
      expect(again['groups'], {'answer': 2, 'sourceMaterial': 2});
    });

    test('incomplete or untrustworthy output is unavailable, not partial', () {
      final spec = (cycle18[4]['evidence'] as List).single['progress'] as Map;
      Map<String, Object?> count() => EvaluationCounter().count(
        projectRoot: tmp.path,
        spec: spec,
        since: e.startedAt!,
      );
      expect(count()['available'], isFalse);
      traces('c').writeAsStringSync('not json\n');
      expect(count(), containsPair('available', false));
      expect(count()['reason'], contains('malformed'));
      final outside = Map.of(spec)..['root'] = '../elsewhere';
      expect(
        EvaluationCounter().count(
          projectRoot: tmp.path,
          spec: outside,
          since: e.startedAt!,
        )['available'],
        isFalse,
      );
    });

    test('the evaluation milestone shows the live counter', () {
      traces(
        'c',
      ).writeAsStringSync('${row('Q1', 'answer')}\n${row('Q2', 'answer')}\n');
      final g = judge([
        use('c1', 'Bash', {
          'command': 'dart run tool/live_search_acceptance.dart run',
        }, 1),
      ]);
      final m5 = (g['milestones'] as List).cast<Map>()[4];
      expect(m5['state'], 'in_progress');
      expect(m5['detail'], '2 of 204 completed (validated output)');
      expect((g['evaluation'] as Map)['completed'], 2);
      expect(jsonEncode(g), isNot(contains('%')));
    });
  });

  test('run_claude_task registers milestones at launch', () async {
    final tp = TestProject.create();
    addTearDown(tp.dispose);
    final config = tp.config(executable: fakeClaudePath);
    Directory(config.stateDir).createSync(recursive: true);
    final manager = ExecutionManager(config);
    await manager.init();
    addTearDown(() async {
      await manager.stopAll();
      manager.dispose();
    });
    final tools = BridgeTools(config, manager);
    await expectLater(
      tools.call('run_claude_task', {
        'project_id': 'demo',
        'assignment': 'Bad milestones. MODE=edit now.',
        'milestones': [
          {
            'title': 'Run it',
            'evidence': [
              {'kind': 'command'},
            ],
          },
        ],
      }),
      throwsA(isA<ToolError>()),
    );
    expect(
      manager.recent('demo'),
      isEmpty,
      reason: 'invalid input starts nothing',
    );
    await tools.call('run_claude_task', {
      'project_id': 'demo',
      'assignment': 'Do it. MODE=edit now.',
      'milestones': [
        {
          'title': 'Change lib.txt',
          'evidence': [
            {'kind': 'edits', 'match': 'lib.txt'},
          ],
        },
      ],
    });
    final e = manager.recent('demo').single;
    final r = MilestoneStore.read(e)!;
    expect(r['source'], 'registered by ChatGPT');
    expect((r['milestones'] as List).single['id'], 'm1');
    await manager.waitFor(e.id, const Duration(seconds: 30));
    final s = await MonitorService(manager).summary(manager.get(e.id)!);
    final g = s['engineering'] as Map;
    expect((g['milestones'] as List).single['state'], 'completed');
  });
}
