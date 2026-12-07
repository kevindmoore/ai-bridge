import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/log.dart' as bridge_log;
import 'package:ai_bridge/src/review/retained_steps.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// "PathDeniedException: Path "tmp/../m245/build.log" may not contain ".."" (2026-11-26): a check in an acme-app run
/// redirected its output to `$TMPDIR/../m245/build.log`, a file inside the execution's own folder. The retained-step reader
/// handed the un-normalized path to the strict project reader, which threw, and nothing caught it, so every view of that
/// execution (the Monitor summary, the review, the connector tools) failed. Now the path is normalized first: inside the
/// project or the execution's own folder it is read; outside, the step is recorded as unread and nothing throws. And a
/// failure while reading one execution's evidence is shown on that execution only and logged once. Synthetic files.
void main() {
  late Harness h;
  late Execution e;
  late DateTime t0;
  String root() => h.tp.projectDir;
  DateTime at(int s) => t0.add(Duration(seconds: s));
  const clean = 'Analyzing a.dart...\nNo issues found!';

  void write(String path, String text) {
    final f = File(path.startsWith('/') ? path : '${root()}/$path')..createSync(recursive: true);
    f.writeAsStringSync(text);
    f.setLastModifiedSync(at(445));
  }

  Future<Execution> finished() async {
    final x = await h.run('Synthetic completed execution');
    await h.completion(x);
    x.startedAt = DateTime.now().toUtc().subtract(const Duration(minutes: 30));
    t0 = x.startedAt!;
    x.finishedAt = t0.add(const Duration(minutes: 10));
    File('${x.dir}/meta.json').writeAsStringSync(jsonEncode(x.toJson()));
    return x;
  }

  setUp(() async {
    h = await Harness.create();
    e = await finished();
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<void> replay(Execution x, String command, String result) async {
    final lines = <Map>[
      {'type': 'system', 'subtype': 'init', 'apiKeySource': 'none', 'session_id': 'synthetic'},
      {
        'type': 'assistant',
        'timestamp': at(420).toIso8601String(),
        'message': {
          'content': [
            {'type': 'tool_use', 'id': 'c1', 'name': 'Bash', 'input': {'command': command}},
          ],
        },
      },
      {
        'type': 'user',
        'timestamp': at(440).toIso8601String(),
        'message': {
          'content': [
            {'type': 'tool_result', 'tool_use_id': 'c1', 'content': result, 'is_error': false},
          ],
        },
      },
    ];
    File(x.stdoutPath).writeAsStringSync('${lines.map(jsonEncode).join('\n')}\n');
    await h.store.reclassify(x, force: true);
  }

  test('a redirect to "\$TMPDIR/../x/build.log" is normalized into the execution\'s own folder and read', () async {
    write('lib/a.dart', 'void f() {}\n');
    write('${e.dir}/m245/build.log', '$clean\n');
    write('${e.dir}/m245/build.exit', '0\n');
    await replay(
      e,
      r'mkdir -p $TMPDIR/../m245; dart analyze lib/a.dart > $TMPDIR/../m245/build.log 2>&1; echo $? > $TMPDIR/../m245/build.exit',
      '',
    );
    final steps = retainedStepChecks(e, root());
    final step = steps.checks.singleWhere((c) => c['command'] == 'dart analyze lib/a.dart');
    expect(step['retained_file'], '${e.dir}/m245/build.log', reason: 'the normalized path, never "tmp/../m245/build.log"');
    expect(step['status'], 'passed', reason: '$step');
    expect(step['exit_code'], 0);
    // Every view of the execution reads it without an error.
    final summary = await h.monitor.summary(e);
    expect(summary['evidence_error'], isNull);
    await h.monitor.currentEvidence(e);
  });

  test('a redirect that escapes the project and the execution folder is a recorded, unread check; nothing throws', () async {
    write('lib/a.dart', 'void f() {}\n');
    await replay(
      e,
      r'dart analyze lib/a.dart > $TMPDIR/../../../outside.log 2>&1; echo $? > $TMPDIR/../../../outside.exit',
      '',
    );
    final steps = retainedStepChecks(e, root());
    final step = steps.checks.singleWhere((c) => c['command'] == 'dart analyze lib/a.dart');
    expect(step['status'], 'unknown');
    expect(step['basis'], contains('outside what the Bridge reads'));
    final summary = await h.monitor.summary(e);
    expect(summary['evidence_error'], isNull);
  });

  test('a relative "../../outside.log" redirect is never read and never passes; nothing throws', () async {
    write('lib/a.dart', 'void f() {}\n');
    final outsideLog = File('${root()}/../../outside.log');
    await replay(e, r'dart analyze lib/a.dart > ../../outside.log 2>&1; echo $? > ../../outside.exit', '');
    // The statement leaves the project, so no retained step is derived from it (nothing outside is read).
    final steps = retainedStepChecks(e, root());
    expect(steps.checks.where((c) => c['command'] == 'dart analyze lib/a.dart'), isEmpty);
    expect(outsideLog.existsSync(), isFalse, reason: 'the fixture writes nothing outside the project');
    final summary = await h.monitor.summary(e);
    expect(summary['evidence_error'], isNull);
    // No check of that command is shown as passed.
    final recorded = (summary['checks'] as List).cast<Map>().where((c) => '${c['command']}'.contains('outside.log'));
    expect(recorded.where((c) => c['status'] == 'passed'), isEmpty, reason: '$recorded');
  });

  test('a retained file reached through a link that leaves the project is recorded, never read, and nothing throws', () async {
    write('lib/a.dart', 'void f() {}\n');
    final outside = Directory.systemTemp.createTempSync('bridge-outside-');
    addTearDown(() => outside.deleteSync(recursive: true));
    File('${outside.path}/real.log').writeAsStringSync('$clean\n');
    Directory('${root()}/.runs').createSync(recursive: true);
    Link('${root()}/.runs/build.log').createSync('${outside.path}/real.log');
    write('.runs/build.exit', '0\n');
    await replay(e, r'dart analyze lib/a.dart > .runs/build.log 2>&1; echo $? > .runs/build.exit', '');
    final steps = retainedStepChecks(e, root());
    final step = steps.checks.singleWhere((c) => c['command'] == 'dart analyze lib/a.dart');
    expect(step['status'], isNot('passed'));
    expect('${step['basis']}', contains('outside what the Bridge reads'));
    expect((await h.monitor.summary(e))['evidence_error'], isNull);
  });

  test('one execution whose evidence cannot be read fails only itself, fail-closed, and is logged once', () async {
    final other = await finished();
    write('lib/a.dart', 'void f() {}\n');
    write('.runs/a.txt', '$clean\n');
    write('.runs/a.exit', '0\n');
    await replay(other, r'dart analyze lib/a.dart > .runs/a.txt 2>&1; echo $? > .runs/a.exit', '');
    await replay(e, r'dart analyze lib/a.dart > .runs/a.txt 2>&1; echo $? > .runs/a.exit', '');
    // The broken execution: its recorded stream is no longer valid UTF-8, so reading its retained steps throws.
    File(e.stdoutPath).writeAsBytesSync([...File(e.stdoutPath).readAsBytesSync(), 0xff, 0xfe, 0x0a]);

    final logFile = File('${h.tp.root.path}/bridge.log');
    final sink = logFile.openWrite();
    bridge_log.logSink = sink;
    addTearDown(() => bridge_log.logSink = null);

    final broken = await h.monitor.summary(e);
    final again = await h.monitor.summary(e);
    await h.monitor.currentEvidence(e);
    final error = broken['evidence_error'] as Map;
    expect(error['reference'], startsWith('err-'));
    expect(error['message'], 'Evidence could not be read (error ${error['reference']}).');
    expect((again['evidence_error'] as Map)['reference'], error['reference'], reason: 'the same failure keeps its reference');
    // Fail-closed: the execution carries an unknown check naming the reference, so it cannot be accepted on this reading.
    final marker = (broken['checks'] as List).cast<Map>().singleWhere((c) => c['evidence_error'] != null);
    expect(marker['status'], 'unknown');
    expect(marker['basis'], contains('${error['reference']}'));

    // The other execution is untouched.
    final fine = await h.monitor.summary(other);
    expect(fine['evidence_error'], isNull);
    expect((fine['checks'] as List).cast<Map>().any((c) => c['command'] == 'dart analyze lib/a.dart' && c['status'] == 'passed'), isTrue);

    await sink.flush();
    bridge_log.logSink = null;
    await sink.close();
    final logged = logFile.readAsStringSync();
    expect(RegExp('Internal failure \\[[^\\]]+\\] in MonitorService.evidence\\(${e.id}\\)').allMatches(logged).length, 1);
  });
}
