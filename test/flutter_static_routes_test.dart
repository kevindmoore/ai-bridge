import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';

void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late Directory root;
  setUp(() async {
    h = await Harness.create();
    root = Directory('${h.tp.root.path}/static-web');
    Directory('${root.path}/monitor').createSync(recursive: true);
    Directory(
      '${root.path}/monitor_flutter/assets',
    ).createSync(recursive: true);
    File(
      '${root.path}/monitor/index.html',
    ).writeAsStringSync('frozen-html-monitor');
    File(
      '${root.path}/monitor_flutter/index.html',
    ).writeAsStringSync('flutter-preview');
    File(
      '${root.path}/monitor_flutter/main.dart.js',
    ).writeAsStringSync('self-contained-js');
    File(
      '${root.path}/monitor_flutter/assets/font.ttf',
    ).writeAsBytesSync([0, 1, 2, 3]);
    Directory('${root.path}/monitor_flutter/assets/shaders').createSync();
    File(
      '${root.path}/monitor_flutter/assets/shaders/stretch_effect.frag',
    ).writeAsBytesSync([0, 1]);
    File(
      '${root.path}/monitor_flutter/assets/NOTICES',
    ).writeAsStringSync('Asset licenses');
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: '${root.path}/monitor',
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

  test(
    'preview and legacy coexist under original local boundary; old default and CSP remain frozen',
    () async {
      final old = await get('/monitor');
      expect(old.$2, 'frozen-html-monitor');
      expect(
        old.$3.value('content-security-policy'),
        isNot(contains('unsafe-inline')),
      );
      final preview = await get('/monitor/preview/');
      expect(preview.$1, 200);
      expect(preview.$2, 'flutter-preview');
      expect(
        preview.$3.value('content-security-policy'),
        contains("script-src 'self' 'wasm-unsafe-eval'"),
      );
      expect(
        preview.$3.value('content-security-policy'),
        isNot(contains("script-src 'self' 'unsafe-eval'")),
      );
      expect((await get('/monitor/legacy')).$2, 'frozen-html-monitor');
      expect(
        (await get('/monitor/preview/main.dart.js')).$2,
        'self-contained-js',
      );
      expect(
        (await get('/monitor/preview/assets/shaders/stretch_effect.frag')).$1,
        200,
      );
      expect(
        (await get('/monitor/preview/assets/NOTICES')).$2,
        'Asset licenses',
      );
      expect((await get('/monitor/api/overview')).$1, 200);
      expect(h.manager.recent(null), isEmpty);
    },
  );
  test(
    'cross-origin asset reads, traversal, unsupported files and escaping symlinks are refused',
    () async {
      expect(
        (await get(
          '/monitor/preview/main.dart.js',
          origin: 'https://untrusted.invalid',
        )).$1,
        403,
      );
      File('${root.path}/outside.json').writeAsStringSync('not-public');
      Link(
        '${root.path}/monitor_flutter/assets/escape.json',
      ).createSync('${root.path}/outside.json');
      for (final path in [
        '/monitor/preview/assets/escape.json',
        '/monitor/preview/%2e%2e/outside.json',
        '/monitor/preview/config.env',
        '/monitor/preview/another.html',
        '/monitor/preview/.git/config',
      ]) {
        expect((await get(path)).$1, isNot(200), reason: path);
      }
      final req = await client.postUrl(
        Uri.parse(
          'http://127.0.0.1:${server.port}/monitor/preview/main.dart.js',
        ),
      );
      final res = await req.close();
      expect(res.statusCode, 405);
      await res.drain<void>();
      expect(h.manager.recent(null), isEmpty);
    },
  );
  test(
    'default selection is explicit and reversible without changing API or workflow state',
    () async {
      final before = h.automation.read('demo');
      final selection = File('${root.path}/monitor/frontend-selection.json');
      selection.writeAsStringSync(jsonEncode({'frontend': 'flutter'}));
      expect((await get('/monitor')).$2, 'flutter-preview');
      expect((await get('/monitor/legacy')).$2, 'frozen-html-monitor');
      selection.writeAsStringSync(jsonEncode({'frontend': 'html'}));
      expect((await get('/monitor')).$2, 'frozen-html-monitor');
      expect(h.automation.read('demo'), before);
      expect(h.manager.recent(null), isEmpty);
    },
  );
  test(
    'a symlinked Flutter root cannot expose another directory or become default',
    () async {
      final outside = Directory('${h.tp.root.path}/private-assets')
        ..createSync();
      File('${outside.path}/index.html').writeAsStringSync('private');
      File('${outside.path}/secret.json').writeAsStringSync('not-public');
      Directory(
        '${root.path}/monitor_flutter',
      ).renameSync('${root.path}/original-build');
      Link('${root.path}/monitor_flutter').createSync(outside.path);
      File(
        '${root.path}/monitor/frontend-selection.json',
      ).writeAsStringSync(jsonEncode({'frontend': 'flutter'}));
      expect((await get('/monitor/preview/secret.json')).$1, 404);
      expect((await get('/monitor')).$2, 'frozen-html-monitor');
    },
  );
}
