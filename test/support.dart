import 'dart:io';

import 'package:ai_bridge/bridge.dart';

/// A throwaway git project plus bridge state directory.
class TestProject {
  TestProject._(this.root, this.projectDir, this.stateDir);

  final Directory root;
  final String projectDir;
  final String stateDir;

  static TestProject create({String status = defaultStatus}) {
    final root = Directory.systemTemp.createTempSync('bridge-test-');
    final real = root.resolveSymbolicLinksSync();
    final project = '$real/project';
    Directory(project).createSync();
    File('$project/STATUS.md').writeAsStringSync(status);
    File('$project/AGENTS.md').writeAsStringSync(
      '# AGENTS\n\n## Testing\nRun dart test.\n\n## Status Tracking\nKeep STATUS.md short.\n',
    );
    File('$project/lib.txt').writeAsStringSync('original\n');
    _git(project, ['init', '-q', '-b', 'main']);
    _git(project, ['add', '.']);
    _git(project, ['commit', '-qm', 'init']);
    return TestProject._(root, project, '$real/state');
  }

  BridgeConfig config({
    String executable = 'claude',
    List<List<String>> verify = const [],
    AuthMode auth = AuthMode.oauth,
  }) => BridgeConfig.fromJson({
    'port': 0,
    'state_dir': stateDir,
    'auth': {
      'mode': auth.name,
      if (auth == AuthMode.none)
        'i_understand_no_auth_is_only_for_secure_mcp_tunnel': true,
      'allowed_redirect_prefixes': [
        'https://chatgpt.com/connector_platform_oauth_redirect',
      ],
    },
    'claude': {'executable': executable},
    'projects': [
      {
        'id': 'demo',
        'name': 'Demo Project',
        'path': projectDir,
        'instruction_files': ['AGENTS.md'],
        'testing_notes': 'Run dart test.',
        'verify_commands': verify,
      },
    ],
  });

  void dispose() => root.deleteSync(recursive: true);

  static void _git(String dir, List<String> args) {
    final r = Process.runSync('git', [
      '-c',
      'user.email=test@example.com',
      '-c',
      'user.name=Test',
      ...args,
    ], workingDirectory: dir);
    if (r.exitCode != 0) throw StateError('git $args failed: ${r.stderr}');
  }

  void git(List<String> args) => _git(projectDir, args);
}

const defaultStatus = '''# STATUS

- **Feature X — 2026-10-21; ENGINEERING COMPLETE; one finding remains.**

  **Headline.**
  - Everything shipped.

  **Tests.**
  - dart test: 12 passed.

  **Exact remaining human and production authorizations.**
  - Approve the release.
''';

/// Path to the fake `claude` used by execution tests.
String get fakeClaudePath =>
    '${Directory.current.path}/test/fixtures/fake_claude.sh';


String? _monitorWebRoot;

/// A stand-in Flutter Monitor build (`monitor_flutter` with an index page and a script) in a private temp
/// directory, for tests that exercise `/monitor` routes and the API rather than the real web app. Tests that drive the
/// real app in a browser use [builtMonitorWebRoot].
String get monitorWebRoot => _monitorWebRoot ??= () {
  final root = Directory('${Directory.systemTemp.createTempSync('bridge-monitor-').path}/monitor_flutter')
    ..createSync();
  File('${root.path}/index.html').writeAsStringSync(
    '<!DOCTYPE html><html><head><base href="/monitor/"><title>AI Bridge Monitor</title></head>'
    '<body><script src="flutter_bootstrap.js" async></script></body></html>',
  );
  File('${root.path}/flutter_bootstrap.js').writeAsStringSync('// stand-in Flutter bootstrap');
  File('${root.path}/main.dart.js').writeAsStringSync('// stand-in Flutter app');
  return root.path;
}();

/// The HTML Monitor (`web/monitor`), served at `/monitor/html/`.
String get htmlMonitorRoot => '${Directory.current.path}/web/monitor';

/// The real Flutter Monitor build (`web/monitor_flutter`, made by `dart run tool/build_monitor.dart`), or null when it
/// has not been built. Browser tests skip without it.
String? get builtMonitorWebRoot {
  final root = '${Directory.current.path}/web/monitor_flutter';
  return File('$root/index.html').existsSync() ? root : null;
}
