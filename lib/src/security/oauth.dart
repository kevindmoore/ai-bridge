import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../log.dart';
import 'secrets.dart';

const oauthScope = 'claude.bridge';
const accessTokenTtl = Duration(hours: 1);
const refreshTokenTtl = Duration(days: 30);
const _codeTtl = Duration(minutes: 5);
const _consentTtl = Duration(minutes: 10);
const _maxFailures = 5;
const _lockout = Duration(minutes: 15);

/// Limits on dynamic client registration, which anyone who reaches the
/// tunnel may call: the store is rewritten on each registration and re-read
/// on every `/mcp` request, so it must stay small.
const maxRedirectUrisPerClient = 5;
const maxRedirectUriBytes = 512;

/// A registered client that never completed authorization (no code was ever
/// exchanged for tokens) is removed after this long.
const unauthorizedClientTtl = Duration(hours: 24);

/// Authorization requests waiting on the consent page, held in memory.
const maxPendingConsents = 64;

/// The file `./bridge unlock` writes: the running server drops every
/// passphrase failure and registration counted before its time.
String oauthUnlockPath(String stateDir) => '$stateDir/oauth_unlock.json';

class _PendingConsent {
  _PendingConsent(this.params, this.created);
  final Map<String, String> params;
  final DateTime created;
}

class _AuthCode {
  _AuthCode(
    this.clientId,
    this.redirectUri,
    this.challenge,
    this.scope,
    this.resource,
    this.expires,
  );
  final String clientId, redirectUri, challenge, scope;
  final String? resource;
  final DateTime expires;
}

class TokenInfo {
  TokenInfo(this.clientId, this.scope, this.expires);
  final String clientId;
  final String scope;
  final DateTime expires;
}

/// Minimal OAuth 2.1 authorization server for a single owner.
///
/// Supports what ChatGPT's custom MCP connector needs: RFC 9728 protected
/// resource metadata, RFC 8414 server metadata, RFC 7591 dynamic client
/// registration (redirect URIs restricted to an allowlist), authorization
/// code + PKCE S256, refresh-token rotation and RFC 9207 `iss`. Approval
/// requires the owner passphrase on the consent page. Only SHA-256 hashes of
/// tokens are stored.
class OAuthServer {
  OAuthServer({
    required this.storePath,
    required this.passphrase,
    required this.allowedRedirectPrefixes,
    String? unlockPath,
    this.maxClients = 50,
    this.maxRegistrationsPerWindow = 10,
    this.registrationWindow = const Duration(minutes: 10),
  }) : unlockPath = unlockPath ?? oauthUnlockPath(File(storePath).parent.path) {
    _load();
  }

  final String storePath;
  final OwnerPassphrase passphrase;
  final List<String> allowedRedirectPrefixes;

  /// See [oauthUnlockPath]; written only by the local `./bridge unlock`.
  final String unlockPath;

  /// Registered clients kept at most. A new registration first replaces the
  /// oldest client that holds no live token (never-authorized ones first);
  /// clients holding live tokens are never replaced.
  final int maxClients;

  /// Registrations accepted per [registrationWindow], from anyone (requests
  /// through the tunnel carry no trustworthy client address).
  final int maxRegistrationsPerWindow;
  final Duration registrationWindow;
  final List<DateTime> _registrations = [];

  Map<String, Map<String, Object?>> _clients = {};
  Map<String, Map<String, Object?>> _access = {};
  Map<String, Map<String, Object?>> _refresh = {};
  final Map<String, _PendingConsent> _consents = {};

  /// Approved consent requests and the redirect they produced, so a repeated
  /// submission (double click, browser resubmit) gets the same redirect
  /// instead of an "expired" page that strands the first one.
  final Map<String, (String, Map<String, String>, DateTime)> _approved = {};
  final Map<String, _AuthCode> _codes = {};
  final List<DateTime> _failures = [];

  /// Read the atomic store on each authorization check. File timestamps
  /// can repeat across writes; revocation must not depend on their precision.
  void _reloadIfChanged() => _load();

