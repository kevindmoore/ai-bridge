import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'launchd_isolation.dart';

/// Pure fixture checks (no launchctl, no service, no compile) of the isolation guard used by the opt-in launchd tests.
void main() {
  late Directory tmp;
  setUp(() => tmp = Directory(Directory.systemTemp.createTempSync('bridge-iso-').resolveSymbolicLinksSync()));
  tearDown(() => tmp.deleteSync(recursive: true));

  Launchd launchdFor({String? home, String? state, String prefix = 'com.ai-bridge.test123', bool login = false}) => Launchd(
    stateDir: state ?? '${tmp.path}/state',
    settings: ServiceSettings.fromJson({'label_prefix': prefix, 'start_at_login': login}),
    root: tmp.path,
    configPath: '${tmp.path}/bridge.json',
    home: home ?? '${tmp.path}/home',
    launchctl: '/usr/bin/false',
  );

  void check(Launchd l, Map<String, String> env, {String realHome = '/nonexistent-real-home'}) =>
      assertServiceIsolation(tmp: tmp.path, launchd: l, childEnv: env, realHome: realHome);

  test('the child environment gets the private HOME the parent uses', () {
    final env = isolatedServiceEnv(tmp, {'CHATGPT_HANDOFF_TEST_OUTBOX': '${tmp.path}/o'});
    expect(env['HOME'], '${tmp.path}/home');
    expect(env.containsKey('BRIDGE_SERVICE'), isFalse);
    for (final login in [false, true]) {
      check(launchdFor(login: login), env);
    }
  });

  test('a child that inherits the real HOME is rejected', () {
    final env = {...Platform.environment}..remove('BRIDGE_SERVICE');
    expect(() => check(launchdFor(), env), throwsA(isA<StateError>().having((e) => '$e', 'message', contains('child HOME'))));
  });

  test('a parent home, state dir or alternate plist outside the root is rejected, with either login setting', () {
    final env = isolatedServiceEnv(tmp, {});
    for (final login in [false, true]) {
      expect(() => check(launchdFor(home: '/Users/someone', login: login), {...env, 'HOME': '/Users/someone'}), throwsStateError);
      expect(() => check(launchdFor(state: '/private/elsewhere/state', login: login), env), throwsStateError);
    }
    // A sibling directory whose name merely starts with the root's name is outside it.
    final sibling = '${tmp.path}x/home';
    expect(() => check(launchdFor(home: sibling), {...env, 'HOME': sibling}), throwsStateError);
  });

  test('labels that equal or resemble the installed ones are rejected', () {
    final env = isolatedServiceEnv(tmp, {});
    expect(() => check(launchdFor(prefix: installedLabelPrefix), env), throwsStateError);
    expect(() => check(launchdFor(prefix: 'com.ai-bridge.prod'), env), throwsStateError);
  });

  test('a label already installed in the real LaunchAgents is rejected', () {
    final real = Directory('${tmp.path}/realhome/Library/LaunchAgents')..createSync(recursive: true);
    final l = launchdFor();
    File('${real.path}/${l.label(serverService)}.plist').writeAsStringSync('x');
    expect(() => check(l, isolatedServiceEnv(tmp, {}), realHome: '${tmp.path}/realhome'), throwsStateError);
  });

  test('the service environment carries the private HOME', () {
    final l = launchdFor();
    for (final s in serviceNames) {
      expect(l.environment(s)['HOME'], '${tmp.path}/home');
    }
  });
}
