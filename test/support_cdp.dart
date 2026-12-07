import 'dart:async';
import 'dart:convert';
import 'dart:io';

const chromePath =
    '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

/// A headless Chrome with a throwaway profile, driven over the DevTools
/// protocol (no extra packages). Used to measure real DOM behaviour.
class HeadlessChrome {
  HeadlessChrome._(this._process, this._profile, this._ws);

  final Process _process;
  final Directory _profile;
  final WebSocket _ws;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};
  int _id = 0;

  static bool get available => File(chromePath).existsSync();

  static Future<HeadlessChrome> start() async {
    final profile = Directory.systemTemp.createTempSync('bridge-chrome-');
    final process = await Process.start(chromePath, [
      '--headless=new',
      '--remote-debugging-port=0',
      '--user-data-dir=${profile.path}',
      '--no-first-run',
      '--no-default-browser-check',
      '--window-size=1500,950',
      'about:blank',
    ]);
    unawaited(process.stderr.drain<void>());
    unawaited(process.stdout.drain<void>());
    final portFile = File('${profile.path}/DevToolsActivePort');
    for (var i = 0; i < 100 && !portFile.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final port = portFile.readAsLinesSync().first.trim();
    final client = HttpClient();
    final req = await client.getUrl(
      Uri.parse('http://127.0.0.1:$port/json/list'),
    );
    final targets =
        jsonDecode(await (await req.close()).transform(utf8.decoder).join())
            as List;
    client.close();
    final page = targets.firstWhere((t) => t['type'] == 'page') as Map;
    final ws = await WebSocket.connect(page['webSocketDebuggerUrl'] as String);
    final chrome = HeadlessChrome._(process, profile, ws);
    ws.listen((msg) {
      final m = jsonDecode(msg as String) as Map<String, dynamic>;
      if (m['id'] == null) {
        chrome.onEvent?.call(m);
        return;
      }
      final c = chrome._pending.remove(m['id']);
      c?.complete(m);
    });
    await chrome.send('Runtime.enable');
    return chrome;
  }

  /// Receives DevTools events (messages without an id), for example Fetch.requestPaused.
  void Function(Map<String, dynamic> event)? onEvent;

  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, Object?> params = const {},
  ]) {
    final id = ++_id;
    final c = Completer<Map<String, dynamic>>();
    _pending[id] = c;
    _ws.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    return c.future.timeout(const Duration(seconds: 30));
  }

  Future<void> navigate(String url) async {
    await send('Page.navigate', {'url': url});
  }

  /// Evaluates [js] in the page (promises awaited) and returns its value.
  Future<Object?> eval(String js) async {
    final r = await send('Runtime.evaluate', {
      'expression': js,
      'awaitPromise': true,
      'returnByValue': true,
    });
    final result = r['result'] as Map?;
    if (result?['exceptionDetails'] != null) {
      throw StateError('JS error: ${result!['exceptionDetails']}');
    }
    return (result?['result'] as Map?)?['value'];
  }

  /// Polls [js] until it returns true.
  Future<void> waitFor(
    String js, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final end = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(end)) {
      try {
        if (await eval(js) == true) return;
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    throw TimeoutException('waitFor: $js');
  }

  Future<void> close() async {
    await _ws.close();
    _process.kill();
    await _process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () => -1,
    );
    try {
      _profile.deleteSync(recursive: true);
    } catch (_) {}
  }
}
