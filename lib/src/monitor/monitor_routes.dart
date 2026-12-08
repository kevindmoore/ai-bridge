import 'dart:convert';
import 'dart:io';

import '../log.dart';
import 'local_peer.dart';
import 'monitor_api.dart';
import 'monitor_approvals.dart';
import 'monitor_subscriptions.dart';
import 'monitor_diagnostics.dart';
import 'monitor_remote.dart';
import 'monitor_security.dart';
import 'monitor_state.dart';

/// Static files of the HTML Monitor (`web/monitor`), served under
/// `/monitor/html/assets/`. Only these names are reachable.
const _htmlAssets = {
  'monitor.css': 'text/css; charset=utf-8',
  'monitor.js': 'text/javascript; charset=utf-8',
  'render.js': 'text/javascript; charset=utf-8',
  'panels.js': 'text/javascript; charset=utf-8',
  'results.js': 'text/javascript; charset=utf-8',
  'review.js': 'text/javascript; charset=utf-8',
  'automation.js': 'text/javascript; charset=utf-8',
  'status.js': 'text/javascript; charset=utf-8',
  'connection.js': 'text/javascript; charset=utf-8',
  'log.js': 'text/javascript; charset=utf-8',
  'progress.js': 'text/javascript; charset=utf-8',
  'engineering.js': 'text/javascript; charset=utf-8',
  'delivery.js': 'text/javascript; charset=utf-8',
  'state.js': 'text/javascript; charset=utf-8',
  'dom.js': 'text/javascript; charset=utf-8',
  'controls.js': 'text/javascript; charset=utf-8',
  'approvals.js': 'text/javascript; charset=utf-8',
  'assignment.js': 'text/javascript; charset=utf-8',
  'layout.js': 'text/javascript; charset=utf-8',
  'outcome.js': 'text/javascript; charset=utf-8',
  'summary.js': 'text/javascript; charset=utf-8',
};

/// Entry point for every `/monitor` request: `http://127.0.0.1:<port>/monitor`
/// works permanently, with no login link or session to expire.
///
/// Two Monitors share the same API, sessions and checks; the owner picks one
/// by address. `/monitor` is the Flutter Monitor ([webRoot], the
/// `web/monitor_flutter` build). `/monitor/html/` is the HTML Monitor
/// ([htmlRoot], `web/monitor`), served with its own stricter CSP.
///
/// Requests that did not come straight from a browser on this Mac (tunnel
/// or relay traffic, proxied requests, foreign Host headers, DNS
/// rebinding) get a plain 404, so the public URL does not even reveal that
/// a dashboard exists. A local connection from another macOS account gets
/// 403; one whose account cannot be verified right now gets a retryable 503
/// (also denied, never admitted). Data and actions must be same-origin (other websites cannot read
/// or trigger anything); actions also need a custom header (so a preflight
/// that is never granted) and a typed confirmation.
class MonitorRoutes {
  MonitorRoutes({
    required this.service,
    LocalPeer? peer,
    required this.webRoot,
    this.htmlRoot,
    required this.port,
    this.allowStop = false,
    this.allowLaunch = false,
    Future<Map<String, Object?>> Function(String, Map<String, Object?>)? launch,
    ConnectionDiagnostics? diagnostics,
  }) : peer = peer ?? LocalPeer(),
       api = MonitorApi(
         service,
         allowStop: allowStop,
         allowLaunch: allowLaunch,
         launch: launch,
         diagnostics: diagnostics,
       );

  final MonitorService service;
  final LocalPeer peer;
  final String webRoot;

  /// The HTML Monitor's directory (`web/monitor`); null serves no HTML Monitor.
  final String? htmlRoot;
  final int Function() port;
  final bool allowStop;
  final bool allowLaunch;
  final MonitorApi api;

  /// Signed-in, read-only access through the VPS relay; null keeps the
  /// dashboard local-only.
  RemoteMonitorAccess? remote;

  static bool matches(String path) =>
      path == '/monitor' || path.startsWith('/monitor/');

  Future<void> handle(HttpRequest req) async {
    final p = port();
    if (!isDirectLocalRequest(req, p)) {
      log('Blocked non-local ${req.method} ${req.uri.path}.');
      return _send(req, 404, 'application/json', '{"error":"not_found"}');
    }
    switch (await peer.identify(req)) {
      case PeerIdentity.same:
        break;
      case PeerIdentity.different:
        log('Blocked ${req.method} ${req.uri.path} from another macOS account.');
        return _send(req, 403, 'application/json', '{"error":"other_user"}');
      case PeerIdentity.unverifiable:
        // Denied like another account, but it is not one: nothing is known
        // about this connection yet, and asking again may succeed.
        log(
          'Refused ${req.method} ${req.uri.path}: the macOS account of this '
          'local connection could not be verified (retryable).',
        );
        req.response.headers.set(HttpHeaders.retryAfterHeader, '2');
        return _send(
          req,
          503,
          'application/json',
          '{"error":"identity_unverified","retryable":true}',
        );
    }
    _securityHeaders(req.response);
    // Old one-time login links (and bookmarks of them) just open the
    // dashboard; the code is ignored.
    if (req.uri.path == '/monitor/login' && req.method == 'GET') {
      req.response
        ..statusCode = 303
        ..headers.set('Location', '/monitor');
      return req.response.close();
    }
    return _serve(req, localOrigins(p), readOnly: false);
  }

