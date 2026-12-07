import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late TestProject tp;
  late ExecutionManager manager;

  Future<ExecutionManager> newManager({
    List<List<String>> verify = const [],
  }) async {
    final m = ExecutionManager(
      tp.config(executable: fakeClaudePath, verify: verify),
      pollInterval: const Duration(milliseconds: 100),
    );
    await m.init();
    return m;
  }

  Future<Execution> finish(ExecutionManager m, Execution e) async {
    await m.waitFor(e.id, const Duration(seconds: 30));
    return m.get(e.id)!;
  }

  bool alive(int pid) {
    final r = Process.runSync('ps', ['-o', 'stat=', '-p', '$pid']);
    final s = (r.stdout as String).trim();
    return r.exitCode == 0 && s.isNotEmpty && !s.startsWith('Z');
  }

  setUp(() async {
    tp = TestProject.create();
    manager = await newManager();
  });
  tearDown(() async {
    await manager.stopAll();
    manager.dispose();
    tp.dispose();
  });

  test(
    'completed task reports only its own changes as verified evidence',
    () async {
      // Pre-existing uncommitted work must not be attributed to the task.
      File('${tp.projectDir}/preexisting.txt').writeAsStringSync('user wip\n');
      final e = await finish(
        manager,
        manager.start('demo', 'Please do the work. MODE=edit now please.'),
      );
      expect(e.state, ExecutionState.completed, reason: e.error);
      expect(e.exitCode, 0);
      expect(e.sessionId, 'sess-edit');

      final ev = manager.readEvidence(e)!;
      final git = ev['git'] as Map;
      expect(git['available'], true);
      final changed = (git['changed_files'] as List).join('\n');
      expect(changed, contains('lib.txt'));
      expect(changed, contains('new_file.txt'));
      expect(changed, contains('STATUS.md'));
      expect(changed, isNot(contains('preexisting.txt')));
      expect(manager.readDiff(e), contains('+changed by task'));
      expect((ev['status_file'] as Map)['changed'], true);
      final claude = ev['claude'] as Map;
      expect(claude['final_response'], 'All done. Tests pass.');
      expect((claude['test_commands'] as List).single['result'], 'success');
      expect(
        (claude['permission_denials'] as List).single['target'],
        'git push origin main',
      );
      expect(claude['files_edited'], ['lib.txt']);

      // The bridge never touched the project's git state.
      final status =
          Process.runSync('git', [
                'status',
                '--porcelain',
              ], workingDirectory: tp.projectDir).stdout
              as String;
      expect(status, contains('?? new_file.txt'));
      expect(status, contains(' M lib.txt'));

      // Args: prompt via stdin, auto mode, no resume on first run.
      final args = File(
        '${tp.root.path}/fake_args_${e.id}.txt',
      ).readAsStringSync();
      expect(args, contains('auto'));
      expect(args, isNot(contains('--resume')));
      expect(args, isNot(contains('MODE=edit')));

      // Rendered result separates verified evidence from claims.
      final tools = BridgeTools(manager.config, manager);
      final out = await tools.call('get_task_result', {'execution_id': e.id});
      expect(out.text, contains('## Verified by the bridge'));
      expect(out.text, contains('not verified by the bridge'));
      expect(out.text, contains('UPDATED by this task'));
      expect(out.text, contains('+brand new'));
      expect(out.structured['state'], 'completed');
    },
  );

  test('next task continues the saved Claude session', () async {
    await finish(manager, manager.start('demo', 'First task. MODE=edit go.'));
    final e = await finish(
      manager,
      manager.start('demo', 'Second task, other.'),
    );
    final args = File(
      '${tp.root.path}/fake_args_${e.id}.txt',
    ).readAsStringSync();
    expect(args, contains('--resume\nsess-edit'));
    expect(e.resumedSessionId, 'sess-edit');
  });

  test('falls back to a new session when resume fails', () async {
    await finish(manager, manager.start('demo', 'First task. MODE=edit go.'));
    final e = await finish(
      manager,
      manager.start('demo', 'Resume me please. MODE=noresume'),
    );
    expect(e.resumeFallback, isTrue);
    expect(e.state, ExecutionState.completed, reason: e.error);
    expect(e.sessionId, 'sess-other');
  });

  test('one active task per project and duplicate rejection', () async {
    final e = manager.start('demo', 'Long running work. MODE=sleep zz');
    expect(
      () => manager.start('demo', 'Another assignment entirely here.'),
      throwsA(
        isA<ToolError>().having(
          (t) => t.message,
          'message',
          contains('already has an active'),
        ),
      ),
    );
    await manager.stop(e.id);
    expect(
      () => manager.start('demo', 'Long running work. MODE=sleep zz'),
      throwsA(
        isA<ToolError>().having(
          (t) => t.message,
          'message',
          contains('already submitted'),
        ),
      ),
    );
    final again = manager.start(
      'demo',
      'Long running work. MODE=sleep zz',
      allowRepeat: true,
    );
    await manager.stop(again.id);
  });

  test('stop terminates the whole process tree and keeps logs', () async {
    final e = manager.start('demo', 'Long running work. MODE=sleep zz');
    final childFile = File('${tp.root.path}/fake_child_${e.id}.pid');
    for (var i = 0; i < 100 && !childFile.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final child = int.parse(childFile.readAsStringSync().trim());
    expect(alive(child), isTrue);
    final stopped = await manager.stop(e.id);
    expect(stopped.state, ExecutionState.cancelled);
    expect(alive(child), isFalse, reason: 'grandchild sleep must be killed');
    expect(alive(e.pid!), isFalse);
    expect(File(e.stdoutPath).readAsStringSync(), contains('sess-sleep'));
    expect(manager.readEvidence(e), isNotNull);
  });

  test('failed run surfaces exit code and stderr', () async {
    final e = await finish(
      manager,
      manager.start('demo', 'Break it. MODE=fail x'),
    );
    expect(e.state, ExecutionState.failed);
    expect(e.exitCode, 3);
    expect(e.error, contains('simulated failure'));
  });

  test('a stop that lands while the process is being spawned ends the process instead of waiting on itself', () async {
    // Repeated: the window is the few milliseconds between the queued state and the pid. Before the fix a stop in it
    // returned only after the 30 s wait, because the launch asked the (still pending) stop to terminate its own spawn.
    for (var i = 0; i < 6; i++) {
      final e = manager.start('demo', 'Spawn then stop $i. MODE=sleep zz', allowRepeat: true);
      await Future<void>.delayed(Duration(milliseconds: 20 * i));
      final watch = Stopwatch()..start();
      final stopped = await manager.stop(e.id);
      expect(watch.elapsed, lessThan(const Duration(seconds: 15)), reason: 'iteration $i');
      expect(stopped.state, ExecutionState.cancelled, reason: 'iteration $i');
      final pid = stopped.pid;
      if (pid != null) expect(alive(pid), false, reason: 'the spawned process was ended (iteration $i)');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('bridge restart re-adopts a running task', () async {
    final e = manager.start('demo', 'Long running work. MODE=sleep zz');
    for (
      var i = 0;
      i < 100 && manager.get(e.id)!.state != ExecutionState.running;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    manager.dispose(); // Simulates the bridge exiting; the task keeps running.
    final restarted = await newManager();
    manager = restarted; // The disposed manager no longer owns the process; tearDown stops it through the live one.
    final adopted = restarted.get(e.id)!;
    expect(adopted.state, ExecutionState.running);
    expect(restarted.activeFor('demo')?.id, e.id);
    final stopped = await restarted.stop(e.id);
    expect(stopped.state, ExecutionState.cancelled);
  });

  test(
    'bridge-run verify commands are reported as verified evidence',
    () async {
      manager.dispose();
      manager = await newManager(
        verify: [
          ['git', 'diff', '--stat'],
          ['false'],
        ],
      );
      final e = await finish(
        manager,
        manager.start('demo', 'Do it. MODE=edit now'),
      );
      final verify = manager.readEvidence(e)!['bridge_verify_commands'] as List;
      expect(verify[0]['passed'], true);
      expect(verify[0]['output_tail'], contains('lib.txt'));
      expect(verify[1]['passed'], false);
    },
  );

  group('lifecycle', () {
    test(
      'finish event then process exit: finalizing, then completed',
      () async {
        manager.dispose();
        // A slow bridge verify command holds the execution in finalizing.
        manager = await newManager(
          verify: [
            ['sleep', '2'],
          ],
        );
        final e = manager.start('demo', 'Do it. MODE=edit please now');
        var sawFinalizing = false;
        for (var i = 0; i < 200 && isActive(manager.get(e.id)!.state); i++) {
          if (manager.get(e.id)!.state == ExecutionState.finalizing) {
            sawFinalizing = true;
            expect(manager.get(e.id)!.processEndedAt, isNotNull);
            expect(manager.get(e.id)!.finishedAt, isNull);
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(sawFinalizing, isTrue);
        final done = manager.get(e.id)!;
        expect(done.lifecycle, 'completed');
        expect(done.finishedAt!.isAfter(done.processEndedAt!), isTrue);
        expect(File(done.evidencePath).existsSync(), isTrue);
      },
    );

    test('bridge restart during finalization resumes it', () async {
      final e = await finish(
        manager,
        manager.start('demo', 'Do it. MODE=edit go now'),
      );
      expect(e.lifecycle, 'completed');
      // Rewind the record to "finalizing" with no evidence, as if the
      // bridge died while collecting evidence.
      final meta =
          jsonDecode(File(e.metaPath).readAsStringSync())
              as Map<String, dynamic>;
      meta['state'] = 'finalizing';
      meta['finished_at'] = null;
      File(e.metaPath).writeAsStringSync(jsonEncode(meta));
      File(e.evidencePath).deleteSync();
      manager.dispose();
      manager = await newManager();
      expect(manager.get(e.id)!.state, ExecutionState.finalizing);
      await manager.waitFor(e.id, const Duration(seconds: 20));
      final resumed = manager.get(e.id)!;
      expect(resumed.lifecycle, 'completed');
      expect(File(resumed.evidencePath).existsSync(), isTrue);
      expect(manager.readEvidence(resumed)!['git'], isNotNull);
    });

    test(
      'a process killed externally becomes interrupted, logs kept',
      () async {
        final e = manager.start('demo', 'Long running work. MODE=sleep zz');
        for (
          var i = 0;
          i < 100 && manager.get(e.id)!.state != ExecutionState.running;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
        // SIGKILL the whole group: no exit-code file is written.
        Process.runSync('kill', ['-KILL', '--', '-${e.pgid}']);
        await manager.waitFor(e.id, const Duration(seconds: 20));
        final dead = manager.get(e.id)!;
        expect(dead.lifecycle, 'interrupted');
        expect(dead.error, contains('without recording a status'));
        expect(
          File(dead.stdoutPath).readAsStringSync(),
          contains('sess-sleep'),
        );
      },
    );

    test(
      'stale running record with a dead process is reconciled at start',
      () async {
        final e = await finish(
          manager,
          manager.start('demo', 'Do it. MODE=edit stale'),
        );
        final meta =
            jsonDecode(File(e.metaPath).readAsStringSync())
                as Map<String, dynamic>;
        meta['state'] = 'running';
        meta['finished_at'] = null;
        meta['pid'] = 999999; // no such process
        File(e.metaPath).writeAsStringSync(jsonEncode(meta));
        File(e.exitCodePath).deleteSync();
        manager.dispose();
        manager = await newManager();
        final reconciled = manager.get(e.id)!;
        expect(reconciled.lifecycle, 'interrupted');
        expect(isActive(reconciled.state), isFalse);
        expect(File(reconciled.stdoutPath).existsSync(), isTrue);
      },
    );
  });
}
