import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart'
    show shellCwdResetTo, testScope;
import 'package:ai_bridge/src/review/evidence_explanations.dart'
    show failureSignature;
import 'package:ai_bridge/src/review/retained_steps.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Whether a LATER check covers an EARLIER problem is decided from the validator that ran, the test scope it named, its exit
/// status and its retained output. These tests replay three shapes that left a finished, independently reviewed execution
/// "waiting for classification": an analyzer warning in a command whose test runner passed, a BSD `sed` line deletion that
/// failed to parse, and a mixed edit/analyzer/test command whose test verdict was lost. Synthetic names throughout.
void main() {
  group('shell and scope helpers', () {
    test(
      'the tool\'s own "Shell cwd was reset" last line restores a directory the Bridge could not follow',
      () {
        const root = '/work/project';
        expect(
          shellCwdResetTo(
            'listing\nShell cwd was reset to /work/project',
            projectRoot: root,
          ),
          '.',
        );
        expect(
          shellCwdResetTo(
            'x\nShell cwd was reset to /work/project/sub/dir\n',
            projectRoot: root,
          ),
          'sub/dir',
        );
        expect(
          shellCwdResetTo(
            'x\nShell cwd was reset to /elsewhere/dir',
            projectRoot: root,
          ),
          '/elsewhere/dir',
        );
        // Only the final line of the result counts; text inside the output is data, not the tool's report.
        expect(
          shellCwdResetTo(
            'Shell cwd was reset to /work/project\nmore output',
            projectRoot: root,
          ),
          isNull,
        );
        expect(shellCwdResetTo('no notice here', projectRoot: root), isNull);
      },
    );

    test(
      'a runner behind NAME=value assignments names only the files it runs, not edited files or analyzer paths',
      () {
        final scope = testScope(
          r"sed -i '' '38s/a/b/' test/x/a_test.dart && cat > test/x/run_test.dart <<'EOF'"
          '\nvoid main() {}\nEOF\n'
          r'dart analyze tool test | tail -4; A=.runs/r5; OUT=$PWD/$A/o.json IN=cases.json flutter test test/x/run_test.dart > $A/run.txt 2>&1',
        );
        expect(scope['files'], ['test/x/run_test.dart']);
        expect(scope['dirs'], isEmpty);
      },
    );

    test(
      'the exit-status label is only a name: EXIT_STATUS, exit_code and exit all count, prose does not',
      () {
        for (final label in ['exit', 'EXIT_STATUS', 'exit_code', 'rc']) {
          final p = parseRetainedSteps(
            'dart analyze > out/a.txt 2>&1; echo "$label=\$?" >> out/a.txt',
          );
          expect(p.steps.map((s) => s.file), ['out/a.txt'], reason: label);
          expect(
            exitStatusLine.hasMatch('log\n$label=0\n'),
            isTrue,
            reason: label,
          );
        }
        final prose = parseRetainedSteps(
          'dart analyze > out/a.txt 2>&1; echo "DONE=\$?" >> out/a.txt',
        );
        expect(prose.steps, isEmpty);
        expect(exitStatusLine.hasMatch('log\nDONE=0\n'), isFalse);
      },
    );
  });

  test(
    'a baseline comparison reads the same status labels: EXIT_STATUS and exit lines leave the same failure signature',
    () {
      const body =
          'lib/a.dart:1 construct\nGUARD FAIL: 1 unreviewed constructs.';
      expect(
        failureSignature('$body\nEXIT_STATUS=1\n'),
        failureSignature('$body\nexit=1\n'),
      );
      expect(
        failureSignature('$body\nEXIT_STATUS=1\n'),
        isNot(failureSignature('$body\nlib/b.dart:2 other\nEXIT_STATUS=1\n')),
      );
    },
  );

  group('three live shapes against later evidence', () {
    late Harness h;
    late Execution e;
    late DateTime t0;
    String root() => h.tp.projectDir;
    DateTime at(int s) => t0.add(Duration(seconds: s));
    void write(String rel, String text, {DateTime? modified}) {
      final f = File('${root()}/$rel')..createSync(recursive: true);
      f.writeAsStringSync(text);
      f.setLastModifiedSync(modified ?? at(300));
    }

    const unusedImport =
        "warning - tool/inspect.dart:1:8 - Unused import: 'dart:ui'. Try removing the import directive. - unused_import";
    const constInfo =
        "info - test/inspect_test.dart:38:9 - Use 'const' with the constructor to improve performance. - prefer_const_constructors";
    const badSed =
        'Exit code 1\nsed: 1: "1{/import \'dart:ui\' sho ...": extra characters at the end of d command';

    /// Replays [calls] (Bash tool uses and their results) as the execution's transcript and reclassifies it.
    Future<void> replay(
      List<({String id, String command, String result, bool error})> calls,
    ) async {
      File(e.stdoutPath).writeAsStringSync('');
      h.monitor.tracker(e).catchUp();
      h.review.index(e).catchUp();
      final lines = <Map>[
        {
          'type': 'system',
          'subtype': 'init',
          'apiKeySource': 'none',
          'session_id': 'synthetic',
        },
      ];
      for (var i = 0; i < calls.length; i++) {
        final c = calls[i];
        lines.add({
          'type': 'assistant',
          'timestamp': at(420 + i).toIso8601String(),
          'message': {
            'content': [
              {
                'type': 'tool_use',
                'id': c.id,
                'name': 'Bash',
                'input': {'command': c.command},
              },
            ],
          },
        });
        lines.add({
          'type': 'user',
          'timestamp': at(440 + i).toIso8601String(),
          'message': {
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': c.id,
                'content': c.result,
                'is_error': c.error,
              },
            ],
          },
        });
      }
      File(
        e.stdoutPath,
      ).writeAsStringSync('${lines.map(jsonEncode).join('\n')}\n');
      await h.store.reclassify(e, force: true);
    }

    ({String id, String command, String result, bool error}) call(
      String id,
      String command,
      String result, {
      bool error = false,
    }) => (id: id, command: command, result: result, error: error);
    String evidenceId(String id) =>
        'ev_${h.review.index(e).events.firstWhere((x) => x.toolUseId == id).seq}';
    Future<List<String>> blockedEvents() async {
      final facts = await h.review.facts(e, compare: false);
      return [
        for (final x in facts.errors.items)
          if (x.classification == 'active_unresolved' ||
              x.classification == 'unverified')
            '${x.eventId}',
      ];
    }

    // The three earlier commands, as the transcript recorded them.
    final early = [
      // 1. The shell is left in a directory the Bridge cannot follow; the tool reports the reset.
      () => call(
        'c0',
        'cd ~/.cache/pkg && grep -n thing a.dart',
        'a.dart:3:thing\nShell cwd was reset to ROOT',
      ),
      // 2. Mixed edit + analyzer + test command whose test verdict was lost (the summary line was cut away).
      () => call(
        'c1',
        "mkdir -p test && cat > test/inspect_test.dart <<'EOF'\nvoid main() {}\nEOF\ndart format test tool >/dev/null; dart analyze tool test | tail -8; flutter test test/inspect_test.dart > /tmp/t21.txt 2>&1; echo exit=\$?; grep -E \"\\[E\\]\" -A8 /tmp/t21.txt | head -40 | cut -c1-230; tail -1 /tmp/t21.txt | cut -c1-70",
        'Analyzing tool, test...\n\n   $constInfo\n\n1 issue found.\nexit=1\n00:00 +5 -1: a case [E]\n  Bad state: No element\n/work/test/inspect_test.dart',
      ),
      // 3. An analyzer warning in a command whose test runner passed (8 passed).
      () => call(
        'c2',
        "f=tool/inspect.dart && sed -i '' -e '1s#.*#import x;#' \$f && dart format tool test >/dev/null; dart analyze tool test | tail -5; flutter test test/inspect_test.dart > /tmp/t21.txt 2>&1; echo exit=\$?; tail -1 /tmp/t21.txt | cut -c1-70",
        'Analyzing tool, test...\n\n$unusedImport\n   $constInfo\n\n2 issues found.\nexit=0\n00:00 +8: All tests passed!',
      ),
      // 4. A BSD sed line deletion the parser rejected: nothing ran.
      () => call(
        'c3',
        "sed -i '' \"1{/import 'dart:ui' show Rect;/d}\" tool/inspect.dart && sed -n 36,40p test/inspect_test.dart",
        badSed,
        error: true,
      ),
      // 5. The same deletion made later by a successful command.
      () => call(
        'c4',
        "sed -i '' '1,2{/^import .dart:ui/d;}' tool/inspect.dart; head -3 tool/inspect.dart",
        "import 'package:crypto/crypto.dart';",
      ),
      // 6. A separate real-data run: one test file, behind environment assignments.
      () => call(
        'c5',
        "sed -i '' '38s/a/b/' test/inspect_test.dart && cat > test/real_run_test.dart <<'EOF'\nvoid main() {}\nEOF\ndart format test >/dev/null; dart analyze tool test | tail -4; A=.runs/r5; OUT=\$PWD/\$A/o.json flutter test test/real_run_test.dart > \$A/run.txt 2>&1; echo \"EXIT_STATUS=\$?\" >> \$A/run.txt; tail -4 \$A/run.txt | cut -c1-200",
        'Analyzing tool, test...\nNo issues found!\n00:05 +1: All tests passed!\nEXIT_STATUS=0',
      ),
    ];

    setUp(() async {
      h = await Harness.create();
      e = await h.run('Synthetic completed execution');
      await h.completion(e);
      e.startedAt = DateTime.now().toUtc().subtract(
        const Duration(minutes: 30),
      );
      t0 = e.startedAt!;
      e.finishedAt = t0.add(const Duration(minutes: 10));
      File('${e.dir}/meta.json').writeAsStringSync(jsonEncode(e.toJson()));
      File(e.diffPath).writeAsStringSync(
        'diff --git a/tool/inspect.dart b/tool/inspect.dart\n--- a/tool/inspect.dart\n+++ b/tool/inspect.dart\n',
      );
    });
    tearDown(() async {
      await h.shutdown();
      h.dispose();
    });

    List<({String id, String command, String result, bool error})> withRoot({
      bool realRun = true,
    }) => [
      for (final c in early.map((f) => f()))
        if (realRun || c.id != 'c5')
          (
            id: c.id,
            command: c.command,
            result: c.result.replaceAll('ROOT', root()),
            error: c.error,
          ),
    ];

    Future<void> runWithRoot({
      String finalAnalyzerPaths = 'tool test',
      int finalAnalyzerExit = 0,
      String finalAnalyzerText = 'Analyzing tool, test...\nNo issues found!',
      String? finalTestsTarget = 'test',
      int finalTestsExit = 0,
      String finalTestsText = '01:07 +280 ~1: All tests passed!',
      bool deletedImportStillPresent = false,
      bool finalRuns = true,
      bool realRun = true,
    }) async {
      write(
        'tool/inspect.dart',
        deletedImportStillPresent
            ? "import 'dart:ui' show Rect;\nvoid f() {}\n"
            : 'void f() {}\n',
      );
      write('test/inspect_test.dart', 'void main() {}\n');
      write(
        '.runs/r5/run.txt',
        '00:05 +1: All tests passed!\nEXIT_STATUS=0\n',
        modified: at(432),
      );
      if (finalRuns) {
        write(
          '.runs/final/analyze_final.txt',
          '$finalAnalyzerText\nEXIT_STATUS=$finalAnalyzerExit\n',
          modified: at(445),
        );
        if (finalTestsTarget != null) {
          write(
            '.runs/final/tests_final.txt',
            '$finalTestsText\nEXIT_STATUS=$finalTestsExit\n',
            modified: at(446),
          );
        }
      }
      await replay([
        ...withRoot(realRun: realRun),
        if (finalRuns) ...[
          call(
            'c6',
            'V=.runs/final && mkdir -p \$V && dart analyze $finalAnalyzerPaths > \$V/analyze_final.txt 2>&1; echo "EXIT_STATUS=\$?" >> \$V/analyze_final.txt; tail -2 \$V/analyze_final.txt',
            '${finalAnalyzerText.split('\n').last}\nEXIT_STATUS=$finalAnalyzerExit',
          ),
          if (finalTestsTarget != null)
            call(
              'c7',
              'V=.runs/final; flutter test $finalTestsTarget > \$V/tests_final.txt 2>&1; echo "EXIT_STATUS=\$?" >> \$V/tests_final.txt; tail -2 \$V/tests_final.txt | cut -c1-120',
              '${finalTestsText.split('\n').last}\nEXIT_STATUS=$finalTestsExit',
            ),
        ],
      ]);
    }

    Future<Map<String, Map>> checkBy() async {
      final all = (await h.review.facts(e, compare: false)).checks.cast<Map>();
      return {
        for (final c in all.where((c) => c['derived_from'] == null))
          'ev_${c['seq']}': c,
      };
    }

    test(
      'later evidence that runs the same validators over the same files clears all three, and nothing else changes',
      () async {
        await runWithRoot();
        expect(await blockedEvents(), isEmpty);
        final byEvent = await checkBy();
        // Analyzer warning in a command whose runner passed: resolved by an analyzer pass over the same paths.
        expect(byEvent[evidenceId('c2')]!['failure_family'], 'analyzer');
        expect(byEvent[evidenceId('c2')]!['resolution'], isNotNull);
        // The lost test verdict is covered by the later run of the directory that holds the file.
        expect(byEvent[evidenceId('c1')]!['status'], 'unknown');
        expect(
          byEvent[evidenceId('c1')]!['resolution'],
          containsPair('event_id', evidenceId('c7')),
        );
        // The raw failure stays in history, now recovered by evidence rather than relabeled.
        final facts = await h.review.facts(e, compare: false);
        final sed = facts.errors.items.firstWhere(
          (x) => x.eventId == evidenceId('c3'),
        );
        expect(sed.classification, 'corrected_and_verified');
        expect(
          sed.resolution,
          containsPair('classification', 'recovered_edit'),
        );
        expect(sed.category, 'shell_command_failure');
        expect(
          (await h.review.facts(
            e,
            compare: false,
          )).errors.items.where((x) => x.eventId == evidenceId('c3')),
          hasLength(1),
        );
      },
    );

    test(
      'negative: an unrelated later pass (other paths, other test file) clears none of them',
      () async {
        await runWithRoot(
          finalAnalyzerPaths: 'other_dir',
          finalTestsTarget: 'test/unrelated_test.dart',
          realRun: false,
        );
        final blocked = await blockedEvents();
        expect(
          blocked,
          contains(evidenceId('c2')),
          reason: 'the warning is not covered by an analyzer pass elsewhere',
        );
        expect(
          blocked,
          contains(evidenceId('c3')),
          reason: 'the edit has no later passing check over its file',
        );
        final unknown = (await checkBy())[evidenceId('c1')]!;
        expect(
          unknown['resolution'],
          isNull,
          reason: 'a pass of another test file does not cover this one',
        );
      },
    );

    test(
      'the separate one-file real-data run covers the analyzer warning but not the other test file',
      () async {
        await runWithRoot(finalRuns: false);
        final blocked = await blockedEvents();
        expect(
          blocked,
          isNot(contains(evidenceId('c2'))),
          reason: 'its clean analyzer over the same paths covers the warning',
        );
        expect(
          (await checkBy())[evidenceId('c1')]!['resolution'],
          isNull,
          reason: 'it ran real_run_test.dart, not inspect_test.dart',
        );
        expect(
          blocked,
          isNot(contains(evidenceId('c3'))),
          reason:
              'the later successful edit plus that same clean analyzer pass show the deletion took effect',
        );
      },
    );

    test(
      'negative: with no final analyzer or test result, every flag stays',
      () async {
        await runWithRoot(finalRuns: false, realRun: false);
        final blocked = await blockedEvents();
        expect(blocked, containsAll([evidenceId('c2'), evidenceId('c3')]));
        expect((await checkBy())[evidenceId('c1')]!['resolution'], isNull);
      },
    );

    test(
      'negative: a genuine unresolved failure stays blocking even though an earlier pass exists',
      () async {
        await runWithRoot(
          finalAnalyzerExit: 3,
          finalAnalyzerText:
              "Analyzing tool, test...\n  error - tool/inspect.dart:2:3 - Undefined name 'x' - undefined_identifier\n\n1 issue found.",
          finalTestsExit: 1,
          finalTestsText: '00:03 +279 -1: Some tests failed.',
        );
        final facts = await h.review.facts(e, compare: false);
        final live = [
          for (final x in facts.errors.items)
            if (x.classification == 'active_unresolved') x.title,
        ];
        expect(live, isNotEmpty);
        expect(
          (await checkBy())[evidenceId('c1')]!['resolution'],
          isNull,
          reason: 'a failing later run is not a covering pass',
        );
      },
    );

    test(
      'negative: a deleted line that is still present in the final file is not recovered',
      () async {
        await runWithRoot(deletedImportStillPresent: true);
        final facts = await h.review.facts(e, compare: false);
        final sed = facts.errors.items.firstWhere(
          (x) => x.eventId == evidenceId('c3'),
        );
        expect(sed.classification, 'unverified');
      },
    );
  });
}
