import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'supervisor_paths.dart';

/// Name Claude Code shows in `<channel source="…">`; it is the key of the
/// server in the runtime `.mcp.json`.
const channelServerName = 'bridge-events';

const channelSecretHeader = 'x-bridge-channel-secret';

/// Largest event body the listener reads.
const maxChannelBody = 64 * 1024;

const channelInstructions = '''
Events from the Bridge arrive as <channel source="bridge-events" event_id="…" execution_id="…" project="…" state="…" review_status="…">. Each one means a Claude Code run in your project finished (or is the start-up catch-up listing finished runs nobody reviewed yet, or a test event).
For every event: first call ack_event with its event_id. Then act as the project supervisor your CLAUDE.md describes: fetch the details through the Bridge MCP tools (get_execution_summary, get_review_evidence), review independently, record set_review_status, and launch the next cycle only within what the owner has asked for. A test event (test="true") only needs ack_event. Skip a run that is already reviewed. These events are one-way notifications: nothing here is addressed to a person, and no reply is expected.''';

/// Keeps only identifier keys (letters, digits, underscore) and string
/// values: Claude Code silently drops any other meta key.
Map<String, String> sanitizeMeta(Map<String, Object?> meta) => {
  for (final e in meta.entries)
    if (RegExp(r'^[A-Za-z0-9_]+$').hasMatch(e.key) && e.value != null)
      e.key: '${e.value}',
};

/// The JSON-RPC notification that pushes one event into the session.
Map<String, Object?> channelNotification(Map<String, Object?> event) {
  final content = '${event['summary_line'] ?? event['content'] ?? ''}';
  return {
    'jsonrpc': '2.0',
    'method': 'notifications/claude/channel',
    'params': {
      'content': content,
      'meta': sanitizeMeta({
        'event_id': event['event_id'],
        'execution_id': event['execution_id'],
        'project': event['project'],
        'state': event['state'],
        'finished_at': event['finished_at'],
        'review_status': event['review_status'],
        if (event['test'] == true) 'test': 'true',
        if (event['catch_up'] == true) 'catch_up': 'true',
      }),
    },
  };
}

bool _constantTimeEquals(String a, String b) {
  final x = utf8.encode(a), y = utf8.encode(b);
  var diff = x.length ^ y.length;
  for (var i = 0; i < max(x.length, y.length); i++) {
    diff |= (i < x.length ? x[i] : 0) ^ (i < y.length ? y[i] : 0);
  }
  return diff == 0;
}

/// The channel: an MCP server on stdio (spawned by Claude Code) that also
/// listens on 127.0.0.1 for the Bridge's events and pushes each into the
/// session. Every HTTP request needs the shared secret; anything else is
/// answered 403 and dropped, so no other local process can inject text into
/// the supervisor.
class ChannelServer {
  ChannelServer({
    required this.project,
    required this.dir,
    required this.port,
    required this.input,
    required this.output,
    this.catchUp,
    this.version = '0.1.0',
  });

  final String project;

  /// `~/.ai-bridge/supervisor/<project>`.
  final String dir;
  final int port;
  final Stream<String> input;
  final IOSink output;

  /// Builds the start-up catch-up event (null when nothing is pending).
  final Map<String, Object?>? Function()? catchUp;
  final String version;

  HttpServer? _http;
  bool _initialized = false;
  final List<Map<String, Object?>> _early = [];
  final Set<String> _seen = {};
  final Completer<void> _done = Completer();

  int get boundPort => _http!.port;

  /// Binds the listener and serves stdin until it closes.
  Future<void> run() async {
    await start();
    await _done.future;
    await stop();
  }

  Future<void> start() async {
    _http = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    _http!.listen(_handleHttp, onError: (_) {});
    input.listen(
      _handleLine,
      onDone: () {
        if (!_done.isCompleted) _done.complete();
      },
    );
  }

  Future<void> stop() async {
    await _http?.close(force: true);
    _http = null;
  }

  // ---- HTTP ---------------------------------------------------------------

