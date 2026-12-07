import 'dart:async';
import 'dart:io';

import '../http/auth_stats.dart';
import '../security/oauth.dart';
import '../tunnel.dart';

const _publicProbeTtl = Duration(seconds: 60);

/// Connection health for the dashboard. Each fact comes from a real check
/// or recorded event: local probes, the tunnel process, a public request
/// to `/healthz`, and MCP/OAuth outcomes. A running tunnel alone is never
/// reported as "connected".
class ConnectionDiagnostics {
  ConnectionDiagnostics({
    required this.port,
    required this.selfProbeSecret,
    required this.authStats,
    required this.tunnel,
    this.oauth,
  });

  final int Function() port;
  final String selfProbeSecret;
  final McpAuthStats authStats;
  final TunnelManager? tunnel;
  final OAuthServer? oauth;
  Map<String, Object?>? _public;
  DateTime? _publicAt;

  Future<Map<String, Object?>> run({bool refreshPublic = false}) async {
    final local = await _probe(
      'GET',
      Uri.parse('http://127.0.0.1:${port()}/healthz'),
    );
    final mcp = await _probe(
      'POST',
      Uri.parse('http://127.0.0.1:${port()}/mcp'),
      body: '{"jsonrpc":"2.0","id":0,"method":"ping"}',
      headers: {'x-bridge-self-probe': selfProbeSecret},
    );
    final t = tunnel?.health();
    final url = tunnel?.publicUrl;
    if (url != null &&
        (refreshPublic ||
            _publicAt == null ||
            DateTime.now().difference(_publicAt!) > _publicProbeTtl)) {
      _public = await _probe('GET', Uri.parse('$url/healthz'));
      _public!['checked_at'] = DateTime.now().toUtc().toIso8601String();
      _publicAt = DateTime.now();
    }
    final oauthDiag = oauth?.diagnostics();
    final auth = authStats.toJson();
    final localMcpOk = mcp['status'] == 401 || mcp['status'] == 200;
    return {
      'local_bridge': {...local, 'ok': local['status'] == 200},
      'local_mcp': {
        ...mcp,
        'ok': localMcpOk,
        'detail': mcp['status'] == 401
            ? 'Responding; OAuth is enforced (an unauthenticated probe is rejected).'
            : mcp['status'] == 200
            ? 'Responding without authentication (auth mode none).'
            : 'Not responding as expected.',
      },
      'tunnel': t == null
          ? {'configured': false}
          : {'configured': true, ...t, 'public_url': url},
      'public_endpoint': _public == null
          ? null
          : {
              ..._public!,
              'reachable': _public!['status'] == 200,
              'note':
                  'Checked from this Mac. ChatGPT connects from OpenAI '
                  'servers, so local DNS problems do not necessarily affect it.',
            },
      'mcp_auth': auth,
      'oauth': oauthDiag,
      'reauthorization_required': _reauthRequired(oauthDiag),
      'verdict': _verdict(localMcpOk, t, _public, auth, oauthDiag),
    };
  }

  static bool? _reauthRequired(Map<String, Object?>? o) {
    if (o == null) return null;
    if ((o['registered_clients'] as int) == 0) return null;
    return (o['live_refresh_tokens'] as int) == 0 &&
        (o['live_access_tokens'] as int) == 0;
  }

  static Map<String, Object?> _verdict(
    bool localMcpOk,
    Map<String, Object?>? tunnel,
    Map<String, Object?>? public,
    Map<String, Object?> auth,
    Map<String, Object?>? oauth,
  ) {
    final messages = <Map<String, String>>[];
    void add(String level, String text) =>
        messages.add({'level': level, 'text': text});
    if (!localMcpOk) add('error', 'The local MCP endpoint is not responding.');
    if (tunnel != null && tunnel['running'] != true) {
      add(
        'error',
        'The tunnel process is not running, so ChatGPT cannot reach the '
            'bridge. Run ./bridge restart.',
      );
    }
    if (public != null && public['status'] != 200) {
      add(
        'warn',
        'The public URL did not answer from this Mac '
            '(${public['error'] ?? 'HTTP ${public['status']}'}). This can be '
            'a local DNS delay; ChatGPT may still reach it.',
      );
    }
    final reauth = _reauthRequired(oauth);
    if (reauth == true) {
      add(
        'error',
        'No valid OAuth token remains for any ChatGPT connection. Reconnect '
            'the ChatGPT plugin to authorize again.',
      );
    }
    final rejected = auth['rejected_since_last_success'] as int;
    if (rejected > 0) {
      final why = auth['last_rejected_reason'] == 'expired_token'
          ? 'an expired access token'
          : 'an access token this bridge does not recognize';
      add(
        'warn',
        'The last MCP request with a token was rejected with HTTP 401 '
            '($why). ChatGPT normally refreshes its token automatically; if '
            'it reports an authorization error, reconnect the plugin.',
      );
    }
    if (auth['last_authenticated_at'] == null) {
      add(
        'info',
        'No authenticated MCP request since the bridge started. ChatGPT '
            'connects only when you use the plugin.',
      );
    } else if (rejected == 0 && messages.every((m) => m['level'] != 'error')) {
      add(
        'ok',
        'Bridge running; last authenticated MCP request from '
            '${auth['last_authenticated_client']} succeeded.',
      );
    }
    if ((auth['unauthenticated_probes'] as int) > 0) {
      add(
        'info',
        'HTTP 401 responses to requests without a token are expected: '
            'ChatGPT probes the server before authorizing.',
      );
    }
    const order = ['error', 'warn', 'info', 'ok'];
    final level = order.firstWhere(
      (l) => messages.any((m) => m['level'] == l),
      orElse: () => 'ok',
    );
    return {'level': level == 'info' ? 'ok' : level, 'messages': messages};
  }

  static Future<Map<String, Object?>> _probe(
    String method,
    Uri uri, {
    String? body,
    Map<String, String> headers = const {},
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    final sw = Stopwatch()..start();
    try {
      final req = await client.openUrl(method, uri);
      headers.forEach(req.headers.set);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(body);
      }
      final res = await req.close().timeout(const Duration(seconds: 6));
      await res.drain<void>().timeout(const Duration(seconds: 3));
      return {'status': res.statusCode, 'ms': sw.elapsedMilliseconds};
    } catch (e) {
      final text = e is SocketException
          ? (e.osError?.message ?? e.message)
          : e is TimeoutException
          ? 'timed out'
          : e.runtimeType.toString();
      return {'status': null, 'error': text, 'ms': sw.elapsedMilliseconds};
    } finally {
      client.close(force: true);
    }
  }
}

/// Exposed for tests.
Map<String, Object?> diagnosticsVerdictForTest({
  required bool localMcpOk,
  Map<String, Object?>? tunnel,
  Map<String, Object?>? public,
  required Map<String, Object?> auth,
  Map<String, Object?>? oauth,
}) => ConnectionDiagnostics._verdict(localMcpOk, tunnel, public, auth, oauth);
