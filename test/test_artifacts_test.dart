import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_test_artifacts.dart';
import 'package:test/test.dart';

import 'support.dart';

String report({
  required int pass,
  required int fail,
  int skip = 0,
  bool done = true,
}) {
  final b = StringBuffer();
  var id = 0;
  void t(String name, String result, {bool skipped = false}) {
    id++;
    b
      ..writeln('{"type":"testStart","test":{"id":$id,"name":"$name"}}')
      ..writeln(
        '{"type":"testDone","testID":$id,"result":"$result","skipped":$skipped,"hidden":false}',
      );
  }

  for (var i = 0; i < pass; i++) {
    t('passes $i', 'success');
  }
  for (var i = 0; i < fail; i++) {
    t('fails $i', 'failure');
  }
  for (var i = 0; i < skip; i++) {
    t('skipped $i', 'success', skipped: true);
  }
  b.writeln('{"type":"testStart","test":{"id":999,"name":"loading x"}}');
  b.writeln(
    '{"type":"testDone","testID":999,"result":"success","hidden":true}',
  );
  if (done) b.writeln('{"success":${fail == 0},"type":"done"}');
  return b.toString();
}

void main() {
  late TestProject tp;
  late Directory outside;
  setUp(() {
    tp = TestProject.create();
    outside = Directory.systemTemp.createTempSync('bridge-artifacts-');
  });
  tearDown(() {
    tp.dispose();
    outside.deleteSync(recursive: true);
  });

  Execution exec() => Execution(
    id: 'exec_20261022_100000_abcdef',
    projectId: 'demo',
    dir: tp.root.path,
    createdAt: DateTime.now().toUtc(),
    promptSha256: 'x',
    promptChars: 1,
    sessionMode: 'new',
  )..startedAt = DateTime.now().toUtc().subtract(const Duration(minutes: 5));

  ProjectConfig project({List<String> roots = const [], String? baseline}) =>
      BridgeConfig.fromJson({
        'state_dir': '${tp.root.path}/state',
        'projects': [
          {
            'id': 'demo',
            'path': tp.projectDir,
            'test_artifact_roots': roots,
            'test_baseline_file': ?baseline,
          },
        ],
      }).projects.single;

  test('finds report paths, resolving only plain variables', () {
    expect(
      reportPathFrom('flutter test --reporter json > out/r.jsonl'),
      'out/r.jsonl',
    );
    expect(
      reportPathFrom('T=/tmp/x && flutter test --reporter json > \$T/r.jsonl'),
      '/tmp/x/r.jsonl',
    );
    expect(
      reportPathFrom('dart test -r json > "/tmp/a b.json"'),
      '/tmp/a b.json',
    );
    expect(
      reportPathFrom('flutter test --file-reporter json:build/t.json'),
      'build/t.json',
    );
    expect(reportPathFrom('flutter test --reporter json > \$(mktemp)'), isNull);
    expect(
      reportPathFrom('flutter test --reporter json > \$UNSET/x.json'),
      isNull,
    );
    expect(reportPathFrom('flutter test > log.txt'), isNull);
  });

  test('reads a report written inside the project during the run', () async {
    Directory('${tp.projectDir}/build').createSync();
    File(
      '${tp.projectDir}/build/t.jsonl',
    ).writeAsStringSync(report(pass: 3, fail: 2, skip: 1));
    final r = await TestArtifactReader().read(
      'flutter test --reporter json > build/t.jsonl',
      exec(),
      project(),
    );
    expect(
      [r['status'], r['passed'], r['failed'], r['skipped']],
      ['failed', 3, 2, 1],
    );
    expect(r['failing_tests'], ['fails 0', 'fails 1']);
    expect((r['baseline'] as Map)['verified'], isFalse);
  });

  test(
    'refuses files outside approved locations, stale files and secrets',
    () async {
      final f = File('${outside.path}/t.jsonl')
        ..writeAsStringSync(report(pass: 1, fail: 0));
      final cmd = 'flutter test --reporter json > ${f.path}';
      expect(
        (await TestArtifactReader().read(cmd, exec(), project()))['status'],
        'not_allowed',
      );
      final ok = await TestArtifactReader().read(
        cmd,
        exec(),
        project(roots: [outside.path]),
      );
      expect(ok['status'], 'passed');
      f.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));
      expect(
        (await TestArtifactReader().read(
          cmd,
          exec(),
          project(roots: [outside.path]),
        ))['status'],
        'stale',
      );
      File('${tp.projectDir}/.env').writeAsStringSync(report(pass: 1, fail: 0));
      expect(
        (await TestArtifactReader().read(
          'flutter test --reporter json > .env',
          exec(),
          project(),
        ))['status'],
        'not_allowed',
      );
      expect(() => project(roots: ['/']), throwsA(isA<ConfigException>()));
      expect(
        () => project(roots: ['/private/tmp']),
        throwsA(isA<ConfigException>()),
      );
    },
  );

  test('incomplete reports are not treated as verified', () async {
    File(
      '${tp.projectDir}/r.jsonl',
    ).writeAsStringSync(report(pass: 5, fail: 0, done: false));
    final r = await TestArtifactReader().read(
      'flutter test --reporter json > r.jsonl',
      exec(),
      project(),
    );
    expect(r['status'], 'incomplete');
  });

  test(
    'baseline comparison is verified only against a configured baseline',
    () async {
      File(
        '${tp.projectDir}/r.jsonl',
      ).writeAsStringSync(report(pass: 2, fail: 2));
      File(
        '${tp.projectDir}/known_failures.txt',
      ).writeAsStringSync('fails 0\nfails 1\n');
      final same = await TestArtifactReader().read(
        'flutter test --reporter json > r.jsonl',
        exec(),
        project(baseline: 'known_failures.txt'),
      );
      expect((same['baseline'] as Map)['verified'], isTrue);
      expect((same['baseline'] as Map)['matches'], isTrue);
      File(
        '${tp.projectDir}/known_failures.txt',
      ).writeAsStringSync('fails 0\nold failure\n');
      final diff = await TestArtifactReader().read(
        'flutter test --reporter json > r.jsonl',
        exec(),
        project(baseline: 'known_failures.txt'),
      );
      final b = diff['baseline'] as Map;
      expect(
        [b['matches'], b['new_failures'], b['no_longer_failing']],
        [
          false,
          ['fails 1'],
          ['old failure'],
        ],
      );
    },
  );
}
