import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

/// A recorded stream exercising every error classification: a test failure
/// later fixed by a whole-suite pass, an unverified grep failure, an
/// analyzer warning nobody fixed, a denied push, a JSON test report whose
/// failures are all in the baseline, and a stale (reused) report.
List<Map<String, Object?>> reviewStream(String root) {
  var t = 0;
  String ts() => DateTime.utc(
    2026,
    10,
    22,
    10,
  ).add(Duration(seconds: t++)).toIso8601String();
  Map<String, Object?> call(String id, String tool, Map input) => {
    'type': 'assistant',
    'timestamp': ts(),
    'message': {
      'content': [
        {'type': 'tool_use', 'id': id, 'name': tool, 'input': input},
      ],
    },
  };
  Map<String, Object?> result(String id, String text, {bool error = false}) => {
    'type': 'user',
    'timestamp': ts(),
    'message': {
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': id,
          'content': text,
          'is_error': error,
        },
      ],
    },
  };
  return [
    {
      'type': 'system',
      'subtype': 'init',
      'session_id': 'sess-review',
      'model': 'claude-test',
      'permissionMode': 'auto',
      'apiKeySource': 'none',
    },
    call('t1', 'Bash', {'command': 'flutter test test/a_test.dart'}),
    result('t1', 'Exit code 1\n00:02 +3 -1: Some tests failed.', error: true),
    call('t2', 'Edit', {
      'file_path': '$root/lib.txt',
      'old_string': 'a',
      'new_string': 'b',
    }),
    result('t2', 'The file has been updated.'),
    call('t3', 'Bash', {'command': 'flutter test'}),
    result('t3', '00:05 +10: All tests passed!'),
    call('t4', 'Bash', {'command': 'grep -rn needle lib'}),
    result('t4', 'Exit code 1', error: true),
    call('t5', 'Bash', {'command': 'dart analyze lib'}),
    result(
      't5',
      'Exit code 2\nwarning - lib/a.dart:1:1 - Unused import. - unused_import\n\n1 issue found.',
      error: true,
    ),
    call('t6', 'Bash', {'command': 'git push origin main'}),
    result(
      't6',
      'Permission to use Bash with command git push origin main has been denied.',
      error: true,
    ),
    call('t7', 'Bash', {
      'command':
          'flutter test --reporter json > reports/full.json; echo "exit \$?"',
    }),
    result('t7', 'exit 1'),
    call('t8', 'Bash', {
      'command': 'flutter test --reporter json > reports/old.json',
    }),
    result('t8', ''),
    {
      'type': 'assistant',
      'timestamp': ts(),
      'message': {
        'content': [
          {'type': 'text', 'text': 'All fixed. Every test passes now.'},
        ],
      },
    },
    {
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'result': 'All fixed. Every test passes now.',
      'session_id': 'sess-review',
      'num_turns': 9,
    },
  ];
}

/// A replayable Claude Code run of Bash calls (command, output, failed),
/// as a prompt suffix: "MODE=replayfile FILE=... DELAY=0".
String bashRun(String dir, String name, List<(String, String, bool)> calls) {
  final stream = <Map<String, Object?>>[
    {
      'type': 'system',
      'subtype': 'init',
      'session_id': 's-$name',
      'model': 'm',
      'permissionMode': 'auto',
      'apiKeySource': 'none',
    },
    for (final (i, (cmd, out, failed)) in calls.indexed) ...[
      {
        'type': 'assistant',
        'message': {
          'content': [
            {
              'type': 'tool_use',
              'id': 'b$i',
              'name': 'Bash',
              'input': {'command': cmd},
            },
          ],
        },
      },
      {
        'type': 'user',
        'message': {
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 'b$i',
              'content': out,
              'is_error': failed,
            },
          ],
        },
      },
    ],
    {
      'type': 'result',
      'subtype': 'success',
      'is_error': false,
      'result': 'Done.',
      'session_id': 's-$name',
      'num_turns': calls.length + 1,
    },
  ];
  final f = File('$dir/$name.jsonl')
    ..writeAsStringSync('${stream.map(jsonEncode).join('\n')}\n');
  return 'MODE=replayfile FILE=${f.path} DELAY=0';
}

const failingTest = (
  'flutter test test/a_test.dart',
  'Exit code 1\n00:02 +3 -1: Some tests failed.',
  true,
);
const passingTest = (
  'flutter test test/a_test.dart',
  '00:02 +4: All tests passed!',
  false,
);
const deniedPush = (
  'git push origin main',
  'Permission to use Bash with command git push origin main has been denied.',
  true,
);

