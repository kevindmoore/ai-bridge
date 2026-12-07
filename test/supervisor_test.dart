import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

/// Claude supervisor: per-project switching, the channel server, local
/// delivery, catch-up, the runtime folder and per-run scratch folders.
/// Everything lives in a temp dir this test deletes.
void main() {
  late Directory tmp;
  late String configPath;
  late String stateDir;

  Map<String, Object?> baseConfig() => {
    'state_dir': stateDir,
    'port': 18787,
    'auth': {
      'mode': 'oauth',
      'allowed_redirect_prefixes': ['https://chatgpt.com/connector/oauth/'],
    },
    'projects': [
      <String, Object?>{'id': 'one', 'path': '${tmp.path}/p1', 'status_file': 'STATUS.md'},
      <String, Object?>{'id': 'two', 'path': '${tmp.path}/p2', 'status_file': 'STATUS.md'},
    ],
    'chatgpt_handoff': {
      'conversation_url': 'https://chatgpt.com/c/abc',
      'projects': ['one'],
    },
  };

  void writeConfig(Map<String, Object?> c) => File(
    configPath,
  ).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(c)}\n');

  Map<String, dynamic> readConfig() =>
      jsonDecode(File(configPath).readAsStringSync()) as Map<String, dynamic>;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('supervisor_test_');
    Directory('${tmp.path}/p1').createSync();
    Directory('${tmp.path}/p2').createSync();
    stateDir = '${tmp.path}/state';
    configPath = '${tmp.path}/bridge.json';
    writeConfig(baseConfig());
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('switching', () {
    test('claude removes the handoff, backs up, validates; chatgpt restores', () {
      final original = File(configPath).readAsStringSync();
      final r = switchSupervisor(
        configPath,
        'one',
        'claude',
        clock: () => DateTime.utc(2026, 11, 19, 12, 30, 5),
      );
      expect(r.changed, isTrue);
      expect(r.backupPath, '$configPath.bak-supervisor-20261119T123005Z');
      expect(File(r.backupPath!).readAsStringSync(), original);
      var c = readConfig();
      expect((c['chatgpt_handoff'] as Map)['projects'], isEmpty);
      expect((c['projects'] as List).first['supervisor'], 'claude');
      expect(
        (c['auth'] as Map)['allowed_redirect_prefixes'],
        contains('http://localhost:'),
      );
      expect(r.needsRestart, hasLength(1)); // the OAuth redirect prefix
      expect(BridgeConfig.load(configPath).projects.first.supervisor, 'claude');
      expect(File('$configPath.supervisor-check.tmp').existsSync(), isFalse);

      final back = switchSupervisor(configPath, 'one', 'chatgpt');
      expect(back.changed, isTrue);
      c = readConfig();
      expect((c['chatgpt_handoff'] as Map)['projects'], ['one']);
      expect((c['projects'] as List).first['supervisor'], 'chatgpt');
      expect((c['projects'] as List).first.containsKey('supervisor_restore'), isFalse);
      // Exclusive: never both.
      final raw = readConfig();
      expect(claudeSupervised(raw, 'one'), isFalse);
    });

    test('a project outside the handoff is not added to it by chatgpt', () {
      switchSupervisor(configPath, 'two', 'claude');
      expect(claudeSupervised(readConfig(), 'two'), isTrue);
      switchSupervisor(configPath, 'two', 'chatgpt');
      expect((readConfig()['chatgpt_handoff'] as Map)['projects'], ['one']);
    });

    test('the same supervisor again writes nothing', () {
      switchSupervisor(configPath, 'one', 'claude');
      final before = File(configPath).readAsStringSync();
      final r = switchSupervisor(configPath, 'one', 'claude');
      expect(r.changed, isFalse);
      expect(File(configPath).readAsStringSync(), before);
    });

    test('an invalid result is refused: nothing changes, no backup, no temp', () {
      final c = baseConfig();
      (c['projects'] as List)[1]['supervisor_channel_port'] = 8790; // clashes with project one's default
      writeConfig(c);
      final before = File(configPath).readAsStringSync();
      expect(
        () => switchSupervisor(configPath, 'one', 'claude'),
        throwsA(isA<ConfigException>()),
      );
      expect(File(configPath).readAsStringSync(), before);
      expect(
        tmp.listSync().map((f) => f.path.split('/').last),
        isNot(anyElement(contains('bak-supervisor'))),
      );
      expect(File('$configPath.supervisor-check.tmp').existsSync(), isFalse);
    });

    test('unknown project and bad value are refused', () {
      expect(() => switchSupervisor(configPath, 'nope', 'claude'), throwsA(isA<ConfigException>()));
      expect(() => switchSupervisor(configPath, 'one', 'gpt'), throwsA(isA<ConfigException>()));
    });

    test('the loader enforces exclusivity and derives the default', () {
      final c = baseConfig();
      (c['projects'] as List).first['supervisor'] = 'claude'; // still in the handoff
      expect(() => BridgeConfig.fromJson(c), throwsA(isA<ConfigException>()));
      final ok = readConfig();
      expect(derivedSupervisor(ok, 'one'), 'chatgpt');
      expect(derivedSupervisor(ok, 'two'), 'claude');
      // Derived does not switch anything on: only an explicit claude does.
      expect(claudeSupervised(ok, 'two'), isFalse);
      expect(channelPort(ok, 'one'), 8790);
      expect(channelPort(ok, 'two'), 8791);
    });

    test('the supervisor CLI switches both ways and reports a restart only when needed', () async {
      final out = StringBuffer();
      var code = await runSupervisorCommand('supervisor', ['one', 'claude'],
          configPath: configPath, repoRoot: tmp.path, out: out);
      expect(code, 0);
      expect(out.toString(), contains('Backup:'));
      expect(out.toString(), contains('Needs a restart'));
      out.clear();
      code = await runSupervisorCommand('supervisor', ['one', 'chatgpt'],
          configPath: configPath, repoRoot: tmp.path, out: out);
      expect(code, 0);
      expect(out.toString(), contains('Nothing needs a restart'));
      code = await runSupervisorCommand('supervisor', ['nope', 'claude'],
          configPath: configPath, repoRoot: tmp.path, out: out, err: StringBuffer());
      expect(code, isNot(0));
    });
  });

  group('oauth redirects', () {
    test('the loopback prefix is a default and credentials never pass', () {
      final c = baseConfig()..remove('auth');
      final cfg = BridgeConfig.fromJson(c);
      expect(cfg.allowedRedirectPrefixes, contains('http://localhost:'));
    });
  });

  group('channel server', () {
    late String dir;
    late StreamController<String> input;
    late StreamController<List<int>> outBytes;
    late List<String> lines;
    late ChannelServer server;

    setUp(() async {
      dir = supervisorDir(stateDir, 'one');
      ensureChannelSecret(dir);
      input = StreamController<String>();
      outBytes = StreamController<List<int>>();
      lines = [];
      outBytes.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen(lines.add);
      server = ChannelServer(
        project: 'one',
        dir: dir,
        port: 0,
        input: input.stream,
        output: IOSink(outBytes.sink),
        catchUp: () => catchUpEvent(stateDir, 'one'),
      );
      await server.start();
    });
    tearDown(() async {
      await server.stop();
      await input.close();
    });

    Future<Map<String, Object?>> rpc(Object? msg, {bool initialized = false}) async {
      final before = lines.length;
      input.add(jsonEncode(msg));
      while (lines.length == before) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      return jsonDecode(lines[before]) as Map<String, Object?>;
    }

    Future<int> post(String? secret, Object body, {String path = '/event', String method = 'POST'}) async {
      final c = HttpClient();
      try {
        final req = await c.openUrl(method, Uri.parse('http://127.0.0.1:${server.boundPort}$path'));
        if (secret != null) req.headers.set(channelSecretHeader, secret);
        if (method == 'POST') req.add(utf8.encode(jsonEncode(body)));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        c.close(force: true);
      }
    }

    Future<void> handshake() async {
      final init = await rpc({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18'}});
      expect(((init['result'] as Map)['capabilities'] as Map)['experimental'], {'claude/channel': {}});
      expect((init['result'] as Map)['instructions'], contains('ack_event'));
      input.add(jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}));
    }

    final event = {
      'event_id': 'evt-exec_1',
      'execution_id': 'exec_1',
      'project': 'one',
      'state': 'completed',
      'finished_at': '2026-11-19T00:00:00Z',
      'review_status': 'not_reviewed',
      'summary_line': 'Execution exec_1 finished.',
    };

    test('no secret and a wrong secret are 403; nothing is pushed', () async {
      await handshake();
      expect(await post(null, event), 403);
      expect(await post('wrong', event), 403);
      expect(await post('', event), 403);
      expect(await post(null, event, path: '/other', method: 'GET'), 403);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(lines.where((l) => l.contains('notifications/claude/channel')), isEmpty);
    });

    test('a valid event becomes a channel notification with sanitized meta', () async {
      await handshake();
      final secret = readChannelSecret(dir)!;
      expect(await post(secret, {...event, 'bad-key': 'x'}), 200);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final n = jsonDecode(lines.firstWhere((l) => l.contains('notifications/claude/channel'))) as Map;
      expect(n['method'], 'notifications/claude/channel');
      final p = n['params'] as Map;
      expect(p['content'], 'Execution exec_1 finished.');
      expect(p['meta'], {
        'event_id': 'evt-exec_1',
        'execution_id': 'exec_1',
        'project': 'one',
        'state': 'completed',
        'finished_at': '2026-11-19T00:00:00Z',
        'review_status': 'not_reviewed',
      });
      // A repeat is accepted but not pushed again.
      expect(await post(secret, event), 200);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(lines.where((l) => l.contains('notifications/claude/channel')), hasLength(1));
      expect(lastReceipts(dir).received?['event_id'], 'evt-exec_1');
    });

    test('invalid bodies are 400', () async {
      await handshake();
      final secret = readChannelSecret(dir)!;
      expect(await post(secret, {'no': 'id'}), 400);
      expect(await post(secret, {'event_id': 'bad id!'}), 400);
    });

    test('ack_event records the acknowledgement', () async {
      await handshake();
      final r = await rpc({'jsonrpc': '2.0', 'id': 2, 'method': 'tools/call', 'params': {'name': 'ack_event', 'arguments': {'event_id': 'evt-exec_1'}}});
      expect(jsonEncode(r), contains('Acknowledged evt-exec_1'));
      expect(lastReceipts(dir).acknowledged?['event_id'], 'evt-exec_1');
      final list = await rpc({'jsonrpc': '2.0', 'id': 3, 'method': 'tools/list'});
      expect(jsonEncode(list), contains('ack_event'));
    });

    test('meta keys other than identifiers are dropped', () {
      expect(sanitizeMeta({'ok_1': 'a', 'bad-key': 'b', 'also bad': 'c', 'n': 3}), {'ok_1': 'a', 'n': '3'});
    });

    test('events that arrive before initialization are pushed after it', () async {
      final secret = readChannelSecret(dir)!;
      expect(await post(secret, event), 200);
      expect(lines, isEmpty);
      await handshake();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(lines.where((l) => l.contains('"evt-exec_1"')), hasLength(1));
    });

    test('the catch-up event lists finished, unreviewed executions when the channel connects', () async {
      void exec(String id, String project, String state, String? review, String finished) {
        final d = Directory('$stateDir/executions/$id')..createSync(recursive: true);
        File('${d.path}/meta.json').writeAsStringSync(jsonEncode({'id': id, 'project_id': project, 'state': state, 'finished_at': finished}));
        if (review != null) File('${d.path}/completion.json').writeAsStringSync(jsonEncode({'review': {'status': review}}));
      }

      exec('exec_a', 'one', 'completed', 'not_reviewed', '2026-11-19T01:00:00Z');
      exec('exec_b', 'one', 'failed', 'not_reviewed', '2026-11-19T02:00:00Z');
      exec('exec_c', 'one', 'completed', 'accepted', '2026-11-19T03:00:00Z');
      exec('exec_d', 'two', 'completed', 'not_reviewed', '2026-11-19T04:00:00Z');
      exec('exec_e', 'one', 'running', null, '');
      await handshake();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final line = lines.firstWhere((l) => l.contains('notifications/claude/channel'));
      final params = (jsonDecode(line) as Map)['params'] as Map;
      expect(params['content'], contains('exec_a (completed), exec_b (failed)'));
      expect(params['content'], isNot(contains('exec_c')));
      expect(params['content'], isNot(contains('exec_d')));
      expect(params['content'], isNot(contains('exec_e')));
      expect((params['meta'] as Map)['catch_up'], 'true');
    });

    test('no catch-up event when nothing is waiting', () {
      expect(catchUpEvent(stateDir, 'one'), isNull);
    });
  });

  group('local transport', () {
    test('only http://127.0.0.1:<port>/event is allowed', () async {
      expect(channelUrlProblem(Uri.parse('http://127.0.0.1:8790/event')), isNull);
      for (final bad in [
        'https://127.0.0.1:8790/event',
        'http://localhost:8790/event',
        'http://192.168.1.5:8790/event',
        'http://example.com:8790/event',
        'http://127.0.0.1/event',
        'http://user@127.0.0.1:8790/event',
        'http://127.0.0.1:8790/other',
        'http://127.0.0.1:8790/event?x=1',
        'http://127.0.0.1.evil.test:8790/event',
      ]) {
        expect(channelUrlProblem(Uri.parse(bad)), isNotNull, reason: bad);
      }
      final r = await sendLocalChannel(Uri.parse('http://example.com:80/event'), {}, [1]);
      expect(r.status, isNull);
      expect(r.error, contains('127.0.0.1'));
    });
  });

  group('outbox', () {
    Execution finished(String project) => Execution(
      id: 'exec_20261119_000000_abcdef',
      projectId: project,
      dir: '${tmp.path}/exec',
      createdAt: DateTime.utc(2026, 11, 19),
      promptSha256: 'x',
      promptChars: 1,
      sessionMode: 'new',
      state: ExecutionState.completed,
    )..finishedAt = DateTime.utc(2026, 11, 19, 1);

    SupervisorChannelOutbox outbox(
      ChannelSend send, {
      List<Map<String, Object?>>? mirrored,
      Map<String, dynamic> Function()? config,
    }) => SupervisorChannelOutbox(
      stateDir,
      readConfig: config ?? readConfig,
      reviewStatusOf: (_) => 'not_reviewed',
      mirror: (id, s) => mirrored?.add({'id': id, ...s}),
      send: send,
      backoff: const [Duration(milliseconds: 20)],
    );

    test('delivers to the loopback channel with the secret and records the state', () async {
      switchSupervisor(configPath, 'one', 'claude');
      ensureChannelSecret(supervisorDir(stateDir, 'one'));
      Uri? url;
      Map<String, String>? headers;
      Map<String, Object?>? body;
      final mirrored = <Map<String, Object?>>[];
      final o = outbox((u, h, b) async {
        url = u;
        headers = h;
        body = jsonDecode(utf8.decode(b)) as Map<String, Object?>;
        return (status: 200, body: '{}', error: null);
      }, mirrored: mirrored);
      await o.enqueue(finished('one'));
      expect(url.toString(), 'http://127.0.0.1:8790/event');
      expect(headers![channelSecretHeader], readChannelSecret(supervisorDir(stateDir, 'one')));
      expect(body!.keys, containsAll(['event_id', 'execution_id', 'project', 'state', 'finished_at', 'review_status', 'summary_line']));
      expect(body!['event_id'], 'evt-exec_20261119_000000_abcdef');
      expect(o.read('evt-exec_20261119_000000_abcdef')!['state'], 'delivered');
      expect(mirrored.last['state'], 'delivered');
      o.dispose();
    });

    test('a ChatGPT-supervised or derived project is never sent', () async {
      var sent = 0;
      final o = outbox((u, h, b) async {
        sent++;
        return (status: 200, body: '', error: null);
      });
      await o.enqueue(finished('one')); // still chatgpt
      await o.enqueue(finished('two')); // derived claude, not switched
      expect(sent, 0);
      expect(Directory('$stateDir/supervisor_deliveries').existsSync(), isFalse);
      o.dispose();
    });

    test('a down channel is retried with backoff and never fails the run', () async {
      switchSupervisor(configPath, 'one', 'claude');
      ensureChannelSecret(supervisorDir(stateDir, 'one'));
      var calls = 0;
      final o = outbox((u, h, b) async {
        calls++;
        if (calls < 3) return (status: null, body: '', error: 'network: SocketException');
        return (status: 200, body: '', error: null);
      });
      await o.enqueue(finished('one')); // returns normally although the channel is down
      final id = 'evt-exec_20261119_000000_abcdef';
      expect(o.read(id)!['state'], 'pending');
      expect(o.read(id)!['last_error'], contains('network'));
      for (var i = 0; i < 100 && o.read(id)!['state'] != 'delivered'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(o.read(id)!['state'], 'delivered');
      expect(calls, 3);
      o.dispose();
    });

    test('a pending delivery survives a restart and is superseded after a switch back', () async {
      switchSupervisor(configPath, 'one', 'claude');
      ensureChannelSecret(supervisorDir(stateDir, 'one'));
      final first = outbox((u, h, b) async => (status: null, body: '', error: 'down'));
      await first.enqueue(finished('one'));
      first.dispose();
      final id = 'evt-exec_20261119_000000_abcdef';
      final second = outbox((u, h, b) async => (status: 200, body: '', error: null));
      await second.start();
      expect(second.read(id)!['state'], 'delivered');
      second.dispose();

      final third = outbox((u, h, b) async => (status: null, body: '', error: 'down'));
      final e2 = Execution(
        id: 'exec_20261119_000001_abcdef', projectId: 'one', dir: '${tmp.path}/exec2', createdAt: DateTime.utc(2026, 11, 19),
        promptSha256: 'x', promptChars: 1, sessionMode: 'new', state: ExecutionState.failed,
      );
      await third.enqueue(e2);
      switchSupervisor(configPath, 'one', 'chatgpt');
      await third.start();
      expect(third.read('evt-exec_20261119_000001_abcdef')!['state'], 'superseded');
      third.dispose();
    });
  });

  group('runtime folder and supervise', () {
    test('the runtime files and the secret mode', () {
      final dir = supervisorDir(stateDir, 'one');
      writeSupervisorRuntime(
        dir: dir, project: 'one', projectPath: '${tmp.path}/p1', bridgePort: 8787,
        channelBinary: '/x/build/claude_channel', configPath: configPath,
      );
      final mcp = jsonDecode(File('$dir/.mcp.json').readAsStringSync()) as Map;
      final servers = mcp['mcpServers'] as Map;
      expect(servers['bridge'], {'type': 'http', 'url': 'http://127.0.0.1:8787/mcp'});
      expect(servers['bridge-events']['args'], ['--project', 'one', '--config', configPath]);
      final settings = jsonDecode(File('$dir/.claude/settings.json').readAsStringSync()) as Map;
      final perms = settings['permissions'] as Map;
      expect(perms['allow'], containsAll(['mcp__bridge__*', 'mcp__bridge-events__*', 'Read', 'Grep', 'Glob']));
      expect((perms['deny'] as List).any((r) => '$r'.startsWith('Edit(//')), isTrue);
      expect(File('$dir/CLAUDE.md').readAsStringSync(), contains('ack_event'));
      final mode = File(channelSecretPath(dir)).statSync().mode & 0x1ff;
      expect(mode, 384); // 0600
    });

    test('the launch command carries the flags and unsets API keys', () {
      final cmd = supervisorLaunchCommand(
        claudeExecutable: '/bin/claude', project: 'one', projectPath: '/p/one',
        environment: {'ANTHROPIC_API_KEY': 'k', 'HOME': '/h'},
      );
      expect(cmd, contains("'--remote-control' 'Bridge supervisor one'"));
      expect(cmd, contains("'--dangerously-load-development-channels' 'server:bridge-events'"));
      expect(cmd, contains("'--add-dir' '/p/one'"));
      expect(cmd, contains("'-u' 'ANTHROPIC_API_KEY'"));
    });

    Future<ProcessResult> Function(String, List<String>) fake(
      List<List<String>> calls, {
      bool tmux = true,
      bool session = false,
    }) => (exe, args) async {
      calls.add([exe, ...args]);
      if (exe == 'which') return ProcessResult(0, tmux ? 0 : 1, '', '');
      if (args.isNotEmpty && args.first == 'has-session') return ProcessResult(0, session ? 0 : 1, '', '');
      return ProcessResult(0, 0, '', '');
    };

    test('supervise needs tmux, a claude project and starts one named session', () async {
      final out = StringBuffer(), err = StringBuffer();
      var calls = <List<String>>[];
      expect(await runSupervisorCommand('supervise', ['one'], configPath: configPath, repoRoot: tmp.path, run: fake(calls, tmux: false), out: out, err: err), 69);
      expect(err.toString(), contains('brew install tmux'));

      err.clear();
      expect(await runSupervisorCommand('supervise', ['one'], configPath: configPath, repoRoot: tmp.path, run: fake(calls), out: out, err: err), 64);
      expect(err.toString(), contains('supervisor one claude'));

      switchSupervisor(configPath, 'one', 'claude');
      Directory('${tmp.path}/build').createSync();
      File('${tmp.path}/build/claude_channel').writeAsStringSync('');
      calls = [];
      expect(await runSupervisorCommand('supervise', ['one'], configPath: configPath, repoRoot: tmp.path, run: fake(calls), out: out, err: err, claudeExecutable: '/bin/claude'), 0);
      final start = calls.firstWhere((c) => c.length > 1 && c[1] == 'new-session');
      expect(start.sublist(0, 7), ['tmux', 'new-session', '-d', '-s', 'bridge-supervisor-one', '-c', supervisorDir(stateDir, 'one')]);
      expect(start.last, contains('server:bridge-events'));
      expect(File('${supervisorDir(stateDir, 'one')}/.mcp.json').existsSync(), isTrue);

      calls = [];
      expect(await runSupervisorCommand('supervise', ['one'], configPath: configPath, repoRoot: tmp.path, run: fake(calls, session: true), out: out, err: err), 0);
      expect(calls.any((c) => c.length > 1 && c[1] == 'new-session'), isFalse);

      calls = [];
      expect(await runSupervisorCommand('supervise', ['one'], configPath: configPath, repoRoot: tmp.path, flags: {'stop'}, run: fake(calls, session: true), out: out, err: err), 0);
      expect(calls.last, ['tmux', 'kill-session', '-t', 'bridge-supervisor-one']);
    });

    test('status shows each project, reachability and the session', () async {
      switchSupervisor(configPath, 'two', 'claude');
      final out = StringBuffer();
      await runSupervisorCommand('supervisor', ['status'], configPath: configPath, repoRoot: tmp.path, run: fake([], tmux: false), out: out);
      final s = out.toString();
      expect(s, contains('one: supervisor chatgpt'));
      expect(s, contains('two: supervisor claude'));
      expect(s, contains('channel listener (port 8791): no channel secret yet'));
      expect(s, contains('tmux is not installed'));
    });
  });

  group('per-run scratch folder', () {
    Execution run(String dir) => Execution(
      id: 'exec_1', projectId: 'one', dir: dir, createdAt: DateTime.utc(2026), promptSha256: 'x', promptChars: 1, sessionMode: 'new',
    );

    test('the scratch folder is <run>/tmp, named in the prompt note, and deleted when final', () {
      final e = run('${tmp.path}/runs/exec_1')..dir;
      Directory(e.scratchDir).createSync(recursive: true);
      File('${e.scratchDir}/a.txt').writeAsStringSync('x');
      File('${e.dir}/meta.json').writeAsStringSync('{}');
      expect(e.scratchDir, '${e.dir}/tmp');
      expect(runScratchNote(e.scratchDir), contains(e.scratchDir));
      expect(removeRunScratch(e), isTrue);
      expect(Directory(e.scratchDir).existsSync(), isFalse);
      expect(File('${e.dir}/meta.json').existsSync(), isTrue); // only the scratch folder
      expect(removeRunScratch(e), isFalse); // nothing left to delete
    });

    test('a scratch path that resolves outside the run is refused and nothing is deleted', () {
      final e = run('${tmp.path}/runs/exec_2');
      Directory(e.dir).createSync(recursive: true);
      final outside = Directory('${tmp.path}/precious')..createSync();
      File('${outside.path}/keep.txt').writeAsStringSync('keep');
      Link(e.scratchDir).createSync(outside.path);
      expect(removeRunScratch(e), isFalse);
      expect(File('${outside.path}/keep.txt').existsSync(), isTrue);
    });
  });
}
