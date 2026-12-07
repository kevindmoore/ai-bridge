import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/execution/execution.dart';
import 'package:ai_bridge/src/http/auth_stats.dart';
import 'package:ai_bridge/src/monitor/monitor_activity.dart';
import 'package:ai_bridge/src/monitor/monitor_artifacts.dart';
import 'package:ai_bridge/src/monitor/monitor_classify.dart';
import 'package:ai_bridge/src/monitor/monitor_diagnostics.dart';
import 'package:ai_bridge/src/monitor/monitor_events.dart';
import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:ai_bridge/src/monitor/monitor_tracker.dart';
import 'package:test/test.dart';

const root = '/work/project';

List<String> fixtureLines() => File(
  'test/fixtures/monitor_stream.jsonl',
).readAsLinesSync().map((l) => l.replaceAll('__ROOT__', root)).toList();

List<MonitorEvent> parseAll(List<String> lines) {
  final p = EventParser(projectRoot: root);
  final out = <MonitorEvent>[];
  for (var i = 0; i < lines.length; i++) {
    out.addAll(p.parseLine(lines[i], i + 1));
  }
  return out;
}

ExecutionMetrics metricsFor(List<String> lines) {
  final m = ExecutionMetrics();
  parseAll(lines).forEach(m.apply);
  return m;
}

String status(String kind, String cmd, String out, {bool? err = false}) =>
    validationOutcome(kind, cmd, out, isError: err).status;

