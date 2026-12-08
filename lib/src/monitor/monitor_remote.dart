import 'dart:convert';
import 'dart:io';

import '../log.dart';
import '../security/oauth.dart' show refreshTokenTtl;
import '../security/secrets.dart';

/// Checks the owner passphrase: true, false, or null while locked out
/// after repeated failures.
typedef OwnerCheck = bool? Function(String passphrase);

/// HttpOnly, Secure, SameSite=Strict, host-only (`__Host-`): never readable
/// by page scripts, never sent cross-site or over plain HTTP.
const remoteSessionCookie = '__Host-bridge_monitor';
const _maxLoginBody = 4 * 1024;

/// Remote access to the dashboard through the VPS relay, for a phone or
/// another computer. Off unless `relay.remote_monitor` is true.
///
/// - Only requests the relay listener accepted reach it: the relay
///   hostname, proxied by Caddy over HTTPS. The local listener is never
///   exposed.
/// - Login is the bridge owner passphrase (the one the OAuth consent page
///   asks for), with the same shared failure lockout (`./bridge unlock`
///   ends it).
/// - A session is a random 256-bit token in a `__Host-` cookie; only its
///   SHA-256 is stored. It lasts as long as an OAuth refresh token, ends at
///   sign-out, and every session ends when the passphrase changes.
/// - A signed-in owner may, besides reading: submit versioned decisions and
///   exact assignment/scope/evaluation approvals in the Approval Center;
///   start a task (through `run_claude_task`, so every launch gate applies;
///   needs `monitor.allow_launch`); pause, stop or resume automation; stop
///   an execution (needs `monitor.allow_stop`); and manage MCP event
///   subscriptions. The allowlists are `MonitorApi.isRemoteOwnerControl`,
///   `MonitorApprovals.isRemoteAction` and
///   `MonitorSubscriptions.isRemoteAction`. Autonomy settings, event
///   recovery and every other change stay local; explicit viewers remain
///   read-only.
class RemoteMonitorAccess {
  RemoteMonitorAccess({
    required this.hostname,
    required this.sessionsPath,
    required this.passphrasePath,
    required this.checkOwner,
  });

  final String hostname;
  final String sessionsPath;

  /// The owner passphrase record; its fingerprint binds every session.
  final String passphrasePath;
  final OwnerCheck checkOwner;

  String get origin => 'https://$hostname';

  /// True when [req] carries a valid session and may go on to the
  /// dashboard. Otherwise the request has been answered: the login page,
  /// a login or sign-out result, a redirect to login or a 401.
  Future<bool> admit(HttpRequest req) async {
    final path = req.uri.path;
    if (req.headers.value('x-forwarded-proto') != 'https') {
      await _json(req, 403, {'error': 'https_required'});
      return false;
    }
    if (path == '/monitor/login') {
      if (req.method == 'POST') {
        await _login(req);
      } else {
        await _page(
          req,
          200,
          _loginForm('', next: _safeNext(req.uri.queryParameters['next'])),
        );
      }
      return false;
    }
    if (path == '/monitor/logout' && req.method == 'POST') {
      if (!_sameOrigin(req)) {
        await _json(req, 403, {'error': 'cross_origin'});
        return false;
      }
      _revoke(_token(req));
      req.response
        ..statusCode = 303
        ..headers.set('Location', '/monitor/login')
        ..headers.add('Set-Cookie', _cookie('', 0));
      await req.response.close();
      return false;
    }
    if (valid(_token(req))) return true;
    // Either Monitor's page (Flutter at /monitor, HTML at /monitor/html/)
    // sends a signed-out browser to sign-in; data and code get 401.
    if (const {'/monitor', '/monitor/', '/monitor/html', '/monitor/html/'}
        .contains(path)) {
      final htmlTarget = path == '/monitor/html' || path == '/monitor/html/';
      req.response
        ..statusCode = 303
        ..headers.set(
          'Location',
          htmlTarget ? '/monitor/login?next=%2Fmonitor%2Fhtml%2F' : '/monitor/login',
        );
      await req.response.close();
    } else {
      await _json(req, 401, {'error': 'login_required'});
    }
    return false;
  }

  /// Whether [token] is an unexpired session made with the current
  /// passphrase.
  bool valid(String? token) {
    if (token == null || token.isEmpty) return false;
    return _session(token) != null;
  }

  Map<String, Object?>? _session(String? token) {
    if (token == null || token.isEmpty) return null;
    final hash = sha256Hex(token),
        owner = _ownerFingerprint(),
        now = DateTime.now().toUtc();
    if (owner == null) return null;
    return _load()
        .where(
          (s) =>
              constantTimeEquals('${s['hash']}', hash) &&
              s['owner'] == owner &&
              (DateTime.tryParse('${s['expires_at']}')?.isAfter(now) ?? false),
        )
        .firstOrNull;
  }

  /// Legacy sessions were issued only after this same owner-passphrase check.
  /// An explicit viewer role never acquires owner capabilities.
  String? role(HttpRequest req) {
    final s = _session(_token(req));
    if (s == null) return null;
    return s['role'] == null || s['role'] == 'owner' ? 'owner' : 'viewer';
  }

  /// Number of sessions that are still valid (for status output).
  int get activeSessions {
    final now = DateTime.now().toUtc();
    final owner = _ownerFingerprint();
    return _load()
        .where(
          (s) =>
              s['owner'] == owner &&
              (DateTime.tryParse('${s['expires_at']}')?.isAfter(now) ?? false),
        )
        .length;
  }

  /// Ends every remote session (`./bridge monitor remote revoke-all`).
  int revokeAll() {
    final n = _load().length;
    _save(const []);
    return n;
  }