const reviewReport = [
  {
    'type': 'testStart',
    'test': {'id': 1, 'name': 'known A'},
  },
  {
    'type': 'error',
    'testID': 1,
    'error': 'Expected: 1\n  Actual: 2',
    'stackTrace': '#0 main.<fn> (file:///p/test/a_test.dart:7:5)',
  },
  {'type': 'testDone', 'testID': 1, 'result': 'failure', 'hidden': false},
  {
    'type': 'testStart',
    'test': {'id': 2, 'name': 'known B'},
  },
  {'type': 'testDone', 'testID': 2, 'result': 'error', 'hidden': false},
  {
    'type': 'testStart',
    'test': {'id': 3, 'name': 'fine C'},
  },
  {'type': 'testDone', 'testID': 3, 'result': 'success', 'hidden': false},
  {'type': 'done', 'success': false},
];

class Harness {
  Harness._(this.tp, this.tp2, this.config, this.minute, this.configPath);

  final TestProject tp;
  final TestProject tp2;
  final BridgeConfig config;

  /// One minute of time limits and checkpoints (shorter for timeout tests).
  final Duration minute;

  /// The config written to disk (decisions read authorized plans from it).
  final String configPath;
  late UserDecisions decisions;
  late ExecutionManager manager;
  late MonitorService monitor;
  late ReviewService review;
  late CompletionStore store;
  late BatchStore batches;
  late BridgeTools tools;
  late AutomationControl automation;
  late AutonomyControl autonomy;
  late CompletionEventQueue events;

  /// GitHub publisher for completion events (null: local events only).
  GithubSettings? github;
  List<Duration> eventBackoff = const [Duration(milliseconds: 50)];
  final sent = <String>[];
  final clicks = <NotificationClick?>[];

  /// Simulated tunnel state for notifications (null = reachable).
  String? offline;

  /// The orchestrating ChatGPT conversation link, when configured.
  String? chatgptUrl;

  static Future<Harness> create({
    Duration minute = const Duration(minutes: 1),
    int? maxDurationMinutes,
    List<String> testCommandPatterns = const [],
    Map<String, Object?> demoExtra = const {},
    Map<String, Object?> otherExtra = const {},
  }) async {
    final tp = TestProject.create();
    final tp2 = TestProject.create();
    Map<String, Object?> project(TestProject t, String id) => {
      'id': id,
      'name': id == 'demo' ? 'Demo Project' : 'Other Project',
      'path': t.projectDir,
      'instruction_files': ['AGENTS.md'],
      'test_baseline_file': 'baseline.txt',
      'review_watch_paths': [
        {'label': 'Core library', 'pattern': r'^lib\.txt$'},
      ],
      if (id == 'demo' && testCommandPatterns.isNotEmpty)
        'test_command_patterns': testCommandPatterns,
      ...(id == 'demo' ? demoExtra : otherExtra),
    };
    final json = {
      'port': 0,
      'state_dir': tp.stateDir,
      'auth': {'mode': 'oauth'},
      'claude': {
        'executable': fakeClaudePath,
        'max_duration_minutes': ?maxDurationMinutes,
      },
      'max_concurrent_tasks': 4,
      'keep_awake_while_running': false,
      'projects': [project(tp, 'demo'), project(tp2, 'other')],
    };
    final configPath = '${tp.root.path}/bridge.json';
    File(configPath).writeAsStringSync(jsonEncode(json));
    final config = BridgeConfig.fromJson(json);
    final h = Harness._(tp, tp2, config, minute, configPath);
    await h.boot();
    return h;
  }

  /// (Re)creates every service, as a bridge restart would.
  Future<void> boot({bool notify = true}) async {
    manager = ExecutionManager(
      config,
      pollInterval: const Duration(milliseconds: 100),
      minute: minute,
    );
    await manager.init();
    monitor = MonitorService(manager);
    review = ReviewService(monitor);
    store = CompletionStore(
      manager,
      facts: review.completionFacts,
      sender: notify
          ? (title, message, click) async {
              sent.add('$title|$message');
              clicks.add(click);
              return 'test';
            }
          : null,
      dashboardUrl: (e) => 'http://127.0.0.1/monitor#exec=${e.id}',
      chatgptUrl: chatgptUrl,
      connectivityIssue: () => offline,
    );
    batches = BatchStore(manager, reviewOf: store.read, factsOf: store.read);
    review
      ..completions = store
      ..batches = batches;
    automation = AutomationControl(
      manager,
      batches: batches,
      completions: store,
    );
    manager.launchGate = automation.blocker;
    decisions = UserDecisions(
      manager,
      recordOf: store.read,
      configPath: configPath,
    );
    autonomy = AutonomyControl(
      manager,
      recordOf: store.read,
      decisions: decisions,
    );
    automation.autonomy = autonomy;
    events = CompletionEventQueue(
      config.stateDir,
      lookup: manager.get,
      github: github == null ? null : GithubClient(github!),
      payloadOf: (e, id) =>
          review.completionPayload(e, id, automation.stateOf(e.projectId)),
      backoff: eventBackoff,
    );
    store.onCompleted = (e) => events.enqueue(e);
    tools = BridgeTools(
      config,
      manager,
      review: ReviewTools(review, automation: automation, autonomy: autonomy)
        ..events = events,
      batches: batches,
      control: ControlTools(automation),
      autonomy: autonomy,
    );
    await store.start();
    await events.start();
  }

