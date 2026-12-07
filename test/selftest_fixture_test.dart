import 'dart:io';

import 'package:test/test.dart';

import 'support.dart';

/// The bridge-selftest greeting fixture (`fake_claude.sh`): a correction
/// must change STATUS.md with its own actual test result, even when an
/// earlier run already left the same greeting and the same STATUS.md
/// (exec_20261026_175833_5f2cda and exec_20261026_180153_d1b403 changed
/// nothing there).
void main() {
  late Directory project;

  setUp(() {
    project = Directory.systemTemp.createTempSync('selftest_fixture');
    Directory('${project.path}/app').createSync();
    Directory('${project.path}/test').createSync();
    File('${project.path}/app/greet.sh').writeAsStringSync(
      r'echo "Hello $1"'
      "\n",
    );
    File(
      '${project.path}/test/expected.txt',
    ).writeAsStringSync('Hello, World!\n');
    File('${project.path}/test/check.sh').writeAsStringSync(_check);
    File('${project.path}/STATUS.md').writeAsStringSync('# STATUS\n');
  });
  tearDown(() => project.deleteSync(recursive: true));

  Future<String> run(String execution, String prompt) async {
    final p = await Process.start(
      fakeClaudePath,
      const ['-p'],
      workingDirectory: project.path,
      environment: {'CLAUDE_BRIDGE_EXECUTION_ID': execution},
    );
    p.stdin.write(prompt);
    await p.stdin.close();
    await p.stdout.drain<void>();
    await p.stderr.drain<void>();
    expect(await p.exitCode, 0);
    return File('${project.path}/STATUS.md').readAsStringSync();
  }

  test('each run records its own actual result in STATUS.md, so a '
      'correction and a documentation-only rerun are real changes', () async {
    final failed = await run('exec_a', 'Fix the greeting. MODE=greet BREAK');
    expect(
      failed,
      contains(
        "exec_a: app/greet.sh set; sh test/check.sh "
        "exit 1: FAIL greeting: expected 'Hello, World!', got 'Hello World!'",
      ),
    );

    final fixed = await run('exec_b', 'Correct exec_a; update STATUS.md.');
    expect(
      fixed,
      contains(
        'exec_b: app/greet.sh set; sh test/check.sh '
        'exit 0: PASS greeting: Hello, World!',
      ),
    );
    expect(fixed, contains('exec_a'), reason: 'history is kept');
    expect(
      File('${project.path}/app/greet.sh').readAsStringSync(),
      'echo "Hello, \$1!"\n',
    );

    // Same greeting already in place: STATUS.md still changes.
    final again = await run('exec_c', 'Only update STATUS.md.');
    expect(again, isNot(fixed));
    expect(
      again,
      contains('exec_c: app/greet.sh set; sh test/check.sh exit 0'),
    );
  });
}

const _check = '''
#!/bin/sh
out="\$(sh app/greet.sh World)"
expected="\$(cat test/expected.txt)"
if [ "\$out" = "\$expected" ]; then
  echo "PASS greeting: \$out"
else
  echo "FAIL greeting: expected '\$expected', got '\$out'"
  exit 1
fi
''';
