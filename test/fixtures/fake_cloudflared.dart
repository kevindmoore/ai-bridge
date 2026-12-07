#!/usr/bin/env dart
// Stand-in for cloudflared in the tunnel tests (never contacts Cloudflare).
//   cloudflared tunnel --no-autoupdate --url http://...       quick: prints a random trycloudflare URL
//   cloudflared tunnel --no-autoupdate --metrics h:p --config f run   named: serves /ready on the
//     metrics address: 200 while connected, 503 while a file OUTAGE exists next to the config.
import 'dart:io';
import 'dart:math';

Future<void> main(List<String> args) async {
  String? opt(String name) {
    final i = args.indexOf(name);
    return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
  }

  if (args.contains('--url')) {
    stdout.writeln('INF |  https://fake-${Random().nextInt(1000000000) + 1}.trycloudflare.com  |');
    await stdout.flush();
    while (true) {
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  final config = opt('--config')!;
  final metrics = opt('--metrics')!;
  final colon = metrics.lastIndexOf(':');
  final host = metrics.substring(0, colon);
  final port = int.parse(metrics.substring(colon + 1));
  final outage = File('${File(config).parent.path}/OUTAGE');
  if (!File(config).existsSync()) {
    stdout.writeln('ERR config not found');
    await stdout.flush();
    exit(1);
  }
  stdout.writeln('INF fake named tunnel running with $config');
  await stdout.flush();

  final server = await HttpServer.bind(host, port);
  await for (final request in server) {
    final ok = request.method == 'GET' && request.uri.path == '/ready' && !outage.existsSync();
    final code = ok ? 200 : 503;
    request.response
      ..statusCode = code
      ..write('{"status":$code}');
    await request.response.close();
  }
}
