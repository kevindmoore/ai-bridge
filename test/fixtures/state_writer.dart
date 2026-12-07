// Child process for concurrent_writers_test.dart: performs real store updates against a shared state directory.
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/completion_events.dart';
import 'package:ai_bridge/src/state_lock.dart';
import 'package:ai_bridge/src/state_file.dart';

Future<void> main(List<String> a) async {
  final mode = a[0], state = a[1], id = a[2];
  final n = int.parse(a[3]);
  switch (mode) {
    case 'ack':
      final q = CompletionEventQueue(state, lookup: (_) => null, payloadOf: (e, i) async => {});
      for (var i = 0; i < n; i++) {
        await q.acknowledge(id, 'writer-$pid');
      }
    case 'counter':
      // The unsafe shape (read, modify, write), made safe only by the lock.
      for (var i = 0; i < n; i++) {
        StateLock.run('$state/counter.lock', () {
          final r = readStateJson('$state/counter.json');
          final v = (r.map?['n'] as int?) ?? 0;
          writeAtomic('$state/counter.json', '{"n":${v + 1}}');
        });
      }
    case 'counter_unlocked':
      for (var i = 0; i < n; i++) {
        final r = readStateJson('$state/counter2.json');
        final v = (r.map?['n'] as int?) ?? 0;
        sleep(const Duration(microseconds: 200));
        writeAtomic('$state/counter2.json', '{"n":${v + 1}}');
      }
  }
  stdout.write('ok');
}
