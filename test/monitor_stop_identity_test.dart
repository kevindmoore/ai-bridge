import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'package:ai_bridge/src/execution/process_group.dart';

void main() {
  for (final anotherWrapper in [false, true]) {
    test(
      'stale stop record never signals ${anotherWrapper ? 'another execution wrapper' : 'a non-wrapper process'}',
      () async {
        final h = await Harness.create();
        addTearDown(() async {
          await h.shutdown();
          h.dispose();
        });
        final original = h.manager.start(
          'demo',
          'Disposable identity fixture MODE=sleep',
        );
        while (original.pid == null) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          await isWrapperAlive(original.pid!, executionDir: original.dir),
          true,
        );
        final originalPid = original.pid;
        final originalGroup = original.pgid;
        Process? unrelated;
        int foreignPid;
        int foreignGroup;
        if (anotherWrapper) {
          final other = h.manager.start(
            'other',
            'Corrective successor MODE=sleep',
            continuation: {'kind': 'correction', 'predecessor': original.id},
          );
          while (other.pid == null) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          final command = await Process.run('ps', [
            '-ww',
            '-o',
            'command=',
            '-p',
            '${other.pid}',
          ]);
          expect(command.stdout, contains('CORRECTIVE run for ${original.id}'));
          expect(
            await isWrapperAlive(other.pid!, executionDir: other.dir),
            true,
          );
          expect(
            await isWrapperAlive(other.pid!, executionDir: original.dir),
            false,
          );
          foreignPid = other.pid!;
          foreignGroup = other.pgid!;
        } else {
          unrelated = await Process.start('/bin/sleep', [
            '60',
          ], mode: ProcessStartMode.detached);
          foreignPid = unrelated.pid;
          foreignGroup = unrelated.pid;
        }
        // Freeze fixture polling and model a stale pid/pgid in a persisted record.
        h.manager.dispose();
        original.pid = foreignPid;
        original.pgid = foreignGroup;
        original.save();
        final stale = ExecutionManager(h.config)..loadRecords();
        addTearDown(stale.dispose);
        try {
          await expectLater(
            stale.stop(original.id),
            throwsA(
              isA<ToolError>().having(
                (e) => e.message,
                'message',
                contains('No unverified process was signalled'),
              ),
            ),
          );
          final alive = await Process.run('ps', [
            '-p',
            '$foreignPid',
            '-o',
            'stat=',
          ]);
          expect(alive.exitCode, 0);
          expect('${alive.stdout}'.trim(), isNot(startsWith('Z')));
          expect(
            stale.get(original.id)!.cancelRequested,
            true,
            reason: 'owner intent remains visible and recoverable',
          );
        } finally {
          original.pid = originalPid;
          original.pgid = originalGroup;
          original.save();
          if (unrelated != null) {
            Process.killPid(unrelated.pid, ProcessSignal.sigterm);
          }
        }
      },
    );
  }
}
