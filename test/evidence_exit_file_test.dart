import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/evidence_reconciliation.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// A later validator whose complete output and exit status the task retained in separate files (`cmd > OUT 2>&1; echo $? >
/// OUT.exit`) can correct an earlier failure, but only when the Bridge itself reads both files, they were written by that
/// invocation inside the execution, the status is a bare integer, and the analyzed paths cover the failure. A wrapper that exited
/// 0 proves nothing by itself. Synthetic files and names.
void main() {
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

  const warning =
      'Analyzing a.dart...\n\n  warning - lib/a.dart:1:8 - Unused import: \'dart:ui\'. Try removing the import directive. - unused_import\n\n1 issue found.';
  const clean = 'Analyzing a.dart...\nNo issues found!';

  setUp(() async {
    h = await Harness.create();
    e = await h.run('Synthetic completed execution');
    await h.completion(e);
    e.startedAt = DateTime.now().toUtc().subtract(const Duration(minutes: 30));
    t0 = e.startedAt!;
    e.finishedAt = t0.add(const Duration(minutes: 10));
    File('${e.dir}/meta.json').writeAsStringSync(jsonEncode(e.toJson()));
    File(e.diffPath).writeAsStringSync(
      'diff --git a/lib/a.dart b/lib/a.dart\n--- a/lib/a.dart\n+++ b/lib/a.dart\n',
    );
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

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

  /// The failed analyzer run, then the later compound command whose validator output and status were retained.
  Future<Map<String, Object?>> classify({
    String analyzed = 'lib/a.dart',
    String output = clean,
    String? exitFile = '0\n',
    DateTime? exitModified,
    bool wrapperOnly = false,
  }) async {
    write('lib/a.dart', 'void f() {}\n');
    write('.runs/f/a.txt', '$output\n', modified: at(445));
    if (exitFile != null) {
      write('.runs/f/a.exit', exitFile, modified: exitModified ?? at(445));
    }
    await replay([
      call('c1', 'dart analyze lib/a.dart', warning, error: true),
      call(
        'c2',
        'V=.runs/f; mkdir -p \$V; dart analyze $analyzed > \$V/a.txt 2>&1; echo \$? > \$V/a.exit; cat \$V/a.exit',
        wrapperOnly ? '0' : '0',
      ),
    ]);
    final facts = await h.review.facts(e, compare: false);
    return reconcileEvidence(
      facts.checks,
      review: {'status': 'reviewed', 'acceptance_met': true, 'at': 'x'},
    );
  }

  List<String> open(Map<String, Object?> r) => [
    for (final x in (r['current_failures'] as List)) '${(x as Map)['kind']}',
  ];

  test(
    'a retained pass over the same path, with a readable exit file, corrects the failure and links the pass',
    () async {
      final r = await classify();
      expect(open(r), isEmpty, reason: '${r['current_failures']}');
      final corrected = (r['corrected_failures'] as List).cast<Map>();
      expect(corrected, isNotEmpty);
      expect(corrected.first['resolved_by'], startsWith('ev_'));
      // The original failed event is still in the history as recorded.
      final facts = await h.review.facts(e, compare: false);
      expect(
        facts.checks.where(
          (c) => c['derived_from'] == null && c['status'] == 'failed',
        ),
        isNotEmpty,
      );
    },
  );

  test(
    'a non-zero retained status is a failure, never corrected by the wrapper that exited 0',
    () async {
      final r = await classify(exitFile: '1\n');
      expect(open(r), isNotEmpty);
      expect((r['counts'] as Map)['current_failures'], greaterThan(0));
    },
  );

  test(
    'a missing exit file proves nothing: the earlier failure stays current and the wrapper is unknown',
    () async {
      final r = await classify(exitFile: null);
      expect(open(r), isNotEmpty);
    },
  );

  test('an exit file that is not a bare integer proves nothing', () async {
    final r = await classify(exitFile: 'exit=0 maybe\n');
    expect(open(r), isNotEmpty);
  });

  test(
    'an exit file written before the invocation (stale) proves nothing',
    () async {
      final r = await classify(exitModified: at(-3600));
      expect(open(r), isNotEmpty);
    },
  );

  test(
    'a retained output that does not show a pass proves nothing even with status 0',
    () async {
      final r = await classify(output: 'some unrelated text');
      expect(open(r), isNotEmpty);
    },
  );

  test(
    'a later pass over a different path does not cover the failure',
    () async {
      final r = await classify(analyzed: 'lib/other.dart', output: clean);
      expect(open(r), isNotEmpty);
    },
  );
}
