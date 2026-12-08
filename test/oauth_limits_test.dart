import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'support.dart';

const _pass = 'oauth limits passphrase';
const _redirect = 'https://chatgpt.com/connector_platform_oauth_redirect';
final _verifier = 'v' * 64;
final _challenge = base64Url
    .encode(sha256.convert(ascii.encode(_verifier)).bytes)
    .replaceAll('=', '');

/// Dynamic client registration is open to anyone who reaches the tunnel, so
/// it is bounded: redirect URIs per client and bytes per URI, registrations
/// per window, total clients, unauthorized-client lifetime and pending
/// consents. The passphrase lockout is global and `./bridge unlock` ends it.
void main() {
  late TestProject tp;
  late String stateDir;
  late OAuthServer oauth;
  late BridgeHttpServer server;
  late ExecutionManager manager;
  late HttpClient client;
  late OwnerPassphrase passphrase;
  late Directory passDir;

  setUpAll(() {
    // One PBKDF2 hash for the whole file (each costs most of a second).
    passDir = Directory.systemTemp.createTempSync('oauth-limits-pass-');
    passphrase = OwnerPassphrase('${passDir.path}/owner.json')..set(_pass);
  });
  tearDownAll(() => passDir.deleteSync(recursive: true));

  late String storePath;

  Future<void> start({int maxClients = 50, int maxRegistrations = 10}) async {
    oauth = OAuthServer(
      storePath: storePath,
      passphrase: passphrase,
      allowedRedirectPrefixes: const [_redirect],
      maxClients: maxClients,
      maxRegistrationsPerWindow: maxRegistrations,
    );
    final config = tp.config(executable: fakeClaudePath);
    manager = ExecutionManager(config);
    await manager.init();
    server = BridgeHttpServer(
      config: config,
      mcp: McpProtocol(BridgeTools(config, manager)),
      oauth: oauth,
    );
    await server.start();
  }

  setUp(() {
    tp = TestProject.create();
    stateDir = tp.stateDir;
    storePath = '$stateDir/oauth_store.json';
    Directory(stateDir).createSync(recursive: true);
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    manager.dispose();
    await server.close();
    tp.dispose();
  });

  Future<(int, HttpHeaders, String)> send(
    String method,
    String path, {
    String? json,
    String? form,
  }) async {
    final req = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.port}$path'),
    );
    req.followRedirects = false;
    if (json != null) {
      req.headers.contentType = ContentType.json;
      req.write(json);
    }
    if (form != null) {
      req.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      req.write(form);
    }
    final res = await req.close();
    return (
      res.statusCode,
      res.headers,
      await res.transform(utf8.decoder).join(),
    );
  }

  Future<(int, Map<String, Object?>, HttpHeaders)> register({
    List<String> uris = const [_redirect],
    String name = 'ChatGPT',
  }) async {
    final r = await send(
      'POST',
      '/oauth/register',
      json: jsonEncode({'client_name': name, 'redirect_uris': uris}),
    );
    return (r.$1, (jsonDecode(r.$3) as Map).cast<String, Object?>(), r.$2);
  }

  Future<String> registered() async {
    final r = await register();
    expect(r.$1, 201, reason: '${r.$2}');
    return r.$2['client_id'] as String;
  }

  Map<String, Object?> store() =>
      (jsonDecode(File(storePath).readAsStringSync()) as Map)
          .cast<String, Object?>();
  Map<String, Object?> clients() =>
      (store()['clients'] as Map).cast<String, Object?>();

  /// The consent page for [clientId]: (status, html, request id).
  Future<(int, String, String?)> consentPage(String clientId) async {
    final q = Uri(
      queryParameters: {
        'client_id': clientId,
        'redirect_uri': _redirect,
        'response_type': 'code',
        'code_challenge': _challenge,
        'code_challenge_method': 'S256',
        'state': 'st',
      },
    ).query;
    final r = await send('GET', '/oauth/authorize?$q');
    final id = RegExp(r'name="request_id" value="([^"]+)"').firstMatch(r.$3);
    return (r.$1, r.$3, id?.group(1));
  }

  Future<(int, String?, String)> decide(
    String requestId, {
    String decision = 'approve',
    String passphrase = _pass,
  }) async {
    final r = await send(
      'POST',
      '/oauth/authorize',
      form: Uri(
        queryParameters: {
          'request_id': requestId,
          'decision': decision,
          'passphrase': passphrase,
        },
      ).query,
    );
    return (r.$1, r.$2.value('location'), r.$3);
  }

  /// Consent with the passphrase and the code exchange, as ChatGPT does.
  Future<Map<String, Object?>> authorize(String clientId) async {
    final (_, _, requestId) = await consentPage(clientId);
    final (status, location, _) = await decide(requestId!);
    expect(status, 302);
    final code = Uri.parse(location!).queryParameters['code']!;
    final r = await send(
      'POST',
      '/oauth/token',
      form: Uri(
        queryParameters: {
          'grant_type': 'authorization_code',
          'code': code,
          'client_id': clientId,
          'redirect_uri': _redirect,
          'code_verifier': _verifier,
        },
      ).query,
    );
    expect(r.$1, 200, reason: r.$3);
    return (jsonDecode(r.$3) as Map).cast<String, Object?>();
  }

  group('registration', () {
    test('at most $maxRedirectUrisPerClient redirect_uris per client and '
        '$maxRedirectUriBytes bytes per URI; a refused one stores nothing', () async {
      await start();
      String sized(int bytes) => '$_redirect?p=${'x' * (bytes - _redirect.length - 3)}';
      expect(utf8.encode(sized(maxRedirectUriBytes)).length, maxRedirectUriBytes);

      final tooMany = await register(
        uris: List.filled(maxRedirectUrisPerClient + 1, _redirect),
      );
      expect(tooMany.$1, 400);
      expect(tooMany.$2['error'], 'invalid_redirect_uri');
      final tooLong = await register(uris: [sized(maxRedirectUriBytes + 1)]);
      expect(tooLong.$1, 400);
      expect(tooLong.$2['error_description'], contains('$maxRedirectUriBytes bytes'));
      expect(File(storePath).existsSync(), isFalse);

      final atLimit = await register(
        uris: List.filled(maxRedirectUrisPerClient, sized(maxRedirectUriBytes)),
      );
      expect(atLimit.$1, 201);
      expect(clients(), hasLength(1));
    });

    test('is rate limited for everyone; ./bridge unlock clears the limit',
        () async {
      await start(maxRegistrations: 3);
      for (var i = 0; i < 3; i++) {
        await registered();
      }
      final limited = await register();
      expect(limited.$1, 429);
      expect(limited.$2['error'], 'temporarily_unavailable');
      expect(limited.$3.value('retry-after'), '600');
      expect(clients(), hasLength(3));

      oauth.unlock();
      await registered();
      expect(clients(), hasLength(4));
    });

    test('the client count is capped: the oldest client not in use is '
        'replaced, never-authorized ones first, and an authorized client '
        'holding tokens is kept', () async {
      await start(maxClients: 3);
      final authorized = await registered();
      final tokens = await authorize(authorized);
      final pendingOld = await registered();
      final pendingNew = await registered();

      final fourth = await registered();
      expect(clients().keys, unorderedEquals([authorized, pendingNew, fourth]));
      expect(
        oauth.validateAccessToken(tokens['access_token'] as String),
        isNotNull,
      );
      expect(clients().keys, isNot(contains(pendingOld)));
    });

    test('when every client holds live tokens, a new one is refused and '
        'nothing is removed', () async {
      final now = DateTime.now().toUtc();
      String at(Duration d) => now.add(d).toIso8601String();
      File(storePath).writeAsStringSync(jsonEncode({
        'clients': {
          for (final id in ['client_a', 'client_b'])
            id: {
              'client_name': id,
              'redirect_uris': [_redirect],
              'created': at(const Duration(days: -3)),
            },
        },
        'access_tokens': {},
        'refresh_tokens': {
          for (final id in ['client_a', 'client_b'])
            sha256Hex('refresh-$id'): {
              'client_id': id,
              'scope': oauthScope,
              'expires': at(const Duration(days: 20)),
            },
        },
      }));
      await start(maxClients: 2);
      final refused = await register();
      expect(refused.$1, 429);
      expect(refused.$2['error_description'], contains('revoke-all'));
      expect(clients().keys, unorderedEquals(['client_a', 'client_b']));
    });
  });

  group('expiry of clients that never completed authorization', () {
    test('after ${unauthorizedClientTtl.inHours} hours an unauthorized client '
        'is removed; an authorized client, a legacy client holding a live '
        'token and a recent registration survive', () async {
      await start();
      // A real authorization: consent, code exchange, tokens.
      final authorized = await registered();
      final tokens = await authorize(authorized);
      expect(clients()[authorized], containsPair('authorized_at', isA<String>()));

      // Age every client on disk past the limit, and add a legacy client
      // (no authorized_at) whose refresh token is still live.
      final now = DateTime.now().toUtc();
      final old = now.subtract(const Duration(hours: 25)).toIso8601String();
      final s = store();
      final cs = (s['clients'] as Map).cast<String, Object?>();
      for (final c in cs.values) {
        (c as Map)['created'] = old;
      }
      cs['client_stale'] = {
        'client_name': 'never authorized',
        'redirect_uris': [_redirect],
        'created': old,
      };
      cs['client_legacy'] = {
        'client_name': 'authorized before authorized_at existed',
        'redirect_uris': [_redirect],
        'created': now.subtract(const Duration(days: 10)).toIso8601String(),
      };
      (s['refresh_tokens'] as Map)[sha256Hex('legacy-refresh')] = {
        'client_id': 'client_legacy',
        'scope': oauthScope,
        'expires': now.add(const Duration(days: 20)).toIso8601String(),
      };
      File(storePath).writeAsStringSync(jsonEncode(s));

      // Any write (here a registration) applies the cleanup.
      final recent = await registered();
      expect(
        clients().keys,
        unorderedEquals([authorized, 'client_legacy', recent]),
      );
      expect(
        oauth.validateAccessToken(tokens['access_token'] as String),
        isNotNull,
        reason: 'the authorized client keeps working',
      );
      // The authorized client's refresh still works after the cleanup.
      final refreshed = await send(
        'POST',
        '/oauth/token',
        form: Uri(
          queryParameters: {
            'grant_type': 'refresh_token',
            'refresh_token': tokens['refresh_token'] as String,
            'client_id': authorized,
          },
        ).query,
      );
      expect(refreshed.$1, 200);
    });
  });

  group('consent page', () {
    test('shows the client name, ID and when it was registered', () async {
      await start();
      final id = await registered();
      final (status, html, _) = await consentPage(id);
      expect(status, 200);
      expect(html, contains('<strong>ChatGPT</strong>'));
      expect(html, contains('Client ID: <code>$id</code>'));
      expect(
        html,
        matches(RegExp(r'Registered: \d{4}-\d\d-\d\d \d\d:\d\d UTC \(just now\)')),
      );

      // A client registered days before the owner started connecting.
      final s = store();
      ((s['clients'] as Map)[id] as Map)['created'] = DateTime.now()
          .toUtc()
          .subtract(const Duration(days: 3, minutes: 5))
          .toIso8601String();
      File(storePath).writeAsStringSync(jsonEncode(s));
      expect((await consentPage(id)).$2, contains('(3 days ago)'));
    });

    test('at most $maxPendingConsents requests wait; the oldest is dropped',
        () async {
      await start();
      final id = await registered();
      final ids = [
        for (var i = 0; i < maxPendingConsents + 1; i++)
          (await consentPage(id)).$3!,
      ];
      // The first was dropped to make room; the newest still answers.
      final dropped = await decide(ids.first, decision: 'deny');
      expect(dropped.$1, 400);
      expect(dropped.$3, contains('expired'));
      final kept = await decide(ids.last, decision: 'deny');
      expect(kept.$1, 302);
      expect(kept.$2, contains('error=access_denied'));
    });
  });

  group('passphrase lockout', () {
    test('five wrong passphrases from anyone lock consent and remote sign-in; '
        'the local ./bridge unlock command ends it for the running server',
        () async {
      await start();
      final id = await registered();
      for (var i = 0; i < 5; i++) {
        final (_, _, requestId) = await consentPage(id);
        expect((await decide(requestId!, passphrase: 'wrong')).$1, 401);
      }
      final (_, page, requestId) = await consentPage(id);
      expect(page, contains('./bridge unlock'));
      final locked = await decide(requestId!);
      expect(locked.$1, 429, reason: 'locked even for the right passphrase');
      expect(oauth.verifyOwner(_pass, surface: 'test'), isNull);

      // The CLI, as `./bridge unlock` runs it, in another process.
      final config = File('${tp.root.path}/bridge.json')
        ..writeAsStringSync(jsonEncode({
          'state_dir': stateDir,
          'projects': [
            {'id': 'demo', 'path': tp.projectDir},
          ],
        }));
      final cli = await Process.run(Platform.resolvedExecutable, [
        'bin/bridge_server.dart',
        'unlock',
        '--config',
        config.path,
      ]);
      expect(cli.exitCode, 0, reason: '${cli.stdout}\n${cli.stderr}');
      expect('${cli.stdout}', contains('lockout and client registration limit cleared'));

      final approved = await decide(requestId);
      expect(approved.$1, 302);
      expect(Uri.parse(approved.$2!).queryParameters['code'], isNotEmpty);
    });
  });

  group('malformed registration metadata', () {
    test('non-list redirect_uris and non-string client_name return 400', () async {
      await start();
      final badUris = await send(
        'POST',
        '/oauth/register',
        json: jsonEncode({
          'client_name': 'Bad',
          'redirect_uris': _redirect,
        }),
      );
      expect(badUris.$1, 400);
      expect((jsonDecode(badUris.$3) as Map)['error'], 'invalid_redirect_uri');

      final badName = await send(
        'POST',
        '/oauth/register',
        json: jsonEncode({
          'client_name': 123,
          'redirect_uris': [_redirect],
        }),
      );
      expect(badName.$1, 400);
      expect((jsonDecode(badName.$3) as Map)['error'], 'invalid_client_metadata');
    });
  });
}