void main() {
  group('command classification', () {
    test('recognises checks only in command position', () {
      expect(
        validationKind('flutter test integration_test/a_test.dart'),
        'test',
      );
      expect(validationKind('cd app && dart test'), 'test');
      expect(validationKind('python3 -m pytest -q'), 'test');
      expect(validationKind('dart analyze lib'), 'analyze');
      expect(validationKind('dart format --set-exit-if-changed lib'), 'format');
      expect(validationKind('flutter build web --release'), 'build');
      expect(validationKind('dart test; dart analyze'), 'test');
      // Diagnostics and plain formatting are not checks.
      expect(validationKind('grep -rn "flutter test" tool/'), isNull);
      expect(validationKind('tail -n 30 /tmp/flutter_test.log'), isNull);
      expect(validationKind('cat lib/a.dart test/a_test.dart'), isNull);
      expect(validationKind('dart format lib'), isNull);
    });

    test('describes activities and phases from real inputs', () {
      expect(describeActivity('Read', {}, 'db/schema.sql'), 'Inspecting SQL');
      expect(describeActivity('Edit', {}, 'STATUS.md'), 'Updating STATUS.md');
      expect(
        describeActivity('Bash', {'command': 'flutter test'}, null),
        'Running Flutter tests',
      );
      expect(phaseOf('edit'), 'Code editing');
      expect(phaseOf('test'), 'Testing & checks');
      expect(phaseOf('read'), 'Investigation');
    });
  });

  group('outcomes', () {
    test('genuine success from summaries and machine-readable results', () {
      expect(
        status('test', 'dart test', '00:01 +12: All tests passed!'),
        'passed',
      );
      const json =
          '{"type":"testDone","result":"success","hidden":false}\n'
          '{"type":"testDone","result":"success","hidden":false}\n'
          '{"success":true,"type":"done"}';
      final o = validationOutcome(
        'test',
        'flutter test --reporter json',
        json,
        isError: false,
      );
      expect([o.status, o.passed, o.failed], ['passed', 2, 0]);
      expect(status('analyze', 'dart analyze', 'No issues found!'), 'passed');
      expect(
        status(
          'format',
          'dart format --set-exit-if-changed .',
          'Formatted 9 files (0 changed) in 0.1 seconds.',
        ),
        'passed',
      );
      expect(
        status('build', 'flutter build web', '✓ Built build/web'),
        'passed',
      );
      // A plain, unwrapped invocation: its exit status is the tool's own.
      expect(
        status('test', 'cd app && flutter test', 'compiling...'),
        'passed',
      );
    });

    test('genuine failures', () {
      final f = validationOutcome(
        'test',
        'flutter test',
        '00:09 +40 ~2 -3: Some tests failed.',
        isError: true,
      );
      expect([f.status, f.passed, f.skipped, f.failed], ['failed', 40, 2, 3]);
      // Even through a pipe, the runner's own summary line is evidence.
      expect(
        status(
          'test',
          'flutter test 2>&1 | tail -3',
          '+2 -1: Some tests failed.',
        ),
        'failed',
      );
      expect(
        status(
          'test',
          'pytest',
          '==== 5 passed, 2 failed in 0.31s ====',
          err: true,
        ),
        'failed',
      );
      const lint =
          '  error - lib/a.dart:1:1 - Undefined name. - undefined_identifier\n1 issue found.';
      expect(status('analyze', 'dart analyze', lint, err: true), 'failed');
      expect(
        status(
          'format',
          'dart format --set-exit-if-changed .',
          'Formatted 9 files (2 changed)',
          err: true,
        ),
        'failed',
      );
      expect(
        status('test', 'flutter test', '', err: true),
        'failed',
        reason: 'plain invocation exit status',
      );
    });

    test('unknown, command errors, cancelled and running', () {
      expect(
        status('test', 'flutter test 2>&1 | tail -3', 'garbled'),
        'unknown',
      );
      expect(
        status('test', 'flutter test --reporter json > out.json', ''),
        'unknown',
      );
      final e = validationOutcome(
        'test',
        'flutter test | grep -c PASS',
        '0',
        isError: true,
      );
      expect(e.status, 'command_error');
      expect(e.basis, contains('wrapper'));
      expect(
        validationOutcome(
          'test',
          'flutter test',
          '',
          isError: true,
          interrupted: true,
        ).status,
        'cancelled',
      );
      expect(
        status('test', 'dart test', 'Command timed out after 2m 0s', err: true),
        'cancelled',
      );
      expect(status('test', 'dart test', '', err: null), 'running');
      // Info-level lints alone pass; unseen severity is not guessed.
      const infos =
          '  info - lib/a.dart:1:1 - Prefer const. - prefer_const\n1 issue found.';
      expect(status('analyze', 'dart analyze', infos), 'passed');
      expect(
        status('analyze', 'dart analyze | tail -1', '3 issues found.'),
        'unknown',
      );
    });

    test('combined test + analyze commands report both verdicts', () {
      const both = 'dart test; dart analyze';
      final ok = validationOutcome(
        'test',
        both,
        '+6: All tests passed!\nNo issues found!',
        isError: false,
      );
      expect([ok.status, ok.passed, ok.issues], ['passed', 6, 0]);
    });

    test('trustworthy exit status only for plain invocations', () {
      expect(hasTrustworthyExitStatus('flutter test test/a_test.dart'), isTrue);
      expect(hasTrustworthyExitStatus('cd app && dart test'), isTrue);
      expect(hasTrustworthyExitStatus('flutter test | tail'), isFalse);
      expect(hasTrustworthyExitStatus('flutter test > log.txt'), isFalse);
      expect(hasTrustworthyExitStatus('flutter test || true'), isFalse);
    });
  });

  group('parser and metrics', () {
    final events = parseAll(fixtureLines());

    test('deterministic sequence numbers and secrets never shipped', () {
      expect(
        parseAll(fixtureLines()).map((e) => e.seq),
        events.map((e) => e.seq),
      );
      final all = jsonEncode([for (final e in events) e.toJson()]);
      expect(all, isNot(contains('secret file body line')));
      expect(all, isNot(contains('SECRETSECRETSECRET')));
    });

    test('counters reconcile with checks and problems; duplicates ignored', () {
      final m = metricsFor(fixtureLines());
      final checks = m.checks(ended: true);
      final c = m.counts(checks);
      expect(
        c['tool_calls'],
        12,
        reason: 'duplicated t-test line counted once',
      );
      expect(c['shell_commands'], 7);
      expect(checks.map((x) => x['status']), [
        'failed',
        'passed',
        'unknown',
        'command_error',
      ]);
      expect(
        [
          c['checks_passed'],
          c['checks_failed'],
          c['checks_unknown'],
          c['checks_command_error'],
        ],
        [1, 1, 1, 1],
      );
      final pc = c['problem_counts'] as Map;
      expect(pc['verified_failure'], c['checks_failed']);
      expect(pc['command_error'], 2); // grep-wrapped test + plain ls failure
      expect(pc['tool_error'], 1); // failed Read
      expect(pc['permission_denial'], 1);
      expect(c['problems'], 5);
      expect(m.problems.length, 5);
      expect(m.outstandingFailures(checks).map((x) => x['status']), [
        'failed',
        'command_error',
      ]);
    });

    test(
      'a failure is resolved only by verified passes covering its tests',
      () {
        Map<String, Object?> c(String cmd, String status) => {
          'kind': 'test',
          'command': cmd,
          'status': status,
          // Real provenance: the directory the command started in, with identities.
          'scope': testScope(cmd, startCwd: '.'),
        };
        final m = ExecutionMetrics();
        final fail = c(
          'flutter test test/a_test.dart test/b_test.dart | grep x',
          'failed',
        );
        // One file re-verified: still outstanding.
        expect(
          m.outstandingFailures([
            fail,
            c('flutter test test/a_test.dart', 'passed'),
          ]),
          hasLength(1),
        );
        // Union of later passes (file + directory) resolves it.
        expect(
          m.outstandingFailures([
            fail,
            c('flutter test test/a_test.dart', 'passed'),
            c('flutter test test/ | tail -2', 'passed'),
          ]),
          isEmpty,
        );
        // A pass with a different name filter does not cover the whole file.
        expect(
          m.outstandingFailures([
            c('flutter test test/a_test.dart', 'failed'),
            c(
              'flutter test test/a_test.dart --plain-name "one case"',
              'passed',
            ),
          ]),
          hasLength(1),
        );
        // An unknown later run is not a verified pass.
        expect(
          m.outstandingFailures([
            c('flutter test test/a_test.dart', 'failed'),
            c('flutter test test/a_test.dart > log.txt', 'unknown'),
          ]),
          hasLength(1),
        );
        // The whole suite passing resolves everything.
        expect(
          m.outstandingFailures([
            c('flutter test test/a_test.dart', 'failed'),
            c('flutter test', 'passed'),
          ]),
          isEmpty,
        );
      },
    );

    test('subagents: started, progress, completed; never left running', () {
      final m = metricsFor(fixtureLines());
      final subs = m.subagents.list(ended: true);
      expect(subs, hasLength(1));
      expect(subs.single['status'], 'completed');
      expect(subs.single['description'], 'Explore tests');
      expect(m.subagents.running, 0);
      final lines = fixtureLines();
      final cut = lines.indexWhere((l) => l.contains('task_progress'));
      final live = metricsFor(lines.sublist(0, cut + 1));
      expect(live.subagents.running, 1);
      expect(
        live.subagents.list(ended: false).single['last_activity'],
        'Searching test files',
      );
      expect(live.subagents.list(ended: true).single['status'], 'unknown');
    });
  });

  group('current activity', () {
    final lines = fixtureLines();
    Map<String, Object?>? act(
      List<String> l,
      String lifecycle, {
      bool? alive = true,
      DateTime? lastWrite,
      String? phase,
    }) => currentActivity(
      m: metricsFor(l),
      lifecycle: lifecycle,
      processAlive: alive,
      managerPhase: phase,
      lastStreamWrite: lastWrite,
      now: DateTime.utc(2026, 10, 22, 10, 30),
    );

    test('follows the authoritative lifecycle', () {
      expect(act(lines, 'finalizing', alive: null)!['kind'], 'finalizing');
      expect(
        act(lines, 'finalizing', alive: null, phase: 'verifying')!['title'],
        contains('verification'),
      );
      expect(
        act(lines, 'completed', alive: null)!['title'],
        'Execution completed',
      );
      expect(
        act(lines, 'interrupted', alive: null)!['title'],
        'Execution interrupted',
      );
      expect(act(lines, 'running', alive: false)!['kind'], 'warning');
    });

    test('turn end with a live process is not "finished"', () {
      final a = act(lines, 'running');
      expect(a!['kind'], 'turn_complete');
      expect(a['title'], 'Turn complete; the process is still running');
    });

    test(
      'running tool shows duration; quiet stream flagged only when idle',
      () {
        final cut = lines.indexWhere(
          (l) => l.contains('"t-test"') && l.contains('tool_use'),
        );
        final a = act(lines.sublist(0, cut + 1), 'running');
        // Claude Code's own description of the command leads; the
        // classified activity and the raw command stay available.
        expect(
          [a!['title'], a['category'], a['kind'], a['long_running']],
          ['Run tests', 'Running Dart tests', 'tool', true],
        );
        expect(a['target'], 'dart test');
        final upToResult = lines.sublist(0, cut + 2);
        final quiet = act(
          upToResult,
          'running',
          lastWrite: DateTime.utc(2026, 10, 22, 10, 5),
        );
        expect(quiet!['kind'], 'quiet');
        final recent = act(
          upToResult,
          'running',
          lastWrite: DateTime.utc(2026, 10, 22, 10, 28),
        );
        expect(recent!['kind'], 'thinking');
      },
    );
  });

  group('connection diagnostics verdict', () {
    final healthyOauth = {
      'registered_clients': 1,
      'live_access_tokens': 1,
      'live_refresh_tokens': 1,
    };

    test('unauthenticated probes are normal; success is ok', () {
      final s = McpAuthStats()
        ..recordRejected('missing_token')
        ..recordAuthenticated('ChatGPT');
      final v = diagnosticsVerdictForTest(
        localMcpOk: true,
        auth: s.toJson(),
        oauth: healthyOauth,
        tunnel: {'running': true},
        public: {'status': 200},
      );
      expect(v['level'], 'ok');
      expect(
        (v['messages'] as List).map((m) => m['text']).join(),
        contains('expected'),
      );
    });

    test('expired token after success warns and suggests reconnecting', () {
      final s = McpAuthStats()
        ..recordAuthenticated('ChatGPT')
        ..recordRejected('expired_token');
      final v = diagnosticsVerdictForTest(
        localMcpOk: true,
        auth: s.toJson(),
        oauth: healthyOauth,
      );
      expect(v['level'], 'warn');
      expect(
        (v['messages'] as List).map((m) => m['text']).join(),
        contains('expired access token'),
      );
      expect(s.toJson()['rejected_since_last_success'], 1);
    });

    test('no valid tokens means reauthorization; tunnel down is an error', () {
      final v = diagnosticsVerdictForTest(
        localMcpOk: true,
        auth: McpAuthStats().toJson(),
        oauth: {
          'registered_clients': 2,
          'live_access_tokens': 0,
          'live_refresh_tokens': 0,
        },
        tunnel: {'running': false},
      );
      expect(v['level'], 'error');
      final text = (v['messages'] as List).map((m) => m['text']).join(' ');
      expect(text, contains('Reconnect the ChatGPT plugin'));
      expect(text, contains('tunnel process is not running'));
    });
  });

  group('tracker', () {
    late Directory dir;
    late Execution e;
    setUp(() {
      dir = Directory.systemTemp.createTempSync('tracker-');
      e = Execution(
        id: 'exec_20261022_100000_abcdef',
        projectId: 'p',
        dir: dir.path,
        createdAt: DateTime.now().toUtc(),
        promptSha256: 'x',
        promptChars: 1,
        sessionMode: 'new',
      );
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('reads only appended bytes and waits for complete lines', () {
      final f = File(e.stdoutPath);
      final lines = fixtureLines();
      final t = ExecutionTracker(e, root);
      final first = '${lines[0]}\n${lines[3]}';
      f.writeAsStringSync(first.substring(0, first.length - 10));
      expect(t.catchUp(), isTrue); // init only; Read call is partial
      expect(t.lastSeq, 100);
      f.writeAsStringSync(
        '${first.substring(first.length - 10)}\n',
        mode: FileMode.append,
      );
      expect(t.catchUp(), isTrue);
      expect(t.lastSeq, 200);
      expect(t.catchUp(), isFalse);
    });

    test('handles a multi-byte character split across reads', () {
      final f = File(e.stdoutPath);
      final line = utf8.encode(
        '{"type":"assistant","message":{"content":[{"type":"text","text":"café ✓"}]}}\n',
      );
      final cut = line.indexOf(0xE2) + 1; // inside the 3-byte ✓
      f.writeAsBytesSync(line.sublist(0, cut));
      final t = ExecutionTracker(e, root);
      final got = <MonitorEvent>[];
      t.events.listen(got.add);
      t.catchUp();
      f.writeAsBytesSync(line.sublist(cut), mode: FileMode.append);
      t.catchUp();
      return Future<void>.delayed(Duration.zero, () {
        expect(got.single.detail, 'café ✓');
      });
    });

    test(
      'replay buffer resumes after a sequence number without duplicates',
      () async {
        File(e.stdoutPath).writeAsStringSync('${fixtureLines().join('\n')}\n');
        final t = ExecutionTracker(e, root)..catchUp();
        final all = t.after(-1).events;
        final mid = all[all.length ~/ 2].seq;
        final rest = t.after(mid).events;
        expect(rest.first.seq, greaterThan(mid));
        expect(
          rest.length + all.indexWhere((x) => x.seq == mid) + 1,
          all.length,
        );
        final earlier = await t.before(mid, limit: 3);
        expect(
          earlier.map((x) => x.seq),
          all
              .where((x) => x.seq < mid)
              .toList()
              .reversed
              .take(3)
              .toList()
              .reversed
              .map((x) => x.seq),
        );
      },
    );

    test('pages the full output of one tool result from disk', () {
      final lines = fixtureLines();
      final big = 'x' * 70000;
      lines.add(
        '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t-big","content":"$big","is_error":false}]}}',
      );
      File(e.stdoutPath).writeAsStringSync('${lines.join('\n')}\n');
      final t = ExecutionTracker(e, root)..catchUp();
      final seq = lines.length * seqPerLine;
      final p1 = readToolOutput(t, seq, 0)!;
      expect(p1['total_chars'], 70000);
      expect((p1['text'] as String).length, pageChars);
      final p2 = readToolOutput(t, seq, p1['next_offset'] as int)!;
      expect(p2['next_offset'], isNull);
      expect(readToolOutput(t, 999999, 0), isNull);
    });

    test('a replaced stream file resets the tracker', () {
      final f = File(e.stdoutPath)
        ..writeAsStringSync('${fixtureLines().join('\n')}\n');
      final t = ExecutionTracker(e, root)..catchUp();
      expect(t.generation, 0);
      f.writeAsStringSync('${fixtureLines().first}\n');
      t.catchUp();
      expect(t.generation, 1);
      expect(t.lastSeq, 100);
    });
  });
}
