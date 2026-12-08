import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/claude/command.dart';
import 'package:ai_bridge/src/claude/transcript.dart';
import 'package:ai_bridge/src/projects/status.dart';
import 'package:ai_bridge/src/security/paths.dart';
import 'package:ai_bridge/src/security/redact.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late TestProject tp;
  setUp(() => tp = TestProject.create());
  tearDown(() => tp.dispose());

  Map<String, dynamic> base() => {
    'state_dir': tp.stateDir,
    'projects': [
      {'id': 'demo', 'path': tp.projectDir},
    ],
  };

  group('config', () {
    test('defaults to auto permission mode with deny list', () {
      final c = BridgeConfig.fromJson(base());
      final p = c.project('demo')!;
      expect(p.claude.permissionMode, 'auto');
      expect(p.claude.disallowedTools, contains('Bash(git push *)'));
      expect(c.authMode, AuthMode.oauth);
    });

    test(
      'explicit filesystem scope keeps extra paths read-only and fails closed',
      () {
        final extra = Directory('${tp.root.resolveSymbolicLinksSync()}/models')
          ..createSync();
        final config = base()
          ..['claude'] = {
            'filesystem_read_paths': [extra.path],
          };
        final project = BridgeConfig.fromJson(config).project('demo')!;
        final args = buildClaudeArgs(project, executionId: 'fixture');
        final settings =
            jsonDecode(args[args.indexOf('--settings') + 1]) as Map;
        expect(args, containsAllInOrder(['--add-dir', extra.path]));
        final permissions = settings['permissions'] as Map;
        expect(permissions['blockReadsOutsideWorkingDirectories'], true);
        expect(permissions['deny'], contains('Edit(/${extra.path}/**)'));
        final sandbox = settings['sandbox'] as Map;
        expect(sandbox['enabled'], true);
        expect(sandbox['failIfUnavailable'], true);
        expect(sandbox['allowUnsandboxedCommands'], false);
        // Git's own config is readable (git status needs it), never writable.
        expect((sandbox['filesystem'] as Map)['allowRead'], [
          tp.projectDir,
          extra.path,
          ...gitConfigReadPaths(),
        ]);
        expect((sandbox['filesystem'] as Map)['denyWrite'], [
          extra.path,
          ...gitConfigReadPaths(),
        ]);
        for (final path in [
          '/',
          Platform.environment['HOME']!,
          '${extra.path}/../models',
          '/missing-fixture-path',
        ]) {
          expect(
            () => ClaudeSettings.fromJson({
              'filesystem_read_paths': [path],
            }),
            throwsA(isA<ConfigException>()),
            reason: path,
          );
        }
        final alias = Link('${tp.root.resolveSymbolicLinksSync()}/home-alias')
          ..createSync(Platform.environment['HOME']!);
        expect(
          () => ClaudeSettings.fromJson({
            'filesystem_read_paths': [alias.path],
          }),
          throwsA(isA<ConfigException>()),
        );
      },
    );

    test(
      'legacy config retains installed sandbox policy but denies personal reads',
      () {
        final args = buildClaudeArgs(
          BridgeConfig.fromJson(base()).project('demo')!,
          executionId: 'fixture',
        );
        final settings =
            jsonDecode(args[args.indexOf('--settings') + 1]) as Map;
        expect(settings.containsKey('sandbox'), false);
        expect(
          (settings['permissions'] as Map)['deny'],
          contains('Read(/${Platform.environment['HOME']}/Pictures/**)'),
        );
      },
    );

    test('refuses bypassPermissions', () {
      expect(
        () => BridgeConfig.fromJson(
          base()..['claude'] = {'permission_mode': 'bypassPermissions'},
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('refuses non-loopback bind address', () {
      expect(
        () => BridgeConfig.fromJson(base()..['host'] = '0.0.0.0'),
        throwsA(isA<ConfigException>()),
      );
    });

    test('auth none requires explicit tunnel acknowledgement', () {
      expect(
        () => BridgeConfig.fromJson(base()..['auth'] = {'mode': 'none'}),
        throwsA(isA<ConfigException>()),
      );
    });

    test('rejects home directory and escaping instruction paths', () {
      expect(
        () => BridgeConfig.fromJson(
          base()
            ..['projects'] = [
              {'id': 'home', 'path': Platform.environment['HOME']},
            ],
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(
        () => BridgeConfig.fromJson(
          base()
            ..['projects'] = [
              {
                'id': 'demo',
                'path': tp.projectDir,
                'instruction_files': ['../secret.md'],
              },
            ],
        ),
        throwsA(isA<ConfigException>()),
      );
    });

    test('public_url must be https and loses a trailing /mcp', () {
      final c = BridgeConfig.fromJson(
        base()..['public_url'] = 'https://x.example/mcp',
      );
      expect(c.publicUrl, 'https://x.example');
      expect(
        () =>
            BridgeConfig.fromJson(base()..['public_url'] = 'http://x.example'),
        throwsA(isA<ConfigException>()),
      );
    });
  });

  group('paths', () {
    test('rejects traversal, absolute paths and secrets', () {
      expect(
        () => resolveInside(tp.projectDir, '../x'),
        throwsA(isA<PathDeniedException>()),
      );
      expect(
        () => resolveInside(tp.projectDir, '/etc/passwd'),
        throwsA(isA<PathDeniedException>()),
      );
      for (final p in [
        '.env',
        'env/supabase.env',
        'keys/AuthKey.p8',
        'android/app/google-services.json',
        'service-account.json',
      ]) {
        expect(
          () => resolveInside(tp.projectDir, p),
          throwsA(isA<PathDeniedException>()),
          reason: p,
        );
      }
    });

    test('rejects innocently named aliases to project credentials', () {
      File('${tp.projectDir}/.env').writeAsStringSync('fixture-secret');
      File('${tp.projectDir}/AGENTS.md').deleteSync();
      Link('${tp.projectDir}/AGENTS.md').createSync('${tp.projectDir}/.env');
      expect(
        () => resolveInside(tp.projectDir, 'AGENTS.md'),
        throwsA(isA<PathDeniedException>()),
      );
      Directory('${tp.projectDir}/.ssh').createSync();
      File('${tp.projectDir}/.ssh/config').writeAsStringSync('fixture');
      Link('${tp.projectDir}/docs').createSync('${tp.projectDir}/.ssh');
      expect(
        () => resolveInside(tp.projectDir, 'docs/config'),
        throwsA(isA<PathDeniedException>()),
      );
    });

    test('rejects symlinks that leave the project', () {
      Link('${tp.projectDir}/escape.md').createSync('/etc/hosts');
      expect(
        () => resolveInside(tp.projectDir, 'escape.md'),
        throwsA(isA<PathDeniedException>()),
      );
      expect(
        resolveInside(tp.projectDir, 'STATUS.md'),
        '${tp.projectDir}/STATUS.md',
      );
    });
  });

  group('status', () {
    test('extracts headline and attention lines, full text', () {
      final p = BridgeConfig.fromJson(base()).project('demo')!;
      final d = describeStatus(StatusSnapshot.read(p));
      expect(d['latest_entry_headline'], startsWith('Feature X'));
      expect(d['complete'], isTrue);
      expect(d['text'], defaultStatus);
      expect(
        (d['attention_lines'] as List).join('\n'),
        contains('remaining human and production authorizations'),
      );
    });

    test('pages large files with an explicit notice', () {
      File('${tp.projectDir}/STATUS.md').writeAsStringSync('x' * 70000);
      final p = BridgeConfig.fromJson(base()).project('demo')!;
      final d = describeStatus(StatusSnapshot.read(p));
      expect(d['complete'], isFalse);
      expect(d['truncation_notice'], contains('offset=60000'));
      final rest = describeStatus(StatusSnapshot.read(p), offset: 60000);
      expect((rest['text'] as String).length, 10000);
    });
  });

  group('claude command', () {
    test('uses supported non-interactive flags, never bypass', () {
      final p = BridgeConfig.fromJson(base()).project('demo')!;
      final args = buildClaudeArgs(
        p,
        executionId: 'exec_1',
        resumeSessionId: 'abc',
      );
      expect(
        args,
        containsAllInOrder(['-p', '--output-format', 'stream-json']),
      );
      expect(args, containsAllInOrder(['--permission-mode', 'auto']));
      expect(args, containsAllInOrder(['--permission-prompts', 'none']));
      expect(args, containsAllInOrder(['--resume', 'abc']));
      expect(args.join(' '), isNot(contains('dangerously')));
      final settings = jsonDecode(args[args.indexOf('--settings') + 1]) as Map;
      expect(settings['permissions']['deny'], contains('Bash(git push *)'));
    });
  });

  group('transcript', () {
    test('summarises tool use, tests and result', () {
      final s = TranscriptSummary();
      for (final line in [
        '{"type":"system","subtype":"init","session_id":"s1","model":"m","permissionMode":"auto"}',
        '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"a","name":"Bash","input":{"command":"flutter test test/x_test.dart"}}]}}',
        '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"a","content":[{"type":"text","text":"Some tests failed."}],"is_error":true}]}}',
        '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"b","name":"Write","input":{"file_path":"/p/a.dart"}}]}}',
        'not json',
        '{"type":"result","subtype":"success","is_error":false,"result":"Done","session_id":"s1"}',
      ]) {
        s.addLine(line);
      }
      expect(s.sessionId, 's1');
      expect(s.testCommands.single.isError, isTrue);
      expect(s.testCommands.single.outputTail, 'Some tests failed.');
      expect(s.filesEdited, {'/p/a.dart'});
      expect(s.finalResponse, 'Done');
      expect(s.malformedLines, 1);
    });
  });

  group('oauth store', () {
    test('a running server sees tokens issued by another process', () {
      Directory(tp.stateDir).createSync(recursive: true);
      OAuthServer server() => OAuthServer(
        storePath: '${tp.stateDir}/oauth.json',
        passphrase: OwnerPassphrase('${tp.stateDir}/owner.json'),
        allowedRedirectPrefixes: const [],
      );
      final running = server();
      final token = server().issueLocalToken(const Duration(minutes: 5));
      expect(running.validateAccessToken(token), isNotNull);
      final stamp = File('${tp.stateDir}/oauth.json').lastModifiedSync();
      server().revokeAll();
      File('${tp.stateDir}/oauth.json').setLastModifiedSync(stamp);
      expect(running.validateAccessToken(token), isNull);
      final fresh = server().issueLocalToken(const Duration(minutes: 5));
      expect(running.validateAccessToken(fresh), isNotNull);
      File('${tp.stateDir}/oauth.json').deleteSync();
      expect(running.validateAccessToken(fresh), isNull);
    });
  });

  group('test command detection', () {
    test('matches real test runs only in command position', () {
      bool isTest(String c) => testCommandPattern.hasMatch(c);
      for (final c in [
        'dart test',
        'cd app && flutter test integration_test/x_test.dart',
        'FOO=1 dart analyze lib',
        'fvm flutter test --plain-name x',
        'python3 -m pytest -q',
        'timeout 600 dart test test/a_test.dart 2>&1 | tail',
      ]) {
        expect(isTest(c), isTrue, reason: c);
      }
      for (final c in [
        'cat lib/a.dart test/a_test.dart',
        'git add lib/greeting.dart test/greeting_test.dart',
        'ls -R lib test',
      ]) {
        expect(isTest(c), isFalse, reason: c);
      }
    });
  });

  group('redaction', () {
    test('removes bearer tokens and API keys', () {
      final out = redact(
        'Authorization: Bearer abcdefghijklmnop '
        'key sk-ant-api03-ABCDEFGHIJKLMNOP code=xyz123&state=1',
      );
      expect(out, isNot(contains('abcdefghijklmnop')));
      expect(out, isNot(contains('ABCDEFGHIJKLMNOP')));
      expect(out, isNot(contains('xyz123')));
    });
  });
}
