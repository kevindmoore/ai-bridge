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

/// Static files served for the dashboard. Only these names are reachable.
const _assets = {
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
  /// and gets the same dashboard, read-only (only GET is served) except for
  /// owner actions in the Approval Center.
  Future<void> handleRemote(HttpRequest req) async {
    final r = remote;
    if (r == null) {
      return _send(req, 404, 'application/json', '{"error":"not_found"}');
    }
    _securityHeaders(req.response);
    if (!await r.admit(req)) return;
    if (req.method != 'GET' && r.role(req) != 'owner')
      return _send(
        req,
        403,
        'application/json',
        '{"error":"owner_authentication_required"}',
      );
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
    final preview =
        path == '/monitor/preview' || path.startsWith('/monitor/preview/');
    final root = path == '/monitor' || path == '/monitor/';
    final flutter = preview || root && _flutterSelected();
    _securityHeaders(req.response, flutter: flutter);
    if (path == '/monitor/legacy' || path == '/monitor/legacy/') {
      return _file(req, 'index.html', 'text/html; charset=utf-8');
    }
    if (preview &&
        (path == '/monitor/preview' || path == '/monitor/preview/')) {
      return _flutterFile(req, 'index.html');
    }
    // The page itself holds no data, so top-level navigations are allowed
    // (Chrome reports redirected ones as cross-site). Everything that
    // returns data or code must be same-origin.
    if (root) {
      if (flutter) return _flutterFile(req, 'index.html');
      return _file(req, 'index.html', 'text/html; charset=utf-8');
    }
    if (!isSameOrigin(req, origins)) {
      return _send(req, 403, 'application/json', '{"error":"cross_origin"}');
    }
    if (preview)
      return _flutterFile(req, req.uri.pathSegments.skip(2).join('/'));
    if (path.startsWith('/monitor/assets/')) {
      final name = path.substring('/monitor/assets/'.length);
      final type = _assets[name];
      if (type == null) return _send(req, 404, 'text/plain', 'not found');
      return _file(req, name, type);
    }
    if (path.startsWith('/monitor/api/')) {
      return api.handle(req, readOnly: readOnly, remoteRole: remoteRole);
    }
    return _send(req, 404, 'application/json', '{"error":"not_found"}');
  }

  Directory get _flutterRoot =>
      Directory('${Directory(webRoot).parent.path}/monitor_flutter');

  String? _canonicalFlutterRoot() {
    try {
      final parent = Directory(webRoot).parent.resolveSymbolicLinksSync();
      final root = _flutterRoot.resolveSymbolicLinksSync();
      return root == '$parent${Platform.pathSeparator}monitor_flutter'
          ? root
          : null;
    } on FileSystemException {
      return null;
    }
  }

  bool _flutterSelected() {
    try {
      final selection = jsonDecode(
        File('$webRoot/frontend-selection.json').readAsStringSync(),
      );
      return selection is Map &&
          selection['frontend'] == 'flutter' &&
          _canonicalFlutterRoot() != null &&
          File('${_canonicalFlutterRoot()}/index.html').existsSync();
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  Future<void> _flutterFile(HttpRequest req, String name) async {
    if (req.method != 'GET' && req.method != 'HEAD')
      return _send(req, 405, 'text/plain', 'Read-only static frontend.');
    final parts = name.split('/');
    if (parts.any(
      (s) =>
          s.isEmpty ||
          s == '.' ||
          s == '..' ||
          s.contains('\\') ||
          s.contains('\u0000'),
    ))
      return _send(req, 404, 'text/plain', 'not found');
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
    if (type == null || name.endsWith('.html') && name != 'index.html')
      return _send(req, 404, 'text/plain', 'not found');
    try {
      final root = _canonicalFlutterRoot();
      if (root == null) return await _send(req, 404, 'text/plain', 'not found');
      final file = File('$root/$name');
      if (!file.existsSync() ||
          !file.resolveSymbolicLinksSync().startsWith(
            '$root${Platform.pathSeparator}',
          ))
        return await _send(req, 404, 'text/plain', 'not found');
      req.response
        ..statusCode = 200
        ..headers.set('Content-Type', type);
      if (req.method != 'HEAD') await req.response.addStream(file.openRead());
      return await req.response.close();
    } on FileSystemException {
      return _send(
        req,
        404,
        'text/plain',
        'Flutter preview has not been built.',
      );
    }
  }

  Future<void> _file(HttpRequest req, String name, String type) async {
    final f = File('$webRoot/$name');
    if (!f.existsSync()) {
      return _send(req, 500, 'text/plain', 'Dashboard file missing: $name');
    }
    return _send(req, 200, type, await f.readAsString());
  }

  static void _securityHeaders(HttpResponse r, {bool flutter = false}) {
    r.headers
      ..set('Cache-Control', 'no-store')
      ..set('X-Frame-Options', 'DENY')
      ..set('X-Content-Type-Options', 'nosniff')
      ..set('Referrer-Policy', 'no-referrer')
      ..set('Cross-Origin-Resource-Policy', 'same-origin')
      ..set(
        'Content-Security-Policy',
        flutter
            ? "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; connect-src 'self'; img-src 'self' data: blob:; font-src 'self' data:; worker-src 'self' blob:; frame-ancestors 'none'; base-uri 'self'; form-action 'none'"
            : "default-src 'none'; script-src 'self'; style-src 'self'; "
                  "connect-src 'self'; img-src 'self' data:; "
                  "frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
      );
  }

  static Future<void> _send(
    HttpRequest req,
    int status,
    String type,
    String body,
  ) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', type)
      ..add(utf8.encode(body));
    await req.response.close();
  }
}
