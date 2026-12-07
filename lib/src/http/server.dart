import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../config.dart';
import '../diagnostics.dart';
import '../log.dart';
import '../mcp/protocol.dart';
import '../monitor/local_peer.dart';
import '../monitor/monitor_routes.dart';
import '../monitor/monitor_security.dart';
import '../security/oauth.dart';
import '../security/secrets.dart';
import 'auth_stats.dart';
import 'mcp_activity.dart';

const _maxMcpBody = 1024 * 1024;
const _maxOAuthBody = 64 * 1024;

/// HTTP front end: MCP Streamable HTTP at /mcp (JSON responses, stateless,
/// no server-initiated streams) plus the OAuth endpoints and metadata.
class BridgeHttpServer {
  BridgeHttpServer({required this.config, required this.mcp, this.oauth});

  final BridgeConfig config;
  final McpProtocol mcp;
  final OAuthServer? oauth;
  HttpServer? _server;

  /// Local dashboard; set after construction because it needs [port].
  MonitorRoutes? monitor;

  /// The main listener's live connections, so the dashboard's account check
  /// runs once per connection instead of once per request.
  final TrackedConnections connections = TrackedConnections();

  /// MCP authentication outcomes since start (no token values).
  final McpAuthStats authStats = McpAuthStats();

  /// Extra, credential-free health facts (tunnel) for /healthz/detail.
  Map<String, Object?> Function()? details;

  /// Persisted, sanitized MCP activity history (optional).
  McpActivityLog? activity;

  /// Lets the dashboard's local health probe hit /mcp without being
  /// counted as ChatGPT traffic. Random per process; never logged.
  final String selfProbeSecret = randomToken(18);

  bool _isSelfProbe(HttpRequest req) =>
      req.headers.value('x-bridge-self-probe') == selfProbeSecret;

  DateTime? _lastMcpAt;
  int? _lastMcpStatus;
  int _mcpServerErrors = 0;

  /// MCP traffic health for the dashboard (no request contents).
  Map<String, Object?> mcpHealth() => {
    'last_request_at': _lastMcpAt?.toUtc().toIso8601String(),
    'last_status': _lastMcpStatus,
    'server_errors': _mcpServerErrors,
  };

  int get port => _server!.port;

  Future<void> start() async {
    _server = HttpServer.listenOn(
      connections.track(await ServerSocket.bind(config.host, config.port)),
    );
    _server!.autoCompress = true;
    _server!.listen((req) {
      // Synchronously, while the request's own connection is the one
      // registered for its client port.
      connections.attach(req);
      unawaited(_handle(req));
    });
  }

  HttpServer? _relay;

  /// Random per process: /healthz on the relay listener returns it, so the
  /// relay's end-to-end probe knows the public hostname reaches this
  /// bridge (and not something else).
  final String instance = randomToken(9);
  DateTime? _lastRelayAt;
  int _relayRequests = 0;
  int _relayRejected = 0;

  int? get relayPort => _relay?.port;

  /// The remote-only listener the VPS relay (SSH reverse tunnel) forwards
  /// to. It serves only requests for [hostname] that came through the
  /// HTTPS proxy, never the dashboard or local diagnostics, so a request
  /// arriving over the relay can never pass as a local one.
  Future<void> startRelay(int relayPort, String hostname) async {
    _relay = await HttpServer.bind(InternetAddress.loopbackIPv4, relayPort);
    _relay!.listen((req) => unawaited(_handleRelay(req, hostname)));
  }

  Map<String, Object?> relayHealth() => {
    'port': relayPort,
    'requests': _relayRequests,
    'rejected': _relayRejected,
    'last_request_at': _lastRelayAt?.toUtc().toIso8601String(),
  };

