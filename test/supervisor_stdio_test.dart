import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

/// Starts the channel binary (bin/claude_channel.dart) the way Claude Code
/// does, over stdio: MCP initialize, the channel capability, then an event
/// POSTed with the secret arrives as a notifications/claude/channel line.
void main() {
  late Directory tmp;
  late Process proc;

  tearDown(() async {
    proc.kill();
    await proc.exitCode;
    tmp.deleteSync(recursive: true);
  });

  test('initialize, capability, authenticated POST becomes a channel notification', () async {
    tmp = Directory.systemTemp.createTempSync('supervisor_stdio_');
    Directory('${tmp.path}/p1').createSync();
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    final configPath = '${tmp.path}/bridge.json';
    File(configPath).writeAsStringSync(jsonEncode({
      'state_dir': '${tmp.path}/state',
      'projects': [
        {'id': 'one', 'path': '${tmp.path}/p1', 'supervisor': 'claude', 'supervisor_channel_port': port},
      ],
    }));
    final dir = supervisorDir('${tmp.path}/state', 'one');
    final secret = ensureChannelSecret(dir);

    proc = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'bin/claude_channel.dart', '--project', 'one', '--config', configPath],
    );
    final received = <Map<String, Object?>>[];
    var taken = 0;
    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((l) => received.add(jsonDecode(l) as Map<String, Object?>));
    proc.stderr.transform(utf8.decoder).listen((s) => stderr.write('CH: $s'));

    Future<Map<String, Object?>> next() async {
      for (var i = 0; i < 1000 && received.length <= taken; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(received.length, greaterThan(taken), reason: 'no line from the channel');
      return received[taken++];
    }

    proc.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'test', 'version': '0'}}}));
    final init = (await next())['result'] as Map;
    expect((init['capabilities'] as Map)['experimental'], {'claude/channel': {}});
    expect((init['serverInfo'] as Map)['name'], 'bridge-events');
    proc.stdin.writeln(jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}));

    Future<int> post(String? s) async {
      final c = HttpClient();
      try {
        final req = await c.postUrl(Uri.parse('http://127.0.0.1:$port/event'));
        if (s != null) req.headers.set(channelSecretHeader, s);
        req.add(utf8.encode(jsonEncode({'event_id': 'evt-1', 'project': 'one', 'execution_id': 'exec_1', 'state': 'completed', 'summary_line': 'done'})));
        final res = await req.close();
        await res.drain<void>();
        return res.statusCode;
      } finally {
        c.close(force: true);
      }
    }

    expect(await post(null), 403);
    expect(await post('nope'), 403);
    expect(await post(secret), 200);
    final n = await next();
    expect(n['method'], 'notifications/claude/channel');
    expect((n['params'] as Map)['content'], 'done');
    expect(((n['params'] as Map)['meta'] as Map)['event_id'], 'evt-1');
  });
}
