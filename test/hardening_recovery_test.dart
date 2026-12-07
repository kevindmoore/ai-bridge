import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  late Harness h;
  setUp(() async {
    h = await Harness.create();
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  BridgeConfig rebound() {
    final json = jsonDecode(File(h.configPath).readAsStringSync()) as Map;
    final projects = json['projects'] as List;
    (projects.first as Map)['path'] = (projects.last as Map)['path'];
    projects.removeLast();
    return BridgeConfig.fromJson(json.cast<String, Object?>());
  }

  test(
    'running completion is preserved across a wrong-worktree restart and finalized only after restoration',
    () async {
      Directory('${h.tp.projectDir}/app').createSync();
      Directory('${h.tp.projectDir}/test').createSync();
      File('${h.tp.projectDir}/test/check.sh').writeAsStringSync('exit 0\n');
      final e = h.manager.start(
        'demo',
        'Disposable running completion MODE=greet DELAY=2',
      );
      while (e.pid == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final originalPid = e.pid;
      h.manager.dispose();
      final changed = rebound();
      final otherStatus = File(
        '${changed.project('demo')!.path}/STATUS.md',
      ).readAsStringSync();
      final wrong = ExecutionManager(changed);
      addTearDown(wrong.dispose);
      await wrong.init();
      expect(wrong.get(e.id)!.heldReason, contains('workspace changed'));
      expect(wrong.get(e.id)!.pid, originalPid);
      while (!File(e.exitCodePath).existsSync()) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(wrong.get(e.id)!.state, ExecutionState.running);
      expect(File(e.evidencePath).existsSync(), isFalse);
      expect(
        File('${changed.project('demo')!.path}/STATUS.md').readAsStringSync(),
        otherStatus,
      );
      wrong.dispose();
      final restored = ExecutionManager(h.config);
      addTearDown(restored.dispose);
      await restored.init();
      await restored.waitFor(e.id, const Duration(seconds: 10));
      expect(restored.get(e.id)!.state, ExecutionState.completed);
      expect(restored.get(e.id)!.pid, originalPid);
      expect(restored.recent('demo'), hasLength(1));
      h.manager = restored;
    },
  );

  test(
    'owner cancellation of a workspace-held queued task remains cancelled after restoration',
    () async {
      final e = h.manager.start(
        'demo',
        'Disposable queued cancellation fixture.',
      );
      h.manager.launchGate = (_) => 'Fixture pause before launch';
      while (e.heldReason == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      h.manager.dispose();
      final wrong = ExecutionManager(rebound());
      addTearDown(wrong.dispose);
      await wrong.init();
      expect((await wrong.stop(e.id)).state, ExecutionState.cancelled);
      expect(wrong.get(e.id)!.pid, isNull);
      wrong.dispose();
      final restored = ExecutionManager(h.config);
      addTearDown(restored.dispose);
      await restored.init();
      expect(restored.get(e.id)!.state, ExecutionState.cancelled);
      expect(restored.get(e.id)!.pid, isNull);
      expect(restored.recent('demo'), hasLength(1));
      h.manager = restored;
    },
  );
}
