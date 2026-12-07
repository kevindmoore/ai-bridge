// One build of the private launcher copy happens in setUpAll (about a minute or two).
@Timeout(Duration(minutes: 15))
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

/// The ./bridge launcher against an isolated config (BRIDGE_CONFIG): help,
/// unknown commands, every command from the original launcher, and the
/// conversation URL. Nothing here starts, stops or redirects the live bridge.
///
/// The launcher builds into `<its own directory>/build` whenever a source is newer than the binary, so running the checkout's own
/// `./bridge` would rewrite the installed binaries and `build/artifacts.json`. These tests therefore run a PRIVATE COPY of the
/// launcher and its sources in a temporary directory that is its own canonical checkout (marker, git repository, placeholder
/// launcher helpers): every compile, ledger and provenance write lands there. The installed files of the primary checkout are
/// hashed before and after, and any change fails the run.
void main() {
  late Directory tmp;
  late File config;
  late Directory isolated;
  late String isolatedRoot;
  late Map<String, String> installedBefore;
  const a = 'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15';
  const b = 'https://chatgpt.com/c/6add3bd0-9dd0-83e9-b8ef-28f7d8c61547';

  /// Every child gets a private HOME (never the real one, so nothing can resolve ~/Library/LaunchAgents or the installed state
  /// directory); the pub cache stays the real one so the build can resolve packages.
  Map<String, String> childEnv(String configPath) {
    final realHome = Platform.environment['HOME'] ?? '';
    final home = '$isolatedRoot/home';
    Directory(home).createSync(recursive: true);
    return {
      'BRIDGE_CONFIG': configPath,
      'HOME': home,
      'PUB_CACHE': Platform.environment['PUB_CACHE'] ?? '$realHome/.pub-cache',
    };
  }

  /// Hashes of the primary checkout's installed artifacts and ledger (absent files are recorded as such).
  Map<String, String> installedState() => {
    for (final f in const [
      'build/bridge_server',
      'build/bridge_test',
      'build/chatgpt_handoff',
      'build/artifacts.json',
    ])
      f: File(f).existsSync() ? sha256.convert(File(f).readAsBytesSync()).toString() : 'absent',
  };

  setUpAll(() async {
    installedBefore = installedState();
    final primary = Directory.current.resolveSymbolicLinksSync();
    isolated = Directory.systemTemp.createTempSync('bridge-cli-root-');
    isolatedRoot = isolated.resolveSymbolicLinksSync();
    expect(isolatedRoot, isNot(primary), reason: 'never the primary checkout');
    expect(isolatedRoot, startsWith(Directory.systemTemp.resolveSymbolicLinksSync()));
    void copy(String from, String to) {
      final r = Process.runSync('cp', ['-R', from, to]);
      if (r.exitCode != 0) throw StateError('copy $from: ${r.stderr}');
    }

    copy('bridge', '$isolatedRoot/bridge');
    copy('bin', '$isolatedRoot/bin');
    copy('lib', '$isolatedRoot/lib');
    copy('pubspec.yaml', '$isolatedRoot/pubspec.yaml');
    copy('pubspec.lock', '$isolatedRoot/pubspec.lock');
    Directory('$isolatedRoot/tool').createSync();
    copy('tool/deploy_provenance.dart', '$isolatedRoot/tool/deploy_provenance.dart');
    Process.runSync('chmod', ['+x', '$isolatedRoot/bridge']);
    // The copy is its own canonical checkout; its provenance needs a git history.
    File('$isolatedRoot/.bridge-canonical-checkout').writeAsStringSync('$isolatedRoot\n');
    for (final args in [
      ['init', '-q'],
      ['add', '-A'],
      ['-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'isolated copy'],
    ]) {
      Process.runSync('git', args, workingDirectory: isolatedRoot);
    }
    // The macOS helper programs are not under test; placeholders keep the launcher from compiling Swift (no Swift sources are copied).
    Directory('$isolatedRoot/build').createSync();
    for (final helper in const ['bridge_launcher', 'bridge_launcher_server', 'ax_helper']) {
      File('$isolatedRoot/build/$helper').writeAsStringSync('#!/bin/sh\nexit 0\n');
      Process.runSync('chmod', ['+x', '$isolatedRoot/build/$helper']);
    }
    // One build of the private copy; every later call reuses it.
    final built = await Process.run(
      '$isolatedRoot/bridge',
      ['help'],
      workingDirectory: isolatedRoot,
      environment: childEnv('$isolatedRoot/none.json'),
    );
    if (built.exitCode != 0) throw StateError('isolated build failed: ${built.stderr}');
    expect(File('$isolatedRoot/build/bridge_server').existsSync(), isTrue);
  });

  tearDownAll(() {
    isolated.deleteSync(recursive: true);
    expect(installedState(), installedBefore, reason: 'these tests must never change the installed artifacts or their ledger');
  });

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('bridge-cli-');
    config = File('${tmp.path}/bridge.json')
      ..writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          'port': 8787,
          'state_dir': '${tmp.path}/state',
          'projects': [
            {'id': 'demo', 'name': 'Demo', 'path': tmp.path},
          ],
          'relay': {'mode': 'ssh_vps', 'kept': true},
          'chatgpt_handoff': {'conversation_url': a, 'cloud_check_minutes': 60},
        }),
      );
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<ProcessResult> bridge(List<String> args) => Process.run(
    '$isolatedRoot/bridge',
    args,
    workingDirectory: isolatedRoot,
    environment: childEnv(config.path),
  );

  test('help, --help and -h print the whole interface and exit 0', () async {
    for (final h in ['help', '--help', '-h']) {
      final r = await bridge([h]);
      expect(r.exitCode, 0, reason: h);
      final out = '${r.stdout}';
      for (final s in [
        './bridge url',
        './bridge chatgpt-handoff <command>',
        '  up ',
        '  restart ',
        '  status ',
        '  doctor ',
        '  logs ',
        '  monitor ',
        '  autonomy ',
        '  reconcile <event_id>',
        '  task-instruction',
        '  calls ',
      ]) {
        expect(out, contains(s), reason: '$h: $s');
      }
    }
    expect((await bridge([])).exitCode, 64, reason: 'no command');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('unknown commands are clear errors with exit 64', () async {
    final r = await bridge(['no-such-command']);
    expect(r.exitCode, 64);
    expect('${r.stderr}', contains('Unknown command "no-such-command"'));
    final h = await bridge(['chatgpt-handoff', 'no-such']);
    expect(h.exitCode, 64);
    expect('${h.stderr}', contains('Unknown chatgpt-handoff command'));
    final ok = await bridge(['chatgpt-handoff', '--help']);
    expect(ok.exitCode, 0);
    expect('${ok.stdout}', contains('reconcile <event_id> sent|not-sent'));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('every command of the original launcher is still dispatched and '
      'documented', () {
    const original = [
      'up',
      'down',
      'doctor',
      'logs',
      'tunnel',
      'relay',
      'stop',
      'status',
      'set-passphrase',
      'issue-token',
      'check',
      'revoke-all',
      'submit',
      'result',
      'monitor',
      'verify-auth',
      'review',
      'handoff',
      'batch',
      'automation',
      'autonomy',
      'github',
      'notify-test',
    ];
    // The original launcher's commands: the index launcher is now a thin wrapper around the compiled server (commit 3cd1059); every command is
    // dispatched and documented by bin/bridge_server.dart, checked below, so the staged text is not a source of truth.
    final server = File('bin/bridge_server.dart').readAsStringSync();
    final usage = server.substring(0, server.indexOf("''';", 20));
    for (final c in original) {
      expect(server, contains("case '$c'"), reason: 'dispatched: $c');
      expect(usage, contains('\n  $c '), reason: 'documented: $c');
    }
    final launcher = File('bridge').readAsStringSync();
    for (final c in [
      'start)',
      'restart)',
      'run)',
      'chatgpt-handoff)',
      'url)',
    ]) {
      expect(launcher, contains(c));
    }
  });

  test('url: show, set (persisted, other settings kept), refuse an invalid '
      'link without changing anything', () async {
    expect('${(await bridge(['url'])).stdout}'.trim(), a);
    final set = await bridge(['url', b]);
    expect(set.exitCode, 0, reason: '${set.stderr}');
    expect('${set.stdout}', contains('Old: $a'));
    expect('${set.stdout}', contains('New: $b'));
    final j = jsonDecode(config.readAsStringSync()) as Map;
    expect((j['chatgpt_handoff'] as Map)['conversation_url'], b);
    expect((j['chatgpt_handoff'] as Map)['cloud_check_minutes'], 60);
    expect(j['relay'], {'mode': 'ssh_vps', 'kept': true});
    expect('${(await bridge(['chatgpt-handoff', 'url'])).stdout}'.trim(), b);
    final before = config.readAsStringSync();
    final bad = await bridge(['url', 'https://chatgpt.com/g/x/c/nope']);
    expect(bad.exitCode, 64);
    expect('${bad.stderr}', contains('not changed'));
    expect(config.readAsStringSync(), before, reason: 'no silent fallback');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