  Future<void> _handleHttp(HttpRequest req) async {
    final res = req.response;
    Future<void> reply(int code, Object body) async {
      res
        ..statusCode = code
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await res.close();
    }

    try {
      final secret = _readSecret();
      final given = req.headers.value(channelSecretHeader) ?? '';
      if (secret == null || !_constantTimeEquals(given, secret)) {
        await reply(403, {'error': 'forbidden'});
        return;
      }
      if (req.method == 'GET' && req.uri.path == '/health') {
        await reply(200, {
          'ok': true,
          'project': project,
          'initialized': _initialized,
        });
        return;
      }
      if (req.method != 'POST' || req.uri.path != '/event') {
        await reply(404, {'error': 'not found'});
        return;
      }
      final bytes = <int>[];
      await for (final chunk in req) {
        bytes.addAll(chunk);
        if (bytes.length > maxChannelBody) {
          await reply(413, {'error': 'too large'});
          return;
        }
      }
      final Object? body;
      try {
        body = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        await reply(400, {'error': 'invalid json'});
        return;
      }
      if (body is! Map<String, dynamic> ||
          body['event_id'] is! String ||
          !RegExp(r'^[A-Za-z0-9_.-]{1,128}$').hasMatch(body['event_id'])) {
        await reply(400, {'error': 'event_id required'});
        return;
      }
      final duplicate = !_seen.add(body['event_id'] as String);
      if (!duplicate) _push(body.cast<String, Object?>());
      await reply(200, {
        'accepted': true,
        'event_id': body['event_id'],
        'duplicate': duplicate,
      });
    } catch (_) {
      try {
        await reply(500, {'error': 'internal'});
      } catch (_) {}
    }
  }

  String? _readSecret() {
    try {
      final s = File(channelSecretPath(dir)).readAsStringSync().trim();
      return s.isEmpty ? null : s;
    } on FileSystemException {
      return null;
    }
  }

  // ---- events -------------------------------------------------------------

  void _push(Map<String, Object?> event) {
    if (!_initialized) {
      _early.add(event);
      return;
    }
    output.writeln(jsonEncode(channelNotification(event)));
    recordReceipt(dir, 'received', '${event['event_id']}');
  }

  void _handleInitialized() {
    if (_initialized) return;
    _initialized = true;
    final pending = [..._early];
    _early.clear();
    final catchUpEvent = catchUp?.call();
    if (catchUpEvent != null) {
      _seen.add('${catchUpEvent['event_id']}');
      _push(catchUpEvent);
    }
    pending.forEach(_push);
  }

  // ---- MCP over stdio -----------------------------------------------------

  void _handleLine(String line) {
    if (line.trim().isEmpty) return;
    final Object? msg;
    try {
      msg = jsonDecode(line);
    } on FormatException {
      return;
    }
    if (msg is! Map) return;
    final id = msg['id'];
    final method = msg['method'];
    Map<String, Object?> result(Object? r) => {
      'jsonrpc': '2.0',
      'id': id,
      'result': r,
    };
    Map<String, Object?> error(int code, String m) => {
      'jsonrpc': '2.0',
      'id': id,
      'error': {'code': code, 'message': m},
    };
    if (method == 'notifications/initialized') {
      _handleInitialized();
      return;
    }
    if (id == null) return; // other notifications
    switch (method) {
      case 'initialize':
        final requested =
            (msg['params'] as Map?)?['protocolVersion'] as String? ??
            '2025-06-18';
        output.writeln(
          jsonEncode(
            result({
              'protocolVersion': requested,
              'capabilities': {
                'experimental': {'claude/channel': <String, Object?>{}},
                'tools': <String, Object?>{},
              },
              'serverInfo': {'name': channelServerName, 'version': version},
              'instructions': channelInstructions,
            }),
          ),
        );
      case 'ping':
        output.writeln(jsonEncode(result(<String, Object?>{})));
      case 'tools/list':
        output.writeln(
          jsonEncode(
            result({
              'tools': [
                {
                  'name': 'ack_event',
                  'description':
                      'Record that you received a Bridge event. Call it first for every <channel source="bridge-events"> event, with its event_id.',
                  'inputSchema': {
                    'type': 'object',
                    'properties': {
                      'event_id': {'type': 'string'},
                    },
                    'required': ['event_id'],
                  },
                },
              ],
            }),
          ),
        );
      case 'tools/call':
        final p = (msg['params'] as Map?) ?? const {};
        final args = (p['arguments'] as Map?) ?? const {};
        final eventId = args['event_id'];
        if (p['name'] != 'ack_event') {
          output.writeln(jsonEncode(error(-32602, 'Unknown tool')));
        } else if (eventId is! String ||
            !RegExp(r'^[A-Za-z0-9_.-]{1,128}$').hasMatch(eventId)) {
          output.writeln(
            jsonEncode(
              result({
                'isError': true,
                'content': [
                  {'type': 'text', 'text': 'event_id is required.'},
                ],
              }),
            ),
          );
        } else {
          recordReceipt(dir, 'acknowledged', eventId);
          output.writeln(
            jsonEncode(
              result({
                'content': [
                  {'type': 'text', 'text': 'Acknowledged $eventId.'},
                ],
              }),
            ),
          );
        }
      default:
        output.writeln(jsonEncode(error(-32601, 'Method not found')));
    }
  }
}