  Future<void> _handleRelay(HttpRequest req, String hostname) async {
    final host =
        (req.headers.value('x-forwarded-host') ??
                req.headers.value(HttpHeaders.hostHeader) ??
                '')
            .split(':')
            .first
            .toLowerCase();
    final proxied = req.headers.value('x-forwarded-for') != null;
    final path = req.uri.path;
    // The dashboard is reachable here only when signed-in remote access is
    // enabled (relay.remote_monitor); otherwise it does not exist publicly.
    if (host != hostname ||
        !proxied ||
        (MonitorRoutes.matches(path) && monitor?.remote == null) ||
        path.startsWith('/healthz/')) {
      _relayRejected++;
      req.response
        ..statusCode = host != hostname || !proxied ? 421 : 404
        ..headers.set('Cache-Control', 'no-store');
      await req.response.close();
      return;
    }
    _relayRequests++;
    _lastRelayAt = DateTime.now();
    if (path == '/healthz') {
      req.response.headers.set('Cache-Control', 'no-store');
      await _json(req, 200, {'ok': true, 'via': 'relay', 'instance': instance});
      return;
    }
    await _handle(req, viaRelay: true);
  }

  Future<void> close() async {
    await _relay?.close(force: true);
    await _server?.close(force: true);
  }

  /// The public origin used in OAuth metadata: the configured public_url,
  /// otherwise derived from the forwarding tunnel's headers.
  String baseUrl(HttpRequest req) {
    if (config.publicUrl != null) return config.publicUrl!;
    final host =
        req.headers.value('x-forwarded-host') ??
        req.headers.value(HttpHeaders.hostHeader) ??
        '${config.host}:${config.port}';
    final proto =
        req.headers.value('x-forwarded-proto') ??
        (host.startsWith('127.0.0.1') || host.startsWith('localhost')
            ? 'http'
            : 'https');
    return '$proto://$host';
  }

  Future<void> _handle(HttpRequest req, {bool viaRelay = false}) async {
    final sw = Stopwatch()..start();
    final path = req.uri.path;
    req.response.headers
      ..set('X-Content-Type-Options', 'nosniff')
      ..set('Cache-Control', 'no-store');
    try {
      final o = oauth;
      if (monitor != null && MonitorRoutes.matches(path)) {
        await (viaRelay ? monitor!.handleRemote(req) : monitor!.handle(req));
      } else if (path == '/healthz') {
        await _json(req, 200, {'ok': true});
      } else if (path == '/healthz/detail' && isDirectLocalRequest(req, port)) {
        // Local status only (never through the tunnel): authentication
        // outcomes and tunnel health, without tokens or client secrets.
        await _json(req, 200, {
          'ok': true,
          'instance': instance,
          'auth': authStats.toJson(),
          'mcp': mcpHealth(),
          if (_relay != null) 'relay_listener': relayHealth(),
          ...?details?.call(),
        });
      } else if (path == '/mcp' || path == '/mcp/') {
        await _mcp(req);
        if (_isSelfProbe(req)) return;
        _lastMcpAt = DateTime.now();
        _lastMcpStatus = req.response.statusCode;
        if (req.response.statusCode >= 500) _mcpServerErrors++;
      } else if (o != null &&
          path.startsWith('/.well-known/oauth-protected-resource')) {
        await _json(req, 200, o.protectedResourceMetadata(baseUrl(req)));
      } else if (o != null &&
          path.startsWith('/.well-known/oauth-authorization-server')) {
        // No /.well-known/openid-configuration: the bridge issues no ID
        // tokens, and advertising OIDC makes ChatGPT enable it by default.
        await _json(req, 200, o.authorizationServerMetadata(baseUrl(req)));
      } else if (o != null &&
          path == '/oauth/register' &&
          req.method == 'POST') {
        await o.handleRegister(req, await _body(req, _maxOAuthBody));
      } else if (o != null &&
          path == '/oauth/authorize' &&
          req.method == 'GET') {
        await o.handleAuthorizeGet(req, baseUrl(req));
      } else if (o != null &&
          path == '/oauth/authorize' &&
          req.method == 'POST') {
        await o.handleAuthorizePost(
          req,
          await _body(req, _maxOAuthBody),
          baseUrl(req),
        );
      } else if (o != null && path == '/oauth/token' && req.method == 'POST') {
        await o.handleToken(req, await _body(req, _maxOAuthBody));
      } else if (o != null && path == '/oauth/revoke' && req.method == 'POST') {
        await o.handleRevoke(req, await _body(req, _maxOAuthBody));
      } else {
        await _json(req, 404, {'error': 'not_found'});
      }
    } on _TooLarge {
      await _json(req, 413, {'error': 'request_too_large'});
    } catch (e, st) {
      final reference = logInternalFailure('HTTP ${req.method} $path', e, st);
      try {
        await _json(
          req,
          500,
          path == '/mcp'
              ? {
                  'jsonrpc': '2.0',
                  'id': null,
                  'error': {
                    'code': -32603,
                    'message':
                        'Internal error (reference $reference): ${sanitizeError(e)}',
                    'data': {'reference': reference},
                  },
                }
              : {'error': 'internal_error', 'reference': reference},
        );
      } catch (_) {}
    } finally {
      // Never log headers or query strings: they can carry tokens and codes.
      // The dashboard's own health probe is not request traffic.
      if (!_isSelfProbe(req)) {
        log(
          '${req.method} $path → ${req.response.statusCode} '
          '(${sw.elapsedMilliseconds} ms)',
        );
      }
    }
  }