  void _load() {
    final f = File(storePath);
    if (!f.existsSync()) {
      _clients.clear(); _access.clear(); _refresh.clear();
      _codes.clear(); _consents.clear(); _approved.clear();
      return;
    }
    final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    Map<String, Map<String, Object?>> m(String k) => ((j[k] as Map?) ?? {}).map(
      (key, v) => MapEntry(key as String, Map<String, Object?>.from(v as Map)),
    );
    _clients = m('clients');
    _access = m('access_tokens');
    _refresh = m('refresh_tokens');
    _codes.removeWhere((_, code) => !_clients.containsKey(code.clientId));
    _consents.removeWhere((_, consent) => !_clients.containsKey(consent.params['client_id']));
    if (_clients.isEmpty) _approved.clear();
  }

  bool _liveToken(Map<String, Object?> t, DateTime now) =>
      DateTime.parse(t['expires'] as String).isAfter(now);

  /// Whether [clientId] holds an unexpired access or refresh token, or an
  /// unexpired authorization code waiting to be exchanged.
  bool _clientInUse(String clientId, DateTime now) =>
      _access.values.any(
        (t) => t['client_id'] == clientId && _liveToken(t, now),
      ) ||
      _refresh.values.any(
        (t) => t['client_id'] == clientId && _liveToken(t, now),
      ) ||
      _codes.values.any((c) => c.clientId == clientId && c.expires.isAfter(now));

  /// Removes clients that never completed authorization within
  /// [unauthorizedClientTtl]. A client in use is never removed.
  void _expireClients(DateTime now) {
    _codes.removeWhere((_, c) => !c.expires.isAfter(now));
    final cutoff = now.subtract(unauthorizedClientTtl);
    _clients.removeWhere((id, c) {
      if (c['authorized_at'] != null || _clientInUse(id, now)) return false;
      final created = DateTime.tryParse('${c['created']}');
      return created == null || created.isBefore(cutoff);
    });
  }

  void _save() {
    final now = DateTime.now().toUtc();
    _access.removeWhere((_, t) => !_liveToken(t, now));
    _refresh.removeWhere((_, t) => !_liveToken(t, now));
    _expireClients(now);
    writePrivateFile(
      storePath,
      const JsonEncoder.withIndent('  ').convert({
        'clients': _clients,
        'access_tokens': _access,
        'refresh_tokens': _refresh,
      }),
    );
  }

  // ---- Metadata -----------------------------------------------------------

  Map<String, Object?> protectedResourceMetadata(String base) => {
    'resource': '$base/mcp',
    'authorization_servers': [base],
    'scopes_supported': [oauthScope, 'offline_access'],
    'bearer_methods_supported': ['header'],
    'resource_name': 'ChatGPT ↔ AI Bridge',
  };

  Map<String, Object?> authorizationServerMetadata(String base) => {
    'issuer': base,
    'authorization_endpoint': '$base/oauth/authorize',
    'token_endpoint': '$base/oauth/token',
    'registration_endpoint': '$base/oauth/register',
    'revocation_endpoint': '$base/oauth/revoke',
    'response_types_supported': ['code'],
    'grant_types_supported': ['authorization_code', 'refresh_token'],
    'code_challenge_methods_supported': ['S256'],
    'token_endpoint_auth_methods_supported': ['none'],
    'scopes_supported': [oauthScope, 'offline_access'],
    'authorization_response_iss_parameter_supported': true,
  };

  // ---- Token validation ---------------------------------------------------

  /// 'valid', 'expired' or 'unknown' (revoked, purged or never issued).
  String tokenStatus(String token) {
    _reloadIfChanged();
    final t = _access[sha256Hex(token)];
    if (t == null) return 'unknown';
    final expires = DateTime.parse(t['expires'] as String);
    return expires.isBefore(DateTime.now().toUtc()) ? 'expired' : 'valid';
  }

  String clientName(String clientId) =>
      (_clients[clientId]?['client_name'] as String?) ?? clientId;

  DateTime? _lastCodeExchangeAt, _lastRefreshOkAt, _lastRefreshFailAt;

  /// Token lifecycle facts for diagnostics (counts and times only).
  Map<String, Object?> diagnostics() {
    _reloadIfChanged();
    final now = DateTime.now().toUtc();
    bool live(Map<String, Object?> t) =>
        DateTime.parse(t['expires'] as String).isAfter(now);
    final refresh = _refresh.values.where(live).toList();
    final newestRefresh = refresh.isEmpty
        ? null
        : refresh
              .map((t) => DateTime.parse(t['expires'] as String))
              .reduce((a, b) => a.isAfter(b) ? a : b);
    return {
      'registered_clients': _clients.length,
      'live_access_tokens': _access.values.where(live).length,
      'live_refresh_tokens': refresh.length,
      'newest_refresh_token_expires': newestRefresh?.toIso8601String(),
      'last_authorization_at': _lastCodeExchangeAt?.toIso8601String(),
      'last_refresh_ok_at': _lastRefreshOkAt?.toIso8601String(),
      'last_refresh_failure_at': _lastRefreshFailAt?.toIso8601String(),
    };
  }

