import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../tool/deploy_provenance.dart' show sha256OfFile;
import '../tool/ledger_candidate.dart';

/// The candidate-ledger preparation on temporary fixtures only: unrelated entries survive, mismatched inputs are rejected,
/// and the installed ledger is never written.
void main() {
  late Directory tmp;
  late Directory retainedDir;
  late Map<String, Object?> current;
  late Map<String, Object?> retained;

  Map<String, Object?> entry(String path, String sha, String tree) => {
    'path': path,
    'sha256': sha,
    'recorded_at': '2026-11-14T15:57:00Z',
    'source': {'git_head': 'abc', 'branch': 'main', 'uncommitted_changes_in_scope': true, 'source_tree_sha256': tree, 'scope': ['bin', 'lib']},
  };

  setUp(() {
    tmp = Directory(Directory.systemTemp.createTempSync('ledger-cand-').resolveSymbolicLinksSync());
    retainedDir = Directory('${tmp.path}/retained')..createSync();
    File('${retainedDir.path}/bridge_test').writeAsStringSync('old-test');
    File('${retainedDir.path}/chatgpt_handoff').writeAsStringSync('old-handoff');
    String h(String n) => sha256OfFile(File('${retainedDir.path}/$n'));
    current = {
      'schema_version': 1,
      'canonical_source': '/repo',
      'artifacts': {
        'monitor_bundle': entry('/repo/web/main.dart.js', 'mon', 'treeM'),
        'bridge_server': entry('/repo/build/bridge_server', 'srv-current', 'treeNow'),
        'bridge_test': entry('/repo/build/bridge_test', 'new-test', 'treeNow'),
        'chatgpt_handoff': entry('/repo/build/chatgpt_handoff', 'new-handoff', 'treeNow'),
      },
    };
    retained = {
      'schema_version': 1,
      'canonical_source': '/repo',
      'artifacts': {
        'bridge_server': entry('/repo/build/bridge_server', 'srv-old', 'treeOld'),
        'bridge_test': entry('/repo/build/bridge_test', h('bridge_test'), 'treeOld'),
        'chatgpt_handoff': entry('/repo/build/chatgpt_handoff', h('chatgpt_handoff'), 'treeOld'),
      },
    };
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Map<String, Object?> build() => candidateLedger(current: current, retained: retained, retainedDir: retainedDir);
  Map<String, Object?> artifacts(Map<String, Object?> l) => (l['artifacts'] as Map).cast<String, Object?>();
  Matcher rejected(String part) => throwsA(isA<StateError>().having((e) => e.message, 'message', contains(part)));

  test('only the two helper entries change; the server, Monitor and ledger header survive untouched', () {
    final c = build();
    final a = artifacts(c);
    final before = artifacts(current);
    expect(a['bridge_server'], before['bridge_server'], reason: 'the actual installed server entry is kept, not the retained old one');
    expect(a['monitor_bundle'], before['monitor_bundle']);
    expect(a['bridge_test'], artifacts(retained)['bridge_test']);
    expect(a['chatgpt_handoff'], artifacts(retained)['chatgpt_handoff']);
    expect(a.keys, before.keys);
    expect(c['schema_version'], current['schema_version']);
    expect(c['canonical_source'], current['canonical_source']);
    expect(jsonEncode(current), contains('new-test'), reason: 'the input ledger was not mutated');
  });

  test('replaced entries are the retained original provenance verbatim, with no restoration metadata mixed in', () {
    final e = artifacts(build())['bridge_test'] as Map;
    expect(e.keys.toSet(), {'path', 'sha256', 'recorded_at', 'source'});
    expect((e['source'] as Map)['source_tree_sha256'], 'treeOld');
  });

  test('the candidate text is deterministic', () {
    expect(encodeLedger(build()), encodeLedger(build()));
  });

  test('retained bytes that do not match the provenance hash are rejected', () {
    File('${retainedDir.path}/bridge_test').writeAsStringSync('tampered');
    expect(build, rejected('do not match its provenance'));
  });

  test('a retained entry bound to another installed path is rejected', () {
    (artifacts(retained)['bridge_test'] as Map)['path'] = '/elsewhere/bridge_test';
    expect(build, rejected('is not the installed path'));
  });

  test('incomplete retained provenance is rejected', () {
    ((artifacts(retained)['chatgpt_handoff'] as Map)['source'] as Map).remove('source_tree_sha256');
    expect(build, rejected('lacks source.source_tree_sha256'));
    ((artifacts(retained)['chatgpt_handoff'] as Map)).remove('source');
    expect(build, rejected('lacks source'));
    (artifacts(retained)['bridge_test'] as Map).remove('recorded_at');
    expect(build, rejected('lacks recorded_at'));
  });

  test('a retained ledger without the entry is rejected', () {
    artifacts(retained).remove('bridge_test');
    expect(build, rejected('Retained ledger has no bridge_test'));
  });

  test('a current ledger without the entry is rejected', () {
    artifacts(current).remove('chatgpt_handoff');
    expect(build, rejected('Current ledger has no'));
  });

  test('a different canonical source is rejected', () {
    retained['canonical_source'] = '/other';
    expect(build, rejected('canonical_source'));
  });

  test('a missing retained artifact file is rejected', () {
    File('${retainedDir.path}/chatgpt_handoff').deleteSync();
    expect(build, rejected('No retained artifact'));
  });

  test('the command writes only the candidate and refuses the current ledger path', () async {
    final currentFile = File('${tmp.path}/current.json')..writeAsStringSync(encodeLedger(current));
    final retainedFile = File('${tmp.path}/retained.json')..writeAsStringSync(encodeLedger(retained));
    final before = sha256OfFile(currentFile);
    final args = ['run', 'tool/ledger_candidate.dart', '--current', currentFile.path, '--retained', retainedFile.path, '--retained-dir', retainedDir.path];
    final refused = await Process.run('dart', [...args, '--out', currentFile.path]);
    expect(refused.exitCode, 1);
    expect('${refused.stderr}', contains('Refusing to write the installed ledger'));
    expect(sha256OfFile(currentFile), before);
    final ok = await Process.run('dart', [...args, '--out', '${tmp.path}/candidate.json']);
    expect(ok.exitCode, 0, reason: '${ok.stderr}');
    expect('${ok.stdout}', contains('byte-identical: true'));
    expect(sha256OfFile(currentFile), before, reason: 'the current ledger is only read');
    final candidate = jsonDecode(File('${tmp.path}/candidate.json').readAsStringSync()) as Map;
    expect((candidate['artifacts'] as Map)['bridge_server'], artifacts(current)['bridge_server']);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
