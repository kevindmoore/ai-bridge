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


String? _legacyMonitorWebRoot;

/// The frozen HTML Monitor's static files with the HTML frontend selected, in a private copy. The live
/// `web/monitor/frontend-selection.json` (ignored, local) selects the Flutter Monitor, so tests of the HTML dashboard must
/// not read it: they would be served the Flutter page and time out waiting for elements that page does not have.
String get legacyMonitorWebRoot => _legacyMonitorWebRoot ??= () {
  final src = Directory('${Directory.current.path}/web/monitor');
  final root = Directory('${Directory.systemTemp.createTempSync('bridge-legacy-monitor-').path}/monitor')..createSync();
  for (final f in src.listSync()) {
    if (f is File && !f.path.endsWith('frontend-selection.json')) f.copySync('${root.path}/${f.uri.pathSegments.last}');
  }
  File('${root.path}/frontend-selection.json').writeAsStringSync('{"frontend":"html"}');
  return root.path;
}();
