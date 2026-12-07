import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/claude/subscription.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  group('subscription-only policy', () {
    test(
      'API credentials in the bridge environment never reach Claude Code',
      () async {
        final r = await Process.run(
          Platform.resolvedExecutable,
          ['run', 'test/support_child_env.dart'],
          environment: {
            'ANTHROPIC_API_KEY': 'sk-ant-api03-fakefakefakefakefake',
            'ANTHROPIC_AUTH_TOKEN': 'fake-token',
            'ANTHROPIC_BASE_URL': 'https://proxy.example',
            'ANTHROPIC_CUSTOM_HEADERS': 'x: y',
            'CLAUDE_CODE_USE_BEDROCK': '1',
            'CLAUDE_CODE_USE_VERTEX': '1',
            'AWS_BEARER_TOKEN_BEDROCK': 'fake',
            'ANTHROPIC_NEW_FUTURE_OVERRIDE': 'x',
            'CLAUDE_CODE_OAUTH_TOKEN': 'subscription-token-is-allowed',
          },
        );
        expect(r.exitCode, 0, reason: '${r.stderr}');
        final keys =
            (jsonDecode((r.stdout as String).trim().split('\n').last) as List)
                .cast<String>();
        for (final k in keys) {
          expect(isBlockedEnvVar(k), isFalse, reason: '$k leaked');
        }
        expect(keys, isNot(contains('ANTHROPIC_API_KEY')));
        expect(keys, isNot(contains('ANTHROPIC_BASE_URL')));
        expect(
          keys,
          contains('CLAUDE_CODE_OAUTH_TOKEN'),
          reason: 'subscription token kept',
        );
      },
    );

    test(
      'only a claude.ai subscription with no API key source is accepted',
      () {
        AuthVerification v(Map<String, Object?> m) =>
            AuthVerification.fromStatus(m);
        const good = {
          'loggedIn': true,
          'authMethod': 'claude.ai',
          'apiProvider': 'firstParty',
          'subscriptionType': 'max',
        };
        expect(v(good).ok, isTrue);
        expect(v({...good, 'apiKeySource': 'none'}).ok, isTrue);
        expect(v({...good, 'apiKeySource': 'ANTHROPIC_API_KEY'}).ok, isFalse);
        expect(v({...good, 'apiKeySource': 'apiKeyHelper'}).ok, isFalse);
        expect(v({...good, 'authMethod': 'console'}).ok, isFalse);
        expect(v({...good, 'apiProvider': 'bedrock'}).ok, isFalse);
        expect(v({...good, 'subscriptionType': null}).ok, isFalse);
        expect(v({'loggedIn': false}).ok, isFalse);
        expect(v(const {}).ok, isFalse);
        expect(initApiKeySourceAllowed(null), isTrue);
        expect(initApiKeySourceAllowed('none'), isTrue);
        expect(initApiKeySourceAllowed('ANTHROPIC_API_KEY'), isFalse);
      },
    );

    late TestProject tp;
    late ExecutionManager manager;
    setUp(() async {
      tp = TestProject.create();
      manager = ExecutionManager(
        tp.config(executable: fakeClaudePath),
        pollInterval: const Duration(milliseconds: 100),
      );
      await manager.init();
    });
    tearDown(() async {
      await manager.stopAll();
      manager.dispose();
      tp.dispose();
    });

    test(
      'a launch is refused before anything runs when auth is API-based',
      () async {
        File('${tp.projectDir}/.fake_auth_api').writeAsStringSync('');
        final tools = BridgeTools(manager.config, manager);
        await expectLater(
          tools.call('run_claude_task', {
            'assignment': 'Do some work here. MODE=edit please',
          }),
          throwsA(
            isA<ToolError>().having(
              (e) => e.message,
              'message',
              contains('Refused'),
            ),
          ),
        );
        expect(manager.recent('demo'), isEmpty, reason: 'no execution created');
        // Direct manager launches are blocked too (defence in depth).
        final e = manager.start('demo', 'Direct launch attempt. MODE=edit now');
        await manager.waitFor(e.id, const Duration(seconds: 20));
        expect(e.state, ExecutionState.failed);
        expect(e.error, contains('subscription-only policy'));
        expect(
          File('${tp.root.path}/fake_args_${e.id}.txt').existsSync(),
          isFalse,
          reason: 'Claude Code was never launched',
        );
        expect((e.auth!)['ok'], isFalse);
      },
    );

    test('logged-out or unverifiable auth fails closed', () async {
      File('${tp.projectDir}/.fake_auth_logged_out').writeAsStringSync('');
      expect((await manager.preflight('demo')).ok, isFalse);
      final broken = ExecutionManager(tp.config(executable: '/usr/bin/false'));
      await broken.init();
      final v = await broken.preflight('demo');
      expect(v.ok, isFalse);
      broken.dispose();
    });

    test('a run that reports an API key at start is stopped', () async {
      final e = manager.start('demo', 'Runtime guard check. MODE=apiinit');
      await manager.waitFor(e.id, const Duration(seconds: 20));
      expect(e.state, ExecutionState.failed);
      expect(e.error, contains('subscription-only policy'));
      expect(e.auth!['init_api_key_source'], 'ANTHROPIC_API_KEY');
    });

    test(
      'normal runs record the verified subscription and leak no API variables',
      () async {
        final e = manager.start('demo', 'Normal run. MODE=edit please now');
        await manager.waitFor(e.id, const Duration(seconds: 20));
        expect(e.state, ExecutionState.completed, reason: e.error);
        expect(e.auth!['ok'], isTrue);
        expect(e.auth!['method'], 'claude.ai');
        expect(e.auth!['subscription'], 'max');
        final leaked = File(
          '${tp.root.path}/fake_env_${e.id}.txt',
        ).readAsStringSync().trim();
        expect(
          leaked,
          isEmpty,
          reason: 'API variables reached Claude Code: $leaked',
        );
      },
    );
  });
}
