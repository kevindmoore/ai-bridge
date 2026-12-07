import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Per-run scratch folders through a real (fake-claude) execution: TMPDIR,
/// TMP and TEMP point at `<run>/tmp`, the prompt names it, and the Bridge
/// deletes exactly that folder when the run is final.
void main() {
  late TestProject tp;
  late ExecutionManager manager;

  setUp(() async {
    tp = TestProject.create();
    manager = ExecutionManager(
      tp.config(executable: fakeClaudePath),
      pollInterval: const Duration(milliseconds: 100),
    );
    await manager.init();
  });
  tearDown(() async {
    await manager.stopAll();
    manager.dispose();
    tp.dispose();
  });

  test('the child gets the run scratch folder and it is removed when final', () async {
    final started = manager.start('demo', 'Please do the work. MODE=edit now please.');
    await manager.waitFor(started.id, const Duration(seconds: 30));
    final e = manager.get(started.id)!;
    expect(e.state, ExecutionState.completed, reason: e.error);

    final seen = File('${tp.projectDir}/../fake_tmp_${e.id}.txt').readAsStringSync().trim();
    expect(seen, '${e.dir}/tmp|${e.dir}/tmp|${e.dir}/tmp');
    // The recorded assignment is unchanged; the system prompt names the folder.
    expect(File(e.promptPath).readAsStringSync(), isNot(contains('Scratch files')));
    final args = File('${tp.projectDir}/../fake_args_${e.id}.txt').readAsStringSync();
    expect(args, contains('use ${e.dir}/tmp (the TMPDIR of this run)'));
    // The agent wrote into it; the Bridge removed it (and only it).
    expect(Directory('${e.dir}/tmp').existsSync(), isFalse);
    expect(File(e.metaPath).existsSync(), isTrue);
    expect(File(e.evidencePath).existsSync(), isTrue);
  });

  test('the note joins the system prompt and leaves other arguments alone', () {
    expect(withScratchNote(['-p', '--append-system-prompt', 'base', '--name', 'x'], 'NOTE'),
        ['-p', '--append-system-prompt', 'base\n\nNOTE', '--name', 'x']);
    expect(withScratchNote(['-p'], 'NOTE'), ['-p']);
  });
}