  Future<void> _mcp(HttpRequest req) async {
    var caller = <String, Object?>{};
    final origin = req.headers.value('origin');
    if (origin != null && !_originAllowed(origin)) {
      log('Rejected /mcp request from origin $origin');
      return _json(req, 403, {'error': 'origin_not_allowed'});
    }
    if (oauth != null) {
      final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
      final token = auth.toLowerCase().startsWith('bearer ')
          ? auth.substring(7).trim()
          : '';
      final status = token.isEmpty ? 'missing' : oauth!.tokenStatus(token);
      if (!_isSelfProbe(req)) {
        if (status == 'valid') {
          final info = oauth!.validateAccessToken(token)!;
          authStats.recordAuthenticated(oauth!.clientName(info.clientId));
          caller = {
            'authenticated': true,
            'oauth_client': oauth!.clientName(info.clientId),
            // An identifier of the registered client, not a credential.
            'oauth_client_id': info.clientId.length > 16
                ? info.clientId.substring(0, 16)
                : info.clientId,
            // Who owns MCP Events subscriptions: a one-way hash.
            'principal': sha256Hex('oauth:${info.clientId}').substring(0, 24),
          };
        } else {
          authStats.recordRejected('${status}_token');
          activity?.record(status == 'missing' ? 'probe' : 'rejected', {
            'reason': '${status}_token',
          });
        }
      }
      if (status != 'valid') {
        final base = baseUrl(req);
        req.response.headers.set(
          'WWW-Authenticate',
          'Bearer resource_metadata="$base/.well-known/oauth-protected-resource", '
              'scope="$oauthScope"'
              '${token.isEmpty ? '' : ', error="invalid_token"'}',
        );
        return _json(req, 401, {
          'error': token.isEmpty ? 'unauthorized' : 'invalid_token',
        });
      }
    }
    if (req.method == 'GET' || req.method == 'DELETE') {
      // No server-initiated SSE stream and no sessions to terminate.
      req.response.headers.set('Allow', 'POST');
      return _json(req, 405, {'error': 'method_not_allowed'});
    }
    if (req.method != 'POST') {
      return _json(req, 405, {'error': 'method_not_allowed'});
    }
    final version = req.headers.value('mcp-protocol-version');
    final modern = modernProtocolVersions.contains(version);
    if (version != null &&
        !modern &&
        !supportedProtocolVersions.contains(version)) {
      log('Rejected /mcp request with MCP-Protocol-Version "$version".');
      return _json(req, 400, {
        'jsonrpc': '2.0',
        'id': null,
        'error': {
          'code': unsupportedProtocolVersion,
          'message': 'Unsupported protocol version',
          'data': {
            'supported': [
              ...modernProtocolVersions,
              ...supportedProtocolVersions,
            ],
            'requested': version,
          },
        },
      });
    }
    if (caller.isNotEmpty) {
      final names = <String>[];
      req.headers.forEach((n, _) => names.add(n));
      final ua = req.headers.value(HttpHeaders.userAgentHeader) ?? '';
      caller = {
        ...caller,
        'user_agent': ua.length > 120 ? ua.substring(0, 120) : ua,
        'via': relayPort != null && req.connectionInfo?.localPort == relayPort
            ? 'vps_relay'
            : 'local',
        // A short one-way hash of OpenAI's session header (never the
        // value): tells separate ChatGPT sessions apart, e.g. a scheduled
        // run from the user's conversation.
        if (req.headers.value('x-openai-session') case final v?)
          'openai_session': sha256Hex(v).substring(0, 12),
        // Header names only (never values): which platform headers came.
        'headers': [
          for (final n in names..sort())
            if (n != 'authorization' && n != 'cookie') n,
        ],
      };
    }
    final Object? message;
    try {
      message = jsonDecode(await _body(req, _maxMcpBody));
    } on FormatException {
      log('Rejected /mcp request: body is not valid JSON.');
      return _json(req, 400, {
        'jsonrpc': '2.0',
        'id': null,
        'error': {'code': -32700, 'message': 'Parse error'},
      });
    }
    if (message is List) {
      final responses = [
        for (final m in message) await mcp.handle(m, caller: caller),
      ].whereType<Map>().toList();
      if (responses.isEmpty) return _accepted(req);
      return _json(req, 200, responses);
    }
    if (modern) {
      final mismatch = _headerMismatch(req, message, version!);
      if (mismatch != null) {
        log('Rejected /mcp request: $mismatch');
        return _json(req, 400, {
          'jsonrpc': '2.0',
          'id': message is Map ? message['id'] : null,
          'error': {'code': headerMismatch, 'message': mismatch},
        });
      }
    }
    final response = await mcp.handle(message, caller: caller);
    if (response == null) return _accepted(req);
    // Modern clients tell eras apart by status: an unknown method is 404,
    // a version or header error 400, always with the JSON-RPC body.
    final code = (response['error'] as Map?)?['code'];
    final status = !modern
        ? 200
        : code == -32601
        ? 404
        : code == unsupportedProtocolVersion || code == headerMismatch
        ? 400
        : 200;
    return _json(req, status, response);
  }