  Future<void> shutdown() async {
    await manager.stopAll();
    events.dispose();
    automation.dispose();
    store.dispose();
    monitor.dispose();
    manager.dispose();
  }

  /// A bridge restart: services go away, running Claude tasks keep running
  /// and are re-adopted by the new services.
  Future<void> restart() async {
    events.dispose();
    automation.dispose();
    store.dispose();
    monitor.dispose();
    manager.dispose();
    await boot();
  }

  Future<Execution> run(String prompt, {String project = 'demo'}) async {
    final e = manager.start(project, prompt, allowRepeat: true);
    await manager.waitFor(e.id, const Duration(seconds: 30));
    return manager.get(e.id)!;
  }

  /// Waits for the asynchronously written completion record (bounded by
  /// the test's own timeout; under a full parallel run it can take seconds).
  Future<Map<String, Object?>> completion(Execution e) async {
    for (var i = 0; i < 1200; i++) {
      final r = store.read(e);
      final n = (r?['notification'] as Map?)?['state'];
      if (r != null && n != 'pending' && n != 'sending') return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    throw StateError('no completion record for ${e.id}');
  }

  /// Runs the recorded review stream (with its report files in place).
  Future<Execution> runReviewStream() async {
    final root = tp.projectDir;
    final stream = File('${tp.root.path}/review_stream.jsonl')
      ..writeAsStringSync('${reviewStream(root).map(jsonEncode).join('\n')}\n');
    Directory('$root/reports').createSync();
    File(
      '$root/reports/full.json',
    ).writeAsStringSync(reviewReport.map(jsonEncode).join('\n'));
    File(
      '$root/reports/old.json',
    ).writeAsStringSync(reviewReport.map(jsonEncode).join('\n'));
    File(
      '$root/reports/old.json',
    ).setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));
    File('$root/baseline.txt').writeAsStringSync('known A\nknown B\n');
    return run(
      'Review stream replay. MODE=replayfile FILE=${stream.path} DELAY=0',
    );
  }

  /// Calls a tool; project "demo" unless an execution or project is given.
  /// run_claude_task calls get a stated objective and acceptance criteria
  /// (required inside a batch) unless the test passes its own.
  Future<ToolOutput> call(String name, Map<String, Object?> args) =>
      tools.call(name, {
        if (!args.containsKey('execution_id') && !args.containsKey('project'))
          'project': 'demo',
        if (name == 'run_claude_task') ...{
          'objective': 'Test objective',
          'acceptance_criteria': 'Test acceptance criteria',
          'shown_to_user': true,
        },
        ...args,
      });

  Future<Map<String, Object?>> tool(
    String name,
    Map<String, Object?> args,
  ) async {
    final out = await call(name, args);
    final body = out.text.substring(out.text.indexOf('{'));
    return (jsonDecode(body) as Map).cast<String, Object?>();
  }

  void dispose() {
    tp.dispose();
    tp2.dispose();
  }
}

/// A pending owner decision blocks only the work that depends on it, never
/// the project (2026-10-29): the handoff still offers independent work and
/// lists the decision as a blocked operation, which stays pending. (A
/// launch that does not declare itself independent of it is refused.)
void expectScopedDecision(Map<String, Object?> handoff) {
  expect(
    handoff['action'],
    anyOf('start_next_cycle', 'start_correction_cycle'),
    reason: '${handoff['instructions']}',
  );
  final pending =
      ((handoff['continuation'] as Map)['pending_owner_decisions'] as List)
          .cast<Map>();
  expect(pending, isNotEmpty);
  expect(
    '${handoff['instructions']}',
    contains('blocking only the work that depends on it'),
  );
  for (final d in pending) {
    expect('${handoff['instructions']}', contains('${d['id']}'));
  }
}