  /// A `/monitor` request that arrived through the VPS relay listener
  /// (already checked for the relay hostname and the HTTPS proxy). Without
  /// [remote] it is a plain 404, as before. With it, the owner signs in
  /// and gets the same dashboard with the remote owner controls granted by
  /// the Bridge (Approval Center, New Task, automation controls, execution
  /// stop, and MCP event subscriptions); viewer sessions remain read-only.
  Future<void> handleRemote(HttpRequest req) async {
    final r = remote;
    if (r == null) {
      return _send(req, 404, 'application/json', '{"error":"not_found"}');
    }
    _securityHeaders(req.response);
    if (!await r.admit(req)) return;
    if (req.method != 'GET' && r.role(req) != 'owner') {
      return _send(
        req,
        403,
        'application/json',
        '{"error":"owner_authentication_required"}',
      );
    }
    // Verified owners may use the existing lifecycle and approval controls.
    // Each action retains same-origin, confirmation and scope validation.
    if (req.method != 'GET' &&
        !MonitorApprovals.isRemoteAction(req.method, req.uri.path) &&
        !MonitorSubscriptions.isRemoteAction(req.method, req.uri.path) &&
        !MonitorApi.isRemoteOwnerControl(req.method, req.uri.path)) {
      return _send(req, 403, 'application/json', '{"error":"read_only"}');
    }
    return _serve(
      req,
      {r.origin},
      readOnly: true,
      remoteRole: () => r.role(req),
    );
  }

  Future<void> _serve(
    HttpRequest req,
    Set<String> origins, {
    required bool readOnly,
    String? Function()? remoteRole,
  }) async {
    final path = req.uri.path;
    if (path == '/monitor/html' || path.startsWith('/monitor/html/')) {
      return _serveHtml(req, origins);
    }
    // The page itself holds no data, so top-level navigations are allowed
    // (Chrome reports redirected ones as cross-site). Everything that
    // returns data or code must be same-origin.
    if (path == '/monitor' || path == '/monitor/') {
      if (req.method != 'GET' && req.method != 'HEAD') {
        return _send(req, 405, 'text/plain', 'Read-only static frontend.');
      }
      final root = _canonicalRoot();
      if (root == null || !File('$root/index.html').existsSync()) {
        return _notBuilt(req);
      }
      return _flutterFile(req, 'index.html');
    }
    if (!isSameOrigin(req, origins)) {
      return _send(req, 403, 'application/json', '{"error":"cross_origin"}');
    }
    if (path.startsWith('/monitor/api/')) {
      return api.handle(req, readOnly: readOnly, remoteRole: remoteRole);
    }
    return _flutterFile(req, req.uri.pathSegments.skip(1).join('/'));
  }

  /// The HTML Monitor: its page at `/monitor/html/` and its fixed list of
  /// assets at `/monitor/html/assets/<name>`, with the HTML CSP (no inline
  /// styles, no WebAssembly). It calls the same `/monitor/api`.
  Future<void> _serveHtml(HttpRequest req, Set<String> origins) async {
    req.response.headers.set('Content-Security-Policy', htmlContentSecurityPolicy);
    final root = htmlRoot;
    final path = req.uri.path;
    if (root == null) {
      return _send(req, 404, 'application/json', '{"error":"not_found"}');
    }
    if (req.method != 'GET' && req.method != 'HEAD') {
      return _send(req, 405, 'text/plain', 'Read-only static frontend.');
    }
    if (path == '/monitor/html' || path == '/monitor/html/') {
      return _htmlFile(req, root, 'index.html', 'text/html; charset=utf-8');
    }
    if (!isSameOrigin(req, origins)) {
      return _send(req, 403, 'application/json', '{"error":"cross_origin"}');
    }
    const prefix = '/monitor/html/assets/';
    final type = path.startsWith(prefix)
        ? _htmlAssets[path.substring(prefix.length)]
        : null;
    if (type == null) return _send(req, 404, 'text/plain', 'not found');
    return _htmlFile(req, root, path.substring(prefix.length), type);
  }

  static Future<void> _htmlFile(
    HttpRequest req,
    String root,
    String name,
    String type,
  ) async {
    final f = File('$root/$name');
    if (!f.existsSync()) {
      return _send(
        req,
        404,
        'text/plain',
        'The HTML Monitor file $name is missing from web/monitor.',
      );
    }
    return _send(req, 200, type, await f.readAsString());
  }

