import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/diagnostics.dart';
import 'package:test/test.dart';
import 'support_review.dart';

/// An unexpected internal failure must never be only "Internal error": the caller gets a reference and a sanitized
/// type and message; the server log keeps the full exception and stack trace under the same reference.
class _Boom extends BridgeTools {
  _Boom(super.config, super.executions, this.error);
  final Object error;
  @override
  Future<ToolOutput> call(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> caller = const {},
  }) async => throw error;
}

class _BoomList extends BridgeTools {
  _BoomList(super.config, super.executions);
  @override
  List<Map<String, Object?>> definitions() =>
      throw StateError('definitions failed at /Users/someone/x/y');
}

void main() {
  late Harness h;
  late File logFile;
  late IOSink sink;
  setUp(() async {
    h = await Harness.create();
    logFile = File('${h.config.stateDir}/diag.log')
      ..createSync(recursive: true);
    sink = logFile.openWrite();
    logSink = sink;
  });
  tearDown(() async {
    logSink = null;
    await sink.close();
    await h.shutdown();
    h.dispose();
  });
  Future<String> logText() async {
    await sink.flush();
    return logFile.readAsStringSync();
  }

  Map<String, Object?> call(String tool) => {
    'jsonrpc': '2.0',
    'id': 7,
    'method': 'tools/call',
    'params': {
      'name': tool,
      'arguments': {'project': 'demo'},
    },
  };

  test(
    'sanitizeError keeps the type and a clipped, redacted first line only',
    () {
      final e = StateError(
        'Cannot read /Users/someone/Projects/secret/state.json for someone@example.com using Bearer abcdefghijklmnop and ${'a1b2c3d4' * 6}\n#0 stack frame',
      );
      final text = sanitizeError(e);
      expect(text, startsWith('StateError: '));
      for (final leak in [
        '/Users/someone',
        'someone@example.com',
        'abcdefghijklmnop',
        'a1b2c3d4a1b2c3d4',
        '#0',
        'stack frame',
      ]) {
        expect(text, isNot(contains(leak)), reason: leak);
      }
      expect(text, contains('[path]'));
      expect(sanitizeError(StateError('x' * 500)).length, lessThan(200));
      expect(newReference(), matches(RegExp(r'^err-[0-9a-z]+-[0-9a-z]{4}$')));
      expect(newReference(), isNot(newReference()));
    },
  );

  test(
    'an unexpected tool failure returns a reference and sanitized text; the log keeps the full exception and stack',
    () async {
      final protocol = McpProtocol(
        _Boom(
          h.config,
          h.manager,
          StateError(
            'record /Users/someone/.state/executions/x.json is corrupt: token ${'f' * 40}',
          ),
        ),
      );
      final response = await protocol.handle(call('get_pending_handoff'));
      final result = response!['result'] as Map;
      expect(result['isError'], true);
      final reference =
          ((result['structuredContent'] as Map)['error'] as Map)['reference']
              as String;
      final text =
          (((result['content'] as List).first as Map)['text']) as String;
      expect(text, contains(reference));
      expect(text, contains('StateError'));
      for (final leak in ['/Users/someone', 'ffffffffffffffff', '#0']) {
        expect(text, isNot(contains(leak)));
      }
      final log = await logText();
      expect(log, contains('Tool get_pending_handoff received.'));
      expect(
        log,
        contains('Internal failure [$reference] in tool get_pending_handoff'),
      );
      expect(
        log,
        contains('corrupt'),
        reason: 'the full message is retained in the server log',
      );
      expect(log, contains('#0'), reason: 'and so is the stack trace');
    },
  );

  test(
    'a failure outside a tool becomes a JSON-RPC -32603 that names its reference',
    () async {
      final protocol = McpProtocol(_BoomList(h.config, h.manager));
      final response = await protocol.handle({
        'jsonrpc': '2.0',
        'id': 3,
        'method': 'tools/list',
      });
      final error = response!['error'] as Map;
      expect(error['code'], -32603);
      final reference = (error['data'] as Map)['reference'] as String;
      expect(
        error['message'],
        allOf(contains(reference), contains('StateError')),
      );
      expect('${error['message']}', isNot(contains('/Users/')));
      expect(
        await logText(),
        contains('Internal failure [$reference] in MCP tools/list'),
      );
      // Malformed parameters stay an ordinary invalid-params error, not an internal one.
      final invalid = await McpProtocol(h.tools).handle({
        'jsonrpc': '2.0',
        'id': 4,
        'method': 'tools/call',
        'params': <String, Object?>{'name': 'x', 'arguments': 5},
      });
      expect((invalid!['error'] as Map)['code'], -32602);
    },
  );

  test(
    'a successful call is logged as received and then ok, so a call that reached the Bridge is always on record',
    () async {
      final protocol = McpProtocol(h.tools);
      final response = await protocol.handle(call('get_automation_status'));
      expect((response!['result'] as Map)['isError'], false);
      final log = await logText();
      expect(
        log.indexOf('Tool get_automation_status received.'),
        greaterThanOrEqualTo(0),
      );
      expect(
        log.indexOf('Tool get_automation_status ok'),
        greaterThan(log.indexOf('Tool get_automation_status received.')),
      );
    },
  );
}