  /// Why a modern request's mirrored headers do not match its body, or
  /// null. `Mcp-Method` is always required, `Mcp-Name` for tools/call
  /// (base64 sentinel values decoded first), and the version header must
  /// equal the body's `_meta` version.
  static String? _headerMismatch(
    HttpRequest req,
    Object? message,
    String version,
  ) {
    if (message is! Map) return 'Header mismatch: body is not a request';
    final method = req.headers.value('mcp-method');
    if (method == null) return 'Header mismatch: Mcp-Method is missing';
    if (method != message['method']) {
      return 'Header mismatch: Mcp-Method header value \'$method\' does not '
          'match body value \'${message['method']}\'';
    }
    final params = message['params'] is Map ? message['params'] as Map : {};
    final meta = params['_meta'];
    final bodyVersion = meta is Map ? meta[metaProtocolVersion] : null;
    if (bodyVersion != null && bodyVersion != version) {
      return 'Header mismatch: MCP-Protocol-Version does not match _meta';
    }
    const named = {'tools/call', 'resources/read', 'prompts/get'};
    if (named.contains(method)) {
      var name = req.headers.value('mcp-name');
      if (name == null) return 'Header mismatch: Mcp-Name is missing';
      if (name.startsWith('=?base64?') && name.endsWith('?=')) {
        try {
          name = utf8.decode(base64.decode(name.substring(9, name.length - 2)));
        } on FormatException {
          return 'Header mismatch: Mcp-Name is not valid base64';
        }
      }
      final body = params['name'] ?? params['uri'];
      if (name != body) {
        return 'Header mismatch: Mcp-Name header value \'$name\' does not '
            'match body value \'$body\'';
      }
    }
    return null;
  }

  bool _originAllowed(String origin) {
    final uri = Uri.tryParse(origin);
    if (uri == null) return false;
    if (uri.host == 'localhost' || uri.host == '127.0.0.1') return true;
    if (config.publicUrl != null && origin == config.publicUrl) return true;
    return config.allowedOrigins.contains(origin);
  }

  static Future<String> _body(HttpRequest req, int max) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in req) {
      builder.add(chunk);
      if (builder.length > max) throw _TooLarge();
    }
    return utf8.decode(builder.takeBytes(), allowMalformed: true);
  }

  static Future<void> _accepted(HttpRequest req) async {
    req.response.statusCode = 202;
    await req.response.close();
  }

  static Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await req.response.close();
  }
}

class _TooLarge implements Exception {}