  /// The Flutter build directory, with symlinks resolved, or null when it is
  /// missing or is a symlink to somewhere else (only files really inside the
  /// checkout's own build are ever served).
  String? _canonicalRoot() {
    try {
      final dir = Directory(webRoot).absolute;
      final parent = dir.parent.resolveSymbolicLinksSync();
      final root = dir.resolveSymbolicLinksSync();
      final name = dir.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull;
      if (name == null) return null;
      return root == '$parent${Platform.pathSeparator}$name' ? root : null;
    } on FileSystemException {
      return null;
    }
  }

  /// `/monitor` when the Flutter build is missing: say how to build it rather
  /// than showing a blank page or a server error.
  static Future<void> _notBuilt(HttpRequest req) {
    log('The Monitor has not been built (web/monitor_flutter is missing).');
    req.response.headers.set(HttpHeaders.retryAfterHeader, '60');
    return _send(
      req,
      503,
      'text/html; charset=utf-8',
      '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
          '<meta name="viewport" content="width=device-width, initial-scale=1">'
          '<title>AI Bridge Monitor is not built</title></head><body>'
          '<h1>The AI Bridge Monitor has not been built yet</h1>'
          '<p>The Monitor is a Flutter web app. Build it from the AI Bridge '
          'folder with:</p><pre>dart run tool/build_monitor.dart</pre>'
          '<p><code>./bridge check</code>, <code>./bridge serve</code> and '
          '<code>./bridge up</code> also build it automatically when Flutter '
          'is installed. Then reload this page.</p>'
          '<p>The HTML Monitor needs no build: '
          '<a href="/monitor/html/">open the HTML Monitor</a>.</p>'
          '</body></html>',
    );
  }

  Future<void> _flutterFile(HttpRequest req, String name) async {
    if (req.method != 'GET' && req.method != 'HEAD') {
      return _send(req, 405, 'text/plain', 'Read-only static frontend.');
    }
    final parts = name.split('/');
    if (parts.any(
      (s) =>
          s.isEmpty ||
          s == '.' ||
          s == '..' ||
          s.contains('\\') ||
          s.contains('\u0000'),
    )) {
      return _send(req, 404, 'text/plain', 'not found');
    }
    const types = {
      'html': 'text/html; charset=utf-8',
      'js': 'text/javascript; charset=utf-8',
      'wasm': 'application/wasm',
      'json': 'application/json',
      'css': 'text/css; charset=utf-8',
      'png': 'image/png',
      'jpg': 'image/jpeg',
      'webp': 'image/webp',
      'svg': 'image/svg+xml',
      'ico': 'image/x-icon',
      'ttf': 'font/ttf',
      'otf': 'font/otf',
      'bin': 'application/octet-stream',
      'frag': 'application/octet-stream',
    };
    final type = name == 'assets/NOTICES'
        ? 'text/plain; charset=utf-8'
        : types[name.split('.').last];
    if (type == null || name.endsWith('.html') && name != 'index.html') {
      return _send(req, 404, 'text/plain', 'not found');
    }
    try {
      final root = _canonicalRoot();
      if (root == null) return await _send(req, 404, 'text/plain', 'not found');
      final file = File('$root/$name');
      if (!file.existsSync() ||
          !file.resolveSymbolicLinksSync().startsWith(
            '$root${Platform.pathSeparator}',
          )) {
        return await _send(req, 404, 'text/plain', 'not found');
      }
      req.response
        ..statusCode = 200
        ..headers.set('Content-Type', type);
      if (req.method != 'HEAD') await req.response.addStream(file.openRead());
      return await req.response.close();
    } on FileSystemException {
      return _send(req, 404, 'text/plain', 'not found');
    }
  }

  /// Content-Security-Policy of every `/monitor` response. Flutter web needs
  /// WebAssembly, inline styles it sets itself, blob workers and a base href;
  /// nothing may come from another origin, frame the page or submit a form.
  static const contentSecurityPolicy =
      "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; "
      "style-src 'self' 'unsafe-inline'; connect-src 'self'; "
      "img-src 'self' data: blob:; font-src 'self' data:; "
      "worker-src 'self' blob:; frame-ancestors 'none'; base-uri 'self'; "
      "form-action 'none'";

  /// Content-Security-Policy of the HTML Monitor (`/monitor/html/`): scripts
  /// and styles only from its own files, nothing inline.
  static const htmlContentSecurityPolicy =
      "default-src 'none'; script-src 'self'; style-src 'self'; "
      "connect-src 'self'; img-src 'self' data:; "
      "frame-ancestors 'none'; base-uri 'none'; form-action 'none'";

  static void _securityHeaders(HttpResponse r) {
    r.headers
      ..set('Cache-Control', 'no-store')
      ..set('X-Frame-Options', 'DENY')
      ..set('X-Content-Type-Options', 'nosniff')
      ..set('Referrer-Policy', 'no-referrer')
      ..set('Cross-Origin-Resource-Policy', 'same-origin')
      ..set('Content-Security-Policy', contentSecurityPolicy);
  }

  static Future<void> _send(
    HttpRequest req,
    int status,
    String type,
    String body,
  ) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', type);
    if (req.method != 'HEAD') req.response.add(utf8.encode(body));
    await req.response.close();
  }
}
