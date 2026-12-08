import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';

/// `/monitor` serves the Flutter Monitor build (web/monitor_flutter) and
/// `/monitor/html/` the HTML Monitor (web/monitor), both inside the original
/// local boundary, each with its own CSP. There is no selection file and no
/// legacy or preview path.
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late Directory root;
  late Directory build;
  late Directory html;
  setUp(() async {
    h = await Harness.create();
    root = Directory('${h.tp.root.path}/static-web');
    build = Directory('${root.path}/monitor_flutter');
    html = Directory('${root.path}/monitor')..createSync(recursive: true);
    File('${html.path}/index.html').writeAsStringSync('html-monitor');
    File('${html.path}/monitor.js').writeAsStringSync('html-monitor-js');
    File('${html.path}/secret.json').writeAsStringSync('not-public');
    Directory('${build.path}/assets/shaders').createSync(recursive: true);
    File('${build.path}/index.html').writeAsStringSync('flutter-monitor');
    File('${build.path}/main.dart.js').writeAsStringSync('self-contained-js');
    File('${build.path}/assets/font.ttf').writeAsBytesSync([0, 1, 2, 3]);
    File(
      '${build.path}/assets/shaders/stretch_effect.frag',
    ).writeAsBytesSync([0, 1]);
    File('${build.path}/assets/NOTICES').writeAsStringSync('Asset licenses');
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: build.path,
      htmlRoot: html.path,
      port: () => server.port,
    );
    await server.start();
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.close();
    await h.shutdown();
    h.dispose();
  });
  Future<(int, String, HttpHeaders)> get(String path, {String? origin}) async {
    final req = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}$path'),
    );
    if (origin != null) req.headers.set('Origin', origin);
    final r = await req.close();
    return (r.statusCode, await utf8.decoder.bind(r).join(), r.headers);
  }

  void expectFlutterCsp(HttpHeaders headers) {
    final csp = headers.value('content-security-policy')!;
    expect(csp, MonitorRoutes.contentSecurityPolicy);
    expect(csp, contains("default-src 'none'"));
    expect(csp, contains("script-src 'self' 'wasm-unsafe-eval'"));
    expect(csp, isNot(contains("'unsafe-eval'")));
    expect(csp, contains("frame-ancestors 'none'"));
    expect(csp, contains("form-action 'none'"));
    expect(headers.value('x-frame-options'), 'DENY');
    expect(headers.value('x-content-type-options'), 'nosniff');
    expect(headers.value('cache-control'), 'no-store');
    expect(headers.value('cross-origin-resource-policy'), 'same-origin');
  }

  test('/monitor/html/ serves the HTML Monitor and its listed assets with '
      'the strict HTML CSP', () async {
    for (final path in ['/monitor/html', '/monitor/html/']) {
      final page = await get(path);
      expect([page.$1, page.$2], [200, 'html-monitor'], reason: path);
      final csp = page.$3.value('content-security-policy')!;
      expect(csp, MonitorRoutes.htmlContentSecurityPolicy);
      expect(csp, isNot(contains('unsafe-inline')));
      expect(csp, isNot(contains('wasm-unsafe-eval')));
      expect(page.$3.value('x-frame-options'), 'DENY');
    }
    final js = await get('/monitor/html/assets/monitor.js');
    expect([js.$1, js.$2], [200, 'html-monitor-js']);
    expect(js.$3.contentType?.mimeType, 'text/javascript');
    // Unlisted names, other files and cross-origin reads are refused.
    for (final path in [
      '/monitor/html/assets/secret.json',
      '/monitor/html/assets/../secret.json',
      '/monitor/html/secret.json',
      '/monitor/html/index.html',
    ]) {
      expect((await get(path)).$1, 404, reason: path);
    }
    expect(
      (await get(
        '/monitor/html/assets/monitor.js',
        origin: 'https://untrusted.invalid',
      )).$1,
      403,
    );
    final post = await client.postUrl(
      Uri.parse('http://127.0.0.1:${server.port}/monitor/html/'),
    );
    final res = await post.close();
    expect(res.statusCode, 405);
    await res.drain<void>();
    expect(h.manager.recent(null), isEmpty);
  });

  test('/monitor serves the Flutter index with the CSP header; the old HTML '
      'routes are gone', () async {
    for (final path in ['/monitor', '/monitor/']) {
      final page = await get(path);
      expect(page.$1, 200, reason: path);
      expect(page.$2, 'flutter-monitor', reason: path);
      expect(page.$3.contentType?.mimeType, 'text/html');
      expectFlutterCsp(page.$3);
    }
    for (final path in [
      '/monitor/legacy',
      '/monitor/legacy/',
      '/monitor/assets/monitor.js',
      '/monitor/assets/monitor.css',
      '/monitor/preview/',
      '/monitor/preview/main.dart.js',
      '/monitor/frontend-selection.json',
    ]) {
      final r = await get(path);
      expect(r.$1, 404, reason: path);
      expect(r.$2, isNot(contains('flutter-monitor')), reason: path);
    }
    expect(h.manager.recent(null), isEmpty);
  });

  test('build files are served from /monitor/ alongside the API', () async {
    final js = await get('/monitor/main.dart.js');
    expect([js.$1, js.$2], [200, 'self-contained-js']);
    expect(js.$3.contentType?.mimeType, 'text/javascript');
    expectFlutterCsp(js.$3);
    expect((await get('/monitor/index.html')).$2, 'flutter-monitor');
    expect((await get('/monitor/assets/shaders/stretch_effect.frag')).$1, 200);
    expect((await get('/monitor/assets/font.ttf')).$1, 200);
    expect((await get('/monitor/assets/NOTICES')).$2, 'Asset licenses');
    expect((await get('/monitor/api/overview')).$1, 200);
    expect(h.manager.recent(null), isEmpty);
  });

  test('cross-origin reads of code and data, traversal, unsupported files '
      'and escaping symlinks are refused', () async {
    for (final path in ['/monitor/main.dart.js', '/monitor/api/overview']) {
      expect(
        (await get(path, origin: 'https://untrusted.invalid')).$1,
        403,
        reason: path,
      );
    }
    // The page itself holds no data, so a cross-site top-level navigation
    // still opens it (as before).
    expect(
      (await get('/monitor', origin: 'https://untrusted.invalid')).$1,
      200,
    );
    File('${root.path}/outside.json').writeAsStringSync('not-public');
    Link(
      '${build.path}/assets/escape.json',
    ).createSync('${root.path}/outside.json');
    for (final path in [
      '/monitor/assets/escape.json',
      '/monitor/%2e%2e/outside.json',
      '/monitor/config.env',
      '/monitor/another.html',
      '/monitor/.git/config',
      '/monitor/assets',
    ]) {
      expect((await get(path)).$1, isNot(200), reason: path);
    }
    final req = await client.postUrl(
      Uri.parse('http://127.0.0.1:${server.port}/monitor/main.dart.js'),
    );
    final res = await req.close();
    expect(res.statusCode, 405);
    await res.drain<void>();
    expect(h.manager.recent(null), isEmpty);
  });

  test('a symlinked build directory cannot expose another directory', () async {
    final outside = Directory('${h.tp.root.path}/private-assets')..createSync();
    File('${outside.path}/index.html').writeAsStringSync('private');
    File('${outside.path}/secret.json').writeAsStringSync('not-public');
    build.renameSync('${root.path}/original-build');
    Link(build.path).createSync(outside.path);
    expect((await get('/monitor/secret.json')).$1, 404);
    final page = await get('/monitor');
    expect(page.$2, isNot(contains('private')));
    expect(page.$1, 503);
  });

  test('a missing build explains how to build the Monitor instead of a '
      'blank page or a server error', () async {
    build.renameSync('${root.path}/moved-away');
    for (final path in ['/monitor', '/monitor/']) {
      final page = await get(path);
      expect(page.$1, 503, reason: path);
      expect(page.$3.contentType?.mimeType, 'text/html');
      expect(page.$2, contains('has not been built'));
      expect(page.$2, contains('dart run tool/build_monitor.dart'));
      expect(page.$2, contains('href="/monitor/html/"'));
      expectFlutterCsp(page.$3);
    }
    // Data still works, and nothing else pretends to be the page.
    expect((await get('/monitor/api/overview')).$1, 200);
    expect((await get('/monitor/main.dart.js')).$1, 404);
    // The HTML Monitor needs no build and still works.
    expect((await get('/monitor/html/')).$2, 'html-monitor');
    // Non-GET/HEAD on /monitor returns 405 even when unbuilt.
    final req = await client.openUrl(
      'POST',
      Uri.parse('http://127.0.0.1:${server.port}/monitor'),
    );
    final res = await req.close();
    await res.drain<void>();
    expect(res.statusCode, 405);
    // HEAD on HTML Monitor returns 200 with an empty body.
    final headReq = await client.openUrl(
      'HEAD',
      Uri.parse('http://127.0.0.1:${server.port}/monitor/html/'),
    );
    final headRes = await headReq.close();
    final headBody = await utf8.decodeStream(headRes);
    expect(headRes.statusCode, 200);
    expect(headBody, isEmpty);
  });
}