  TokenInfo? validateAccessToken(String token) {
    _reloadIfChanged();
    final t = _access[sha256Hex(token)];
    if (t == null) return null;
    final expires = DateTime.parse(t['expires'] as String);
    if (expires.isBefore(DateTime.now().toUtc())) return null;
    return TokenInfo(t['client_id'] as String, t['scope'] as String, expires);
  }

  /// Mints an access token directly (local `issue-token` command, tests).
  String issueLocalToken(Duration ttl) {
    _reloadIfChanged();
    final token = randomToken();
    _access[sha256Hex(token)] = {
      'client_id': 'local-cli',
      'scope': oauthScope,
      'expires': DateTime.now().toUtc().add(ttl).toIso8601String(),
    };
    _save();
    return token;
  }

  void revokeAll() {
    _codes.clear(); _consents.clear(); _approved.clear();
    _access.clear();
    _refresh.clear();
    _clients.clear();
    _save();
  }

  // ---- Endpoints ----------------------------------------------------------

  Future<void> handleRegister(HttpRequest req, String body) async {
    _reloadIfChanged();
    if (_registrationLimited()) {
      log('Refused OAuth client registration: rate limit reached.');
      req.response.headers.set(
        'Retry-After',
        '${registrationWindow.inSeconds}',
      );
      return _json(
        req,
        429,
        _err(
          'temporarily_unavailable',
          'Too many client registrations. Try again later.',
        ),
      );
    }
    final Object? j;
    try {
      j = jsonDecode(body);
    } on FormatException {
      return _json(
        req,
        400,
        _err('invalid_client_metadata', 'Body must be JSON.'),
      );
    }
    if (j is! Map) {
      return _json(
        req,
        400,
        _err('invalid_client_metadata', 'Body must be an object.'),
      );
    }
    final rawUris = j['redirect_uris'];
    if (rawUris is! List) {
      return _json(
        req,
        400,
        _err('invalid_redirect_uri', 'redirect_uris must be an array of URIs.'),
      );
    }
    final uris = rawUris.whereType<String>().toList();
    if (uris.isEmpty || uris.length != rawUris.length) {
      return _json(
        req,
        400,
        _err('invalid_redirect_uri', 'redirect_uris required.'),
      );
    }
    if (uris.length > maxRedirectUrisPerClient) {
      return _json(
        req,
        400,
        _err(
          'invalid_redirect_uri',
          'At most $maxRedirectUrisPerClient redirect_uris per client.',
        ),
      );
    }
    for (final u in uris) {
      if (utf8.encode(u).length > maxRedirectUriBytes) {
        log('Rejected client registration with an oversized redirect URI.');
        return _json(
          req,
          400,
          _err(
            'invalid_redirect_uri',
            'A redirect URI may be at most $maxRedirectUriBytes bytes.',
          ),
        );
      }
      if (!_redirectAllowed(u)) {
        log('Rejected client registration with redirect URI $u');
        return _json(
          req,
          400,
          _err(
            'invalid_redirect_uri',
            'Redirect URI not allowed by this bridge: $u',
          ),
        );
      }
    }
    final rawName = j['client_name'];
    if (rawName != null && rawName is! String) {
      return _json(
        req,
        400,
        _err('invalid_client_metadata', 'client_name must be a string.'),
      );
    }
    final now = DateTime.now().toUtc();
    _expireClients(now);
    if (!_makeRoomForClient(now)) {
      log('Refused OAuth client registration: $maxClients clients in use.');
      return _json(
        req,
        429,
        _err(
          'temporarily_unavailable',
          'This bridge has no room for another client. The owner can '
              'disconnect clients with ./bridge revoke-all.',
        ),
      );
    }
    _registrations.add(now);
    final clientId = 'client_${randomToken(16)}';
    var name = rawName ?? 'unnamed client';
    if (name.length > 100) name = name.substring(0, 100);
    _clients[clientId] = {
      'client_name': name,
      'redirect_uris': uris,
      'created': now.toIso8601String(),
    };
    _save();
    log('Registered OAuth client $clientId ($name).');
    return _json(req, 201, {
      'client_id': clientId,
      'client_name': _clients[clientId]!['client_name'],
      'redirect_uris': uris,
      'grant_types': ['authorization_code', 'refresh_token'],
      'response_types': ['code'],
      'token_endpoint_auth_method': 'none',
      'client_id_issued_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    });
  }

  /// Ensures there is room for one more client: removes the oldest clients
  /// not in use (never-authorized ones first) until fewer than [maxClients]
  /// remain. False when every remaining client is in use.
  bool _makeRoomForClient(DateTime now) {
    if (_clients.length < maxClients) return true;
    final replaceable =
        _clients.entries.where((e) => !_clientInUse(e.key, now)).toList()
          ..sort((a, b) {
            final authorized = (a.value['authorized_at'] != null ? 1 : 0)
                .compareTo(b.value['authorized_at'] != null ? 1 : 0);
            if (authorized != 0) return authorized;
            final epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
            final ca = DateTime.tryParse('${a.value['created']}') ?? epoch;
            final cb = DateTime.tryParse('${b.value['created']}') ?? epoch;
            return ca.compareTo(cb);
          });
    for (final e in replaceable) {
      if (_clients.length < maxClients) break;
      _clients.remove(e.key);
      _consents.removeWhere((_, c) => c.params['client_id'] == e.key);
      log('Removed OAuth client ${e.key} (not in use) to make room.');
    }
    return _clients.length < maxClients;
  }

  bool _registrationLimited() {
    final cutoff = DateTime.now().toUtc().subtract(registrationWindow);
    final cleared = _unlockedAt();
    _registrations.removeWhere(
      (t) => t.isBefore(cutoff) || (cleared != null && !t.isAfter(cleared)),
    );
    return _registrations.length >= maxRegistrationsPerWindow;
  }

  bool _redirectAllowed(String uri) {
    final parsed = Uri.tryParse(uri);
    if (parsed == null || parsed.fragment.isNotEmpty) return false;
    // A prefix match alone would accept "http://localhost:1@evil.test/": no
    // redirect may carry credentials, and plain http only reaches loopback.
    if (parsed.userInfo.isNotEmpty) return false;
    if (parsed.scheme == 'http' &&
        !const {'localhost', '127.0.0.1', '[::1]', '::1'}.contains(parsed.host)) {
      return false;
    }
    return allowedRedirectPrefixes.any(uri.startsWith);
  }

  Future<void> handleAuthorizeGet(HttpRequest req, String base) async {
    _reloadIfChanged();
    final q = req.uri.queryParameters;
    final client = _clients[q['client_id']];
    final redirect = q['redirect_uri'];
    if (client == null) {
      return _html(
        req,
        400,
        _page(
          'Unknown client',
          '<p>This client is not registered with the bridge.</p>',
        ),
      );
    }
    final uris = (client['redirect_uris'] as List).cast<String>();
    if (redirect == null || !uris.contains(redirect)) {
      return _html(
        req,
        400,
        _page(
          'Invalid redirect',
          '<p>The redirect URI does not match the registered client.</p>',
        ),
      );
    }
    String? problem;
    if (q['response_type'] != 'code') problem = 'unsupported_response_type';
    if (q['code_challenge_method'] != 'S256' ||
        (q['code_challenge'] ?? '').length < 43) {
      problem = 'invalid_request';
    }
    if (problem != null) {
      return _redirect(req, redirect, {
        'error': problem,
        'error_description': 'PKCE S256 and response_type=code are required.',
        if (q['state'] != null) 'state': q['state']!,
        'iss': base,
      });
    }
    _expireConsents();
    // Anyone with a registered client can open this page: keep at most
    // [maxPendingConsents] requests, dropping the oldest.
    while (_consents.length >= maxPendingConsents) {
      _consents.remove(_consents.keys.first);
    }
    final requestId = randomToken(24);
    _consents[requestId] = _PendingConsent({
      for (final k in const [
        'client_id',
        'redirect_uri',
        'state',
        'code_challenge',
        'resource',
      ])
        if (q[k] != null) k: q[k]!,
    }, DateTime.now().toUtc());
    final host = Uri.parse(redirect).host;
    final locked = _lockedOut();
    final body =
        '''
<p><strong>${_esc(client['client_name'] as String)}</strong> wants to use your
ChatGPT ↔ AI Bridge. Approving lets it read STATUS.md and project
context and <strong>start Claude Code tasks that edit your approved
projects</strong>.</p>
<p class="muted">Client ID: <code>${_esc(q['client_id']!)}</code><br>
Registered: ${_esc(_registeredText(client['created']))}<br>
Redirects to: ${_esc(host)}</p>
<p class="muted">Approve only a client you connected yourself just now. If
this client was registered before you started connecting, choose Deny.</p>
${locked ? '<p class="err">Too many failed attempts. Try again in 15 minutes, or run <code>./bridge unlock</code> on the bridge\'s Mac.</p>' : ''}
<form method="post" action="/oauth/authorize">
  <input type="hidden" name="request_id" value="$requestId">
  <label>Bridge owner passphrase
    <input type="password" name="passphrase" autocomplete="current-password" autofocus required>
  </label>
  <div class="row">
    <button type="submit" name="decision" value="approve">Approve</button>
    <button type="submit" name="decision" value="deny" class="secondary">Deny</button>
  </div>
</form>''';
    return _html(req, 200, _page('Authorize access', body));
  }

  Future<void> handleAuthorizePost(
    HttpRequest req,
    String body,
    String base,
  ) async {
    _reloadIfChanged();
    final form = Uri.splitQueryString(body);
    _expireConsents();
    final done = _approved[form['request_id']];
    if (done != null && done.$3.isAfter(DateTime.now().toUtc())) {
      log('Repeated consent submission; re-sending the same redirect.');
      return _redirect(req, done.$1, done.$2);
    }
    final pending = _consents[form['request_id']];
    if (pending == null) {
      return _html(
        req,
        400,
        _page(
          'Expired',
          '<p>This authorization request expired. Start again from ChatGPT.</p>',
        ),
      );
    }
    final q = pending.params;
    final redirect = q['redirect_uri']!;
    final state = q['state'];
    if (form['decision'] != 'approve') {
      _consents.remove(form['request_id']);
      return _redirect(req, redirect, {
        'error': 'access_denied',
        'state': ?state,
        'iss': base,
      });
    }
    if (_lockedOut()) {
      return _html(
        req,
        429,
        _page(
          'Locked',
          '<p class="err">Too many failed attempts. Try again in 15 '
              'minutes, or run <code>./bridge unlock</code> on the '
              'bridge\'s Mac.</p>',
        ),
      );
    }
    if (!passphrase.verify(form['passphrase'] ?? '')) {
      _failures.add(DateTime.now().toUtc());
      log(
        'OAuth consent: wrong passphrase (${_recentFailures()} recent failures).',
      );
      return _html(
        req,
        401,
        _page(
          'Wrong passphrase',
          '<p class="err">The passphrase was not accepted. Go back and try again.</p>',
        ),
      );
    }
    _consents.remove(form['request_id']);
    final code = randomToken();
    _codes[sha256Hex(code)] = _AuthCode(
      q['client_id']!,
      redirect,
      q['code_challenge']!,
      oauthScope,
      q['resource'],
      DateTime.now().toUtc().add(_codeTtl),
    );
    log('OAuth consent approved for client ${q['client_id']}.');
    final params = {'code': code, 'state': ?state, 'iss': base};
    _approved[form['request_id']!] = (
      redirect,
      params,
      DateTime.now().toUtc().add(_codeTtl),
    );
    return _redirect(req, redirect, params);
  }

  Future<void> handleToken(HttpRequest req, String body) async {
    _reloadIfChanged();
    final f = Uri.splitQueryString(body);
    switch (f['grant_type']) {
      case 'authorization_code':
        final entry = _codes.remove(sha256Hex(f['code'] ?? ''));
        if (entry == null || entry.expires.isBefore(DateTime.now().toUtc())) {
          return _json(
            req,
            400,
            _err('invalid_grant', 'Unknown or expired code.'),
          );
        }
        if (entry.clientId != f['client_id'] ||
            entry.redirectUri != f['redirect_uri']) {
          return _json(
            req,
            400,
            _err('invalid_grant', 'Client or redirect mismatch.'),
          );
        }
        final verifier = f['code_verifier'] ?? '';
        final computed = base64Url
            .encode(sha256.convert(ascii.encode(verifier)).bytes)
            .replaceAll('=', '');
        if (verifier.length < 43 ||
            !constantTimeEquals(computed, entry.challenge)) {
          return _json(
            req,
            400,
            _err('invalid_grant', 'PKCE verification failed.'),
          );
        }
        _lastCodeExchangeAt = DateTime.now().toUtc();
        // Authorization completed: the client no longer expires unused.
        _clients[entry.clientId]?['authorized_at'] ??= _lastCodeExchangeAt!
            .toIso8601String();
        return _json(req, 200, _issue(entry.clientId));
      case 'refresh_token':
        final key = sha256Hex(f['refresh_token'] ?? '');
        final t = _refresh[key];
        if (t == null ||
            DateTime.parse(
              t['expires'] as String,
            ).isBefore(DateTime.now().toUtc()) ||
            (f['client_id'] != null && f['client_id'] != t['client_id'])) {
          _lastRefreshFailAt = DateTime.now().toUtc();
          log('OAuth refresh rejected (unknown or expired refresh token).');
          return _json(
            req,
            400,
            _err('invalid_grant', 'Unknown or expired refresh token.'),
          );
        }
        _refresh.remove(key);
        _lastRefreshOkAt = DateTime.now().toUtc();
        // A client from before authorized_at was recorded.
        _clients[t['client_id']]?['authorized_at'] ??= _lastRefreshOkAt!
            .toIso8601String();
        return _json(req, 200, _issue(t['client_id'] as String));
      default:
        return _json(
          req,
          400,
          _err('unsupported_grant_type', 'Unsupported grant_type.'),
        );
    }
  }

  Future<void> handleRevoke(HttpRequest req, String body) async {
    _reloadIfChanged();
    final token = Uri.splitQueryString(body)['token'] ?? '';
    final key = sha256Hex(token);
    _access.remove(key);
    _refresh.remove(key);
    _save();
    req.response.statusCode = 200;
    await req.response.close();
  }

  Map<String, Object?> _issue(String clientId) {
    final access = randomToken(), refresh = randomToken();
    final now = DateTime.now().toUtc();
    _access[sha256Hex(access)] = {
      'client_id': clientId,
      'scope': oauthScope,
      'expires': now.add(accessTokenTtl).toIso8601String(),
    };
    _refresh[sha256Hex(refresh)] = {
      'client_id': clientId,
      'scope': oauthScope,
      'expires': now.add(refreshTokenTtl).toIso8601String(),
    };
    _save();
    log('Issued tokens for client $clientId.');
    return {
      'access_token': access,
      'token_type': 'Bearer',
      'expires_in': accessTokenTtl.inSeconds,
      'refresh_token': refresh,
      'scope': oauthScope,
    };
  }

  int _recentFailures() {
    final cutoff = DateTime.now().toUtc().subtract(_lockout);
    final cleared = _unlockedAt();
    _failures.removeWhere(
      (t) => t.isBefore(cutoff) || (cleared != null && !t.isAfter(cleared)),
    );
    return _failures.length;
  }

  /// Five wrong passphrases within 15 minutes, from anyone, lock the
  /// consent page and the remote dashboard sign-in for everyone. Requests
  /// through the tunnel carry no trustworthy client address, so the count
  /// is global; `./bridge unlock` ([unlock]) on the Mac ends it early.
  bool _lockedOut() => _recentFailures() >= _maxFailures;

  /// When `./bridge unlock` last ran, or null.
  DateTime? _unlockedAt() {
    try {
      final f = File(unlockPath);
      if (!f.existsSync()) return null;
      final j = jsonDecode(f.readAsStringSync());
      return j is Map ? DateTime.tryParse('${j['unlocked_at']}') : null;
    } on Object {
      return null; // Unreadable or being replaced: nothing is cleared.
    }
  }

  /// Clears the passphrase lockout and the registration rate limit, for the
  /// running server too: it drops every failure and registration counted
  /// before this moment at its next check. Local only: it writes a file in
  /// the private state directory, and no network endpoint calls it.
  void unlock() => writePrivateFile(
    unlockPath,
    jsonEncode({'unlocked_at': DateTime.now().toUtc().toIso8601String()}),
  );

  /// The owner passphrase check for other login pages (the remote
  /// dashboard). It shares the consent page's failure count and lockout,
  /// so a second login surface adds no extra guesses. Null while locked.
  bool? verifyOwner(String candidate, {required String surface}) {
    if (_lockedOut()) return null;
    if (passphrase.verify(candidate)) return true;
    _failures.add(DateTime.now().toUtc());
    log('$surface: wrong passphrase (${_recentFailures()} recent failures).');
    return false;
  }

  void _expireConsents() {
    final cutoff = DateTime.now().toUtc().subtract(_consentTtl);
    _consents.removeWhere((_, c) => c.created.isBefore(cutoff));
    _approved.removeWhere((_, a) => a.$3.isBefore(DateTime.now().toUtc()));
    _codes.removeWhere((_, c) => c.expires.isBefore(DateTime.now().toUtc()));
  }

  static Map<String, Object?> _err(String code, String description) => {
    'error': code,
    'error_description': description,
  };

  static Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..headers.set('Cache-Control', 'no-store')
      ..write(jsonEncode(body));
    await req.response.close();
  }

  static Future<void> _redirect(
    HttpRequest req,
    String uri,
    Map<String, String> params,
  ) async {
    final target = Uri.parse(uri);
    final merged = {...target.queryParameters, ...params};
    req.response
      ..statusCode = 302
      ..headers.set(
        'Location',
        target.replace(queryParameters: merged).toString(),
      )
      ..headers.set('Cache-Control', 'no-store');
    await req.response.close();
  }

  /// `form-action` must also cover the redirect that follows the consent
  /// form, otherwise the browser blocks the hop back to ChatGPT.
  String get _formActionSources {
    final origins = <String>{"'self'"};
    for (final prefix in allowedRedirectPrefixes) {
      // A loopback prefix with no port ("http://localhost:") covers every
      // port, but its origin would mean port 80 only, so the browser would
      // block the hop back to the CLI's callback (e.g. localhost:56150).
      final anyPort = RegExp(r'^(https?://[^/:@]+):$').firstMatch(prefix);
      if (anyPort != null) {
        origins.add('${anyPort.group(1)}:*');
        continue;
      }
      final uri = Uri.tryParse(prefix);
      if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
        origins.add(uri.origin);
      }
    }
    return origins.join(' ');
  }

