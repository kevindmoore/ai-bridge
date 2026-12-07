import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/state_file.dart';
import 'package:test/test.dart';

/// Competing writers in separate OS processes. Atomic replacement alone loses updates (shown by the unlocked
/// control); the stores' locked read-modify-write loses none, and an interrupted write never leaves a partial file.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('concurrent_'));
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> spawn(List<(String, String, int)> jobs) async {
    final procs = await Future.wait([
      for (final j in jobs)
        Process.start(Platform.resolvedExecutable, ['run', 'test/fixtures/state_writer.dart', j.$1, dir.path, 'evt-exec_20261104_000000_aaaaaa', '${j.$3}']),
    ]);
    final codes = await Future.wait([
      for (final p in procs) () async {
        await p.stdout.drain<void>();
        await p.stderr.drain<void>();
        return p.exitCode;
      }(),
    ]);
    expect(codes, everyElement(0));
  }

  test('the unlocked control loses updates; the locked read-modify-write loses none (4 processes x 40)', () async {
    await spawn([for (var i = 0; i < 4; i++) ('counter_unlocked', '', 40)]);
    final lost = (jsonDecode(File('${dir.path}/counter2.json').readAsStringSync()) as Map)['n'] as int;
    // The control shows what atomic replacement alone does (it usually loses updates; whether it does on a given run
    // depends on scheduling, so this is reported, not asserted). The locked run below is the guarantee.
    // ignore: avoid_print
    print('unlocked control: $lost of 160 increments survived');
    expect(lost, lessThanOrEqualTo(160));
    await spawn([for (var i = 0; i < 4; i++) ('counter', '', 40)]);
    expect((jsonDecode(File('${dir.path}/counter.json').readAsStringSync()) as Map)['n'], 160);
    expect(dir.listSync().map((e) => e.path).where((p) => p.contains('.tmp-')), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('completion-event acknowledgements from 3 processes are all counted, none overwritten', () async {
    final id = 'evt-exec_20261104_000000_aaaaaa';
    Directory('${dir.path}/completion_events').createSync();
    File('${dir.path}/completion_events/$id.json').writeAsStringSync(jsonEncode({'event_id': id, 'execution_id': 'exec_20261104_000000_aaaaaa', 'project_id': 'demo', 'state': 'published', 'attempts': 1}));
    await spawn([for (var i = 0; i < 3; i++) ('ack', '', 25)]);
    final ev = jsonDecode(File('${dir.path}/completion_events/$id.json').readAsStringSync()) as Map;
    expect(ev['fetch_count'], 75);
    expect(ev['state'], 'acknowledged');
    expect(ev['attempts'], 1, reason: 'unrelated fields survive');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a write interrupted before the rename leaves the old record intact and a tmp file that is not a record', () {
    final p = '${dir.path}/r.json';
    writeAtomic(p, '{"v":1}');
    File('$p.tmp-999-0').writeAsStringSync('{"v":2'); // a writer killed mid-write
    expect(readStateJson(p).map, {'v': 1});
    writeAtomic(p, '{"v":3}');
    expect(readStateJson(p).map, {'v': 3});
  });
}
