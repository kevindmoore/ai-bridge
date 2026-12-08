@Tags(['browser'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_cdp.dart';
import 'support_review.dart';

/// A phone (390x844) and a desktop (1400x1000) sign in to a candidate Monitor bundle against a real
/// Bridge with a running task and three waiting requests: the running request is shown in the task summary
/// apart from the waiting rows; Cancel request on the MIDDLE row asks first, names it, cancels exactly
/// it and keeps the running task and the other two; Undo restores it. Runs against the real Flutter Monitor
/// build (`web/monitor_flutter`, or `MONITOR_CANDIDATE_WEB_ROOT` naming another build directory); screenshots go
/// to `REQUESTS_SCREEN_EVIDENCE`.
void main() {
  final root =
      Platform.environment['MONITOR_CANDIDATE_WEB_ROOT'] ?? builtMonitorWebRoot;
  for (final (label, width, height) in [
    ('390', 390, 844),
    ('desktop', 1400, 1000),
  ]) {
    _requestScreens(root, label, width, height);
  }
}

void _requestScreens(String? root, String label, int width, int height) {
  final phone = width < 600;
  test(
    '${phone ? 'phone' : 'desktop'}: waiting requests listed, one cancelled exactly, undone',
    () async {
      final h = await Harness.create();
      h.manager.start(
        'demo',
        'Long work. MODE=sleep DELAY=60',
        allowRepeat: true,
      );
      const caller = {
        'channel': 'monitor',
        'authenticated': true,
        'access': 'remote',
      };
      final titles = [
        'Update the evaluation notes',
        'Review the failing fixture',
        'Prepare the release summary',
      ];
      final queued = [
        for (final t in titles)
          h.automation.requests.enqueue(
            'demo',
            title: t,
            text: 'Full text of "$t". Keep every detail exactly as written.',
            requestId: 'req-browser-${t.hashCode}-$label',
            caller: caller,
          ),
      ];
      List<String> waitingTitles() => [
        for (final e in h.automation.requests.view('demo')['waiting'] as List)
          '${(e as Map)['title']}',
      ];
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      const host = 'phone-decision.example.com', password = 'fixture owner pw';
      final pass = OwnerPassphrase('${h.config.stateDir}/owner.json')
        ..set(password);
      final server = BridgeHttpServer(
        config: h.config,
        mcp: McpProtocol(h.tools),
      );
      server.monitor =
          MonitorRoutes(
              service: h.monitor,
              webRoot: root!,
              port: () => server.port,
            )
            ..remote = RemoteMonitorAccess(
              hostname: host,
              sessionsPath: '${h.config.stateDir}/sessions.json',
              passphrasePath: pass.path,
              checkOwner: pass.verify,
            );
      await server.start();
      await server.startRelay(0, host);
      final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
          client = HttpClient();
      final front = 'http://127.0.0.1:${proxy.port}';
      // As in remote_owner_mobile_browser_test: Caddy's HTTPS headers on loopback.
      proxy.listen((req) async {
        try {
          final q = await client.openUrl(
            req.method,
            Uri.parse('http://127.0.0.1:${server.relayPort}${req.uri}'),
          );
          q.followRedirects = false;
          req.headers.forEach((k, v) {
            if (![
              'host',
              'connection',
              'content-length',
              'accept-encoding',
            ].contains(k)) {
              q.headers.set(k, v);
            }
          });
          q.headers
            ..set('host', host)
            ..set('x-forwarded-for', '203.0.113.9')
            ..set('x-forwarded-proto', 'https');
          if (req.headers.value('origin') == front) {
            q.headers.set('origin', 'https://$host');
          }
          await q.addStream(req);
          final a = await q.close();
          req.response.statusCode = a.statusCode;
          a.headers.forEach((k, v) {
            if (![
              'transfer-encoding',
              'content-length',
              'connection',
            ].contains(k)) {
              req.response.headers.set(k, v);
            }
          });
          await req.response.addStream(a);
          await req.response.close();
        } catch (_) {
          try {
            await req.response.close();
          } catch (_) {}
        }
      });
      final c = await HeadlessChrome.start();
      addTearDown(() async {
        await c.close();
        client.close(force: true);
        await proxy.close(force: true);
        await server.close();
        await h.shutdown();
        h.dispose();
      });

      String find(String label) =>
          '''(() => { const want = ${jsonEncode(label)};
            const textOf = n => ((n.getAttribute('aria-label') || '') + ' ' + (n.textContent || '')).trim();
            const all = [...document.querySelectorAll('flt-semantics, [role]')].filter(n => textOf(n).includes(want));
            const buttons = all.filter(n => ['button','link'].includes(n.getAttribute('role')));
            return (buttons.length ? buttons : all).sort((a, b) => textOf(a).length - textOf(b).length)[0] || null; })()''';
      Future<void> waitText(String label) => c.waitFor(
        '${find(label)} !== null',
        timeout: const Duration(seconds: 60),
      );
      Future<void> tap(String label) async {
        await waitText(label);
        await c.eval('${find(label)}.click()');
        await Future<void>.delayed(const Duration(milliseconds: 900));
      }

      Future<String> pageText() async =>
          '${await c.eval("[...document.querySelectorAll('flt-semantics')].map(n => n.getAttribute('aria-label') || '').join('\\n') + '\\n' + document.body.textContent")}';

      final requestsEvidence = Platform.environment['REQUESTS_SCREEN_EVIDENCE'];
      Future<void> shotTo(String name) async {
        if (requestsEvidence == null) return;
        final s = await c.send('Page.captureScreenshot', {'format': 'png'});
        File('$requestsEvidence/$name.png')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(base64Decode(s['result']['data'] as String));
      }

      await c.send('Page.enable');
      await c.send('Emulation.setDeviceMetricsOverride', {
        'width': width,
        'height': height,
        'deviceScaleFactor': phone ? 3 : 1,
        'mobile': phone,
      });
      await c.navigate('$front/monitor/login');
      await c.waitFor(
        "document.querySelector('input[name=passphrase]')!==null",
      );
      await c.eval(
        "(()=>{document.querySelector('input[name=passphrase]').value=${jsonEncode(password)};document.querySelector('form').requestSubmit();return true;})()",
      );
      await c.waitFor("location.pathname==='/monitor'");
      await c.navigate('$front/monitor/');
      await c.waitFor(
        "(document.querySelector('flt-semantics-placeholder')?.click(), document.querySelectorAll('flt-semantics').length > 3)",
        timeout: const Duration(seconds: 60),
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      // The Requests section may be further down the overview: scroll to it.
      for (var i = 0; i < 40; i++) {
        if (await c.eval('${find('Waiting (3)')} !== null') == true) break;
        await c.send('Input.dispatchMouseEvent', {
          'type': 'mouseWheel',
          'x': width ~/ 2,
          'y': height ~/ 2,
          'deltaX': 0,
          'deltaY': 400,
        });
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      await waitText('Waiting (3)');
      await shotTo('requests_01_list_$label');
      final listed = await pageText();
      // The running request is already shown as the current task in the summary, not duplicated under Requests.
      expect(listed, contains('Started from your request: Running task'));
      for (final t in titles) {
        expect(listed, contains(t));
      }
      expect(
        'Cancel request'.allMatches(listed).length,
        greaterThanOrEqualTo(3),
      );
      expect(
        listed,
        isNot(contains(queued.first['queue_id'])),
        reason: 'no identifier in the default view',
      );
      // Cancel the middle request: a confirmation that names it, then exactly that one is cancelled.
      final cancelButtons =
          '[...document.querySelectorAll(\'flt-semantics[role=button]\')].filter(n => (n.getAttribute(\'aria-label\') || n.textContent || \'\').trim() === \'Cancel request\')';
      await c.eval(
        '(() => { const b = $cancelButtons; b[1].scrollIntoView(); b[1].click(); return true; })()',
      );
      await waitText('Cancel this request?');
      await shotTo('requests_02_confirm_$label');
      expect(await pageText(), contains('Review the failing fixture'));
      expect(
        waitingTitles(),
        titles,
        reason: 'nothing changes before confirming',
      );
      await tap('Cancel request');
      await waitText('Waiting (2)');
      await shotTo('requests_03_after_cancel_$label');
      expect(waitingTitles(), [
        titles[0],
        titles[2],
      ], reason: 'exactly the middle request left the list');
      expect(
        h.manager.activeFor('demo'),
        isNotNull,
        reason: 'the running task keeps running',
      );
      final after = await pageText();
      expect(after, isNot(contains('Waiting (3)')));
      // Undo restores it to its place.
      await tap('Undo');
      await waitText('Waiting (3)');
      await shotTo('requests_04_after_undo_$label');
      expect(
        waitingTitles(),
        titles,
        reason: 'undo restored the same request in its place',
      );
      expect(h.manager.activeFor('demo'), isNotNull);
    },
    timeout: const Timeout(Duration(minutes: 6)),
    skip: root == null
        ? 'build the Monitor first: dart run tool/build_monitor.dart'
        : false,
  );
}
