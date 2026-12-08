import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

/// Claude Code's sandbox may read git's own config (so `git status` works)
/// but never git's plaintext credential stores. Every case runs in a
/// temporary HOME.
void main() {
  late Directory root;
  late String home;

  setUp(() {
    // Resolved, so a file's path and its resolved path are the same string
    // unless a symlink is involved on purpose.
    root = Directory.systemTemp.createTempSync('git-sandbox-');
    home = '${root.resolveSymbolicLinksSync()}/home';
    Directory('$home/.config/git').createSync(recursive: true);
  });
  tearDown(() => root.deleteSync(recursive: true));

  File write(String path, [String content = '']) =>
      File(path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(content);

  /// True when [grant] is [path] itself or one of its ancestor directories.
  bool covers(String grant, String path) =>
      grant == path || path.startsWith('$grant/');

  test('only the config files git needs are readable; the credential stores '
      'and the ~/.config/git directory never are', () {
    write('$home/.gitconfig', '[user]\n  name = Fixture\n');
    write('$home/.config/git/config');
    write('$home/.config/git/ignore', '*.swp\n');
    write('$home/.config/git/attributes', '*.png binary\n');
    final storeA = write('$home/.git-credentials', 'https://u:token@h\n').path;
    final storeB = write('$home/.config/git/credentials', 'https://u:t@h\n').path;

    final read = gitConfigReadPaths(home: home, xdgConfigHome: '');
    expect(read, unorderedEquals([
      '$home/.gitconfig',
      '$home/.config/git/config',
      '$home/.config/git/ignore',
      '$home/.config/git/attributes',
    ]));
    for (final grant in read) {
      expect(FileSystemEntity.isFileSync(grant), isTrue, reason: grant);
      for (final store in [storeA, storeB]) {
        expect(covers(grant, store), isFalse, reason: '$grant covers $store');
      }
    }
    expect(
      gitCredentialPaths(home: home, xdgConfigHome: ''),
      containsAll([storeA, storeB]),
    );
  });

  test('a file that does not exist is not granted', () {
    write('$home/.config/git/ignore');
    expect(gitConfigReadPaths(home: home, xdgConfigHome: ''), [
      '$home/.config/git/ignore',
    ]);
    // Nothing exists: nothing is granted, the stores are still denied.
    final bare = '${root.resolveSymbolicLinksSync()}/bare';
    Directory(bare).createSync();
    expect(gitConfigReadPaths(home: bare, xdgConfigHome: ''), isEmpty);
    expect(gitCredentialPaths(home: bare, xdgConfigHome: ''), [
      '$bare/.git-credentials',
      '$bare/.config/git/credentials',
    ]);
  });

  test('a symlinked .gitconfig is granted with its resolved target; a '
      'dangling link or a link to a credential store is not', () {
    final target = write('$home/dotfiles/gitconfig', '[core]\n').path;
    Link('$home/.gitconfig').createSync(target);
    expect(gitConfigReadPaths(home: home, xdgConfigHome: ''), [
      '$home/.gitconfig',
      target,
    ]);

    File(target).deleteSync();
    expect(gitConfigReadPaths(home: home, xdgConfigHome: ''), isEmpty);

    final store = write('$home/.git-credentials', 'https://u:token@h\n').path;
    Link('$home/.gitconfig')
      ..deleteSync()
      ..createSync(store);
    expect(gitConfigReadPaths(home: home, xdgConfigHome: ''), isEmpty);
  });

  test('a symlinked ~/.config: the store is denied under both paths', () {
    final real = '${root.resolveSymbolicLinksSync()}/dotfiles-config';
    Directory('$home/.config').deleteSync(recursive: true);
    write('$real/git/config');
    write('$real/git/credentials', 'https://u:t@h\n');
    Link('$home/.config').createSync(real);

    expect(gitConfigReadPaths(home: home, xdgConfigHome: ''), [
      '$home/.config/git/config',
      '$real/git/config',
    ]);
    expect(
      gitCredentialPaths(home: home, xdgConfigHome: ''),
      containsAll(['$home/.config/git/credentials', '$real/git/credentials']),
    );
  });

  test(r'$XDG_CONFIG_HOME/git: its config is readable, its credentials are '
      'denied', () {
    final xdg = '${root.resolveSymbolicLinksSync()}/xdg';
    write('$xdg/git/config');
    final store = write('$xdg/git/credentials', 'https://u:t@h\n').path;
    expect(gitConfigReadPaths(home: home, xdgConfigHome: xdg), [
      '$xdg/git/config',
    ]);
    expect(gitCredentialPaths(home: home, xdgConfigHome: xdg), contains(store));
  });

  group('the settings buildClaudeArgs passes to Claude Code', () {
    late String project;
    late String models;

    setUp(() {
      final base = root.resolveSymbolicLinksSync();
      project = '$base/project';
      models = '$base/models';
      Directory(project).createSync();
      Directory(models).createSync();
    });

    /// The `--settings` JSON (or the config error) from a separate process
    /// whose HOME is the temporary one.
    Future<Map<String, Object?>> settingsWith(List<String> readPaths) async {
      final config = write(
        '${root.path}/bridge.json',
        jsonEncode({
          'state_dir': '${root.path}/state',
          'claude': {'filesystem_read_paths': readPaths},
          'projects': [
            {'id': 'demo', 'path': project},
          ],
        }),
      );
      final out = '${root.path}/settings.json';
      final r = await Process.run(
        Platform.resolvedExecutable,
        ['test/fixtures/claude_settings.dart', config.path, 'demo', out],
        environment: {'HOME': home, 'XDG_CONFIG_HOME': ''},
      );
      expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
      return (jsonDecode(File(out).readAsStringSync()) as Map)
          .cast<String, Object?>();
    }

    test('git config is read-only; the credential stores are denied to the '
        'sandbox and to the Read tool, and no grant covers them', () async {
      final target = write('$home/dotfiles/gitconfig').path;
      Link('$home/.gitconfig').createSync(target);
      write('$home/.config/git/ignore');
      final stores = [
        write('$home/.git-credentials', 'https://u:token@h\n').path,
        write('$home/.config/git/credentials', 'https://u:t@h\n').path,
      ];

      final settings = await settingsWith([models]);
      final fs =
          ((settings['sandbox'] as Map)['filesystem'] as Map)
              .cast<String, Object?>();
      final gitConfig = [
        '$home/.gitconfig',
        target,
        '$home/.config/git/ignore',
      ];
      expect(fs['allowRead'], [project, models, ...gitConfig]);
      expect(fs['denyWrite'], [models, ...gitConfig]);
      expect(fs['denyRead'], containsAll(['~/', ...stores]));
      for (final grant in fs['allowRead'] as List) {
        for (final store in stores) {
          expect(covers('$grant', store), isFalse, reason: '$grant / $store');
        }
      }
      final deny = (settings['permissions'] as Map)['deny'] as List;
      for (final store in stores) {
        expect(deny, contains('Read(/$store)'));
      }
    });

    test('a filesystem_read_paths grant covering a credential store is '
        'refused', () async {
      write('$home/.config/git/credentials', 'https://u:t@h\n');
      for (final grant in ['$home/.config', '$home/.config/git']) {
        final settings = await settingsWith([grant]);
        expect(
          settings['config_error'],
          contains('cannot grant a directory holding git credentials'),
          reason: grant,
        );
      }
    });

    test('trailing slashes, relative XDG_CONFIG_HOME and symlinked HOME are '
        'normalized safely', () {
      // Relative XDG_CONFIG_HOME is ignored per XDG Base Directory Spec.
      final withRelativeXdg = gitCredentialPaths(
        home: '$home/',
        xdgConfigHome: 'relative/config',
      );
      expect(withRelativeXdg, contains('$home/.git-credentials'));
      expect(withRelativeXdg, contains('$home/.config/git/credentials'));
      expect(withRelativeXdg.any((p) => p.contains('relative/config')), isFalse);
      expect(withRelativeXdg.any((p) => p.contains('//')), isFalse);

      // A symlinked HOME still records the resolved credential path even before ~/.config/git exists.
      final linkHome = '${root.path}/home-link';
      Link(linkHome).createSync(home);
      final viaLink = gitCredentialPaths(home: '$linkHome/', xdgConfigHome: '');
      expect(viaLink, contains('$home/.config/git/credentials'));
      expect(viaLink, contains('$home/.git-credentials'));
    });
  });
}