  Future<void> _html(HttpRequest req, int status, String html) async {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.html
      ..headers.set('Cache-Control', 'no-store')
      ..headers.set('X-Frame-Options', 'DENY')
      ..headers.set(
        'Content-Security-Policy',
        "default-src 'none'; style-src 'unsafe-inline'; "
            "form-action $_formActionSources; frame-ancestors 'none'",
      )
      ..headers.set('Referrer-Policy', 'no-referrer')
      ..write(html);
    await req.response.close();
  }

  static String _page(String title, String body) =>
      '''
<!doctype html><html><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${_esc(title)} · AI Bridge</title>
<style>
body{font:16px/1.5 -apple-system,system-ui,sans-serif;max-width:32rem;margin:3rem auto;padding:0 1rem;color:#1d1d1f;background:#fafafa}
h1{font-size:1.3rem} .muted{color:#666;font-size:.9rem} .err{color:#b00020}
label{display:block;margin:1rem 0} input[type=password]{display:block;width:100%;padding:.5rem;font-size:1rem;margin-top:.3rem;box-sizing:border-box}
.row{display:flex;gap:.5rem} button{padding:.5rem 1rem;font-size:1rem;border-radius:6px;border:1px solid #333;background:#1d1d1f;color:#fff;cursor:pointer}
button.secondary{background:#fff;color:#1d1d1f}
@media (prefers-color-scheme: dark){body{background:#111;color:#eee}.muted{color:#aaa}button.secondary{background:#222;color:#eee}}
</style></head><body><h1>${_esc(title)}</h1>$body</body></html>''';

  /// "2026-12-08 16:20 UTC (3 minutes ago)", so a client registered long
  /// before the owner started connecting stands out.
  static String _registeredText(Object? created) {
    final at = DateTime.tryParse('$created')?.toUtc();
    if (at == null) return 'unknown';
    String two(int n) => n.toString().padLeft(2, '0');
    final age = DateTime.now().toUtc().difference(at);
    String ago(int n, String unit) => '$n $unit${n == 1 ? '' : 's'} ago';
    final relative = age.inMinutes < 1
        ? 'just now'
        : age.inHours < 1
        ? ago(age.inMinutes, 'minute')
        : age.inDays < 1
        ? ago(age.inHours, 'hour')
        : ago(age.inDays, 'day');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)} UTC ($relative)';
  }

  static String _esc(String s) => s
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}
