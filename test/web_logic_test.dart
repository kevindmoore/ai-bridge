import 'dart:io';

import 'package:test/test.dart';

/// Runs the dashboard's JavaScript unit tests with Node's built-in runner.
void main() {
  final node = Process.runSync('which', ['node']).stdout.toString().trim();
  test('dashboard state logic (node --test)', () async {
    final files = Directory('test/web')
        .listSync()
        .map((f) => f.path)
        .where((p) => p.endsWith('.test.js'))
        .toList();
    final r = await Process.run(node, ['--test', ...files]);
    expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
  }, skip: node.isEmpty ? 'node is not installed' : false);
}