  Future<void> _login(HttpRequest req) async {
    if (!_sameOrigin(req)) {
      await _json(req, 403, {'error': 'cross_origin'});
      return;
    }
    final body = await _body(req);
    final form = body == null
        ? const <String, String>{}
        : Uri.splitQueryString(body);
    final next = _safeNext(form['next'] ?? req.uri.queryParameters['next']);
    final ok = checkOwner(form['passphrase'] ?? '');
    if (ok == null) {
      await _page(
        req,
        429,
        _loginForm(
          'Too many failed attempts. Try again in 15 minutes, or run '
          './bridge unlock on the bridge\'s Mac.',
          next: next,
        ),
      );
      return;
    }
    if (!ok) {
      await _page(
        req,
        401,
        _loginForm('The passphrase was not accepted.', next: next),
      );
      return;
    }
    final token = randomToken();
    final now = DateTime.now().toUtc();
    final expires = now.add(refreshTokenTtl);
    final kept = [
      for (final s in _load())
        if (DateTime.tryParse('${s['expires_at']}')?.isAfter(now) ?? false) s,
    ];
    _save([
      ...kept,
      {
        'hash': sha256Hex(token),
        'created_at': now.toIso8601String(),
        'role': 'owner',
        'expires_at': expires.toIso8601String(),
        'owner': _ownerFingerprint(),
      },
    ]);
    log('Remote dashboard: owner signed in through the relay.');
    req.response
      ..statusCode = 303
      ..headers.set('Location', next)
      ..headers.add('Set-Cookie', _cookie(token, refreshTokenTtl.inSeconds));
    await req.response.close();
  }

  void _revoke(String? token) {
    if (token == null) return;
    final hash = sha256Hex(token);
    _save([
      for (final s in _load())
        if (s['hash'] != hash) s,
    ]);
  }

  /// A sign-in or sign-out posted by this site's own page. With the site's
  /// `Referrer-Policy: no-referrer`, browsers send `Origin: null` on these
  /// posts, so the browser-set `Sec-Fetch-Site: same-origin` (which no
  /// other site can forge) decides; without it, only our exact Origin.
  bool _sameOrigin(HttpRequest req) {
    final site = req.headers.value('sec-fetch-site');
    final from = req.headers.value('origin');
    if (site != null) {
      return site == 'same-origin' &&
          (from == null || from == 'null' || from == origin);
    }
    return from == origin;
  }

  static String? _token(HttpRequest req) {
    for (final c in req.cookies) {
      if (c.name == remoteSessionCookie) return c.value;
    }
    return null;
  }

  static String _cookie(String value, int maxAge) =>
      '$remoteSessionCookie=$value; Path=/; Max-Age=$maxAge; Secure; '
      'HttpOnly; SameSite=Strict';

  /// Stable across the passphrase hash upgrade; changes with the passphrase.
  String? _ownerFingerprint() => OwnerPassphrase(passphrasePath).fingerprint;

  List<Map<String, Object?>> _load() {
    final f = File(sessionsPath);
    if (!f.existsSync()) return const [];
    try {
      return ((jsonDecode(f.readAsStringSync()) as Map)['sessions'] as List)
          .whereType<Map>()
          .map((m) => m.cast<String, Object?>())
          .toList();
    } catch (_) {
      return const [];
    }
  }

  void _save(List<Map<String, Object?>> sessions) =>
      writePrivateFile(sessionsPath, jsonEncode({'sessions': sessions}));

  static Future<String?> _body(HttpRequest req) async {
    final bytes = <int>[];
    await for (final chunk in req) {
      bytes.addAll(chunk);
      if (bytes.length > _maxLoginBody) return null;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _safeNext(String? raw) =>
      raw == '/monitor/html' || raw == '/monitor/html/'
      ? '/monitor/html/'
      : '/monitor';

  static String _loginForm(String error, {String next = '/monitor'}) =>
      '''<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AI Bridge Monitor sign-in</title>
<style>
body{font:16px/1.45 -apple-system,system-ui,sans-serif;margin:0;padding:24px 16px;background:#f4f5f7;color:#1c1f24}
main{max-width:420px;margin:0 auto;background:#fff;border:1px solid #e3e6ea;border-radius:10px;padding:18px}
input{font:inherit;width:100%;padding:8px;margin:8px 0 12px;box-sizing:border-box}
button{font:inherit;padding:8px 14px}.err{color:#c92a2a}
@media (prefers-color-scheme: dark){body{background:#111317;color:#e6e8eb}main{background:#1a1d22;border-color:#2b2f36}}
</style></head><body><main>
<h1 style="font-size:20px;margin-top:0">AI Bridge Monitor</h1>
<p>Remote access to the AI Bridge Monitor for your approvals, tasks, automation controls and event subscriptions. Sign in with the bridge owner passphrase.</p>
${error.isEmpty ? '' : '<p class="err">$error</p>'}
<form method="post" action="/monitor/login">
${next == '/monitor/html/' ? '<input type="hidden" name="next" value="/monitor/html/">' : ''}
<label>Bridge owner passphrase
<input type="password" name="passphrase" autocomplete="current-password" autofocus required></label>
<button type="submit">Sign in</button>
</form></main></body></html>''';

  static Future<void> _page(HttpRequest req, int status, String html) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', 'text/html; charset=utf-8')
      ..headers.set(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; "
            "frame-ancestors 'none'; base-uri 'none'",
      )
      ..add(utf8.encode(html));
    await req.response.close();
  }

  static Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', 'application/json; charset=utf-8')
      ..add(utf8.encode(jsonEncode(body)));
    await req.response.close();
  }
}
