@Tags(['browser'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_cdp.dart';
import 'support_review.dart';

/// The 2026-11-14 incident replayed on a phone-sized local Monitor (390x844)
/// against an isolated Bridge: the owner confirms a protected operation while
/// the Bridge cannot verify the browser's macOS account. The pre-check is
/// refused, nothing is recorded, and the page says so beside the button; the
/// retry shows its steps and records exactly one approval, which replaces the
/// action. Runs against the real Flutter Monitor build (`web/monitor_flutter`,
/// or `MONITOR_CANDIDATE_WEB_ROOT` pointing at another build directory);
/// screenshots go to `APPROVAL_RECOVERY_EVIDENCE`.
void main() {
  final root =
      Platform.environment['MONITOR_CANDIDATE_WEB_ROOT'] ?? builtMonitorWebRoot;
  test(
    'phone: unverifiable account refused visibly, retry saves exactly once',
    () async {
      final h = await Harness.create();
      final e = await h.run('Activation fixture');
      await h.completion(e);
      const op =
          'Authorize one bounded activation of the reviewed Monitor build on '
          'the local Bridge. Nothing else.';
      final r = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'note': 'Activation needs the owner.',
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': op,
        'decision_blocks': ['production_deploy'],
        'decision_summary': {
          'title': 'Activate the reviewed Monitor build',
          'explanation':
              'Briefly restart the Bridge and keep every saved decision.',
        },
      });
      final id = r['decision_id'] as String;
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      // Checked on every request (no per-connection reuse), so the switch
      // below takes effect on the browser's kept-alive connections at once.
      var identity = 'same';
      final server = BridgeHttpServer(
        config: h.config,
        mcp: McpProtocol(h.tools),
      );
      server.monitor = MonitorRoutes(
        service: h.monitor,
        webRoot: root!,
        port: () => server.port,
        peer: LocalPeer(
          uid: 501,
          retryDelay: Duration.zero,
          lookup: (_, _) async {
            if (identity == 'slow') {
              await Future<void>.delayed(const Duration(milliseconds: 1500));
            }
            return identity == 'unverifiable'
                ? (uid: null, conclusive: false)
                : (uid: 501, conclusive: true);
          },
        ),
      );
      await server.start();
      final c = await HeadlessChrome.start();
      addTearDown(() async {
        await c.close();
        await server.close();
        await h.shutdown();
        h.dispose();
      });
      final evidence = Platform.environment['APPROVAL_RECOVERY_EVIDENCE'];
      Future<void> shot(String name) async {
        if (evidence == null) return;
        final s = await c.send('Page.captureScreenshot', {'format': 'png'});
        File('$evidence/$name.png')
          ..parent.createSync(recursive: true)
          ..writeAsBytesSync(base64Decode(s['result']['data'] as String));
      }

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

      // The confirmation page's own button (the decision page's one is
      // underneath it in the route stack).
      Future<void> confirm() => c.eval(
        "(() => { const b = [...document.querySelectorAll('flt-semantics[role=button]')].filter(n => (n.textContent || n.getAttribute('aria-label') || '').trim() === 'Authorize the stated operation'); b[b.length - 1].click(); return true; })()",
      );
      List<Map> ownerActions() => [
        for (final x
            in (h.decisions.forProject('demo').firstWhere(
                      (d) => d['id'] == id,
                    )['history']
                    as List)
                .cast<Map>())
          if (x['owner_action'] != null) x,
      ];

      await c.send('Page.enable');
      await c.send('Emulation.setDeviceMetricsOverride', {
        'width': 390,
        'height': 844,
        'deviceScaleFactor': 3,
        'mobile': true,
      });
      await c.navigate('http://127.0.0.1:${server.port}/monitor/');
      await c.waitFor(
        "(document.querySelector('flt-semantics-placeholder')?.click(), document.querySelectorAll('flt-semantics').length > 3)",
        timeout: const Duration(seconds: 60),
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      for (var i = 0; i < 40; i++) {
        if (await c.eval('${find('Review decision')} !== null') == true) break;
        await c.send('Input.dispatchMouseEvent', {
          'type': 'mouseWheel',
          'x': 195,
          'y': 420,
          'deltaX': 0,
          'deltaY': 400,
        });
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      await tap('Review decision');
      await waitText('Briefly restart the Bridge');
      await tap('Authorize the stated operation');
      await waitText('Your choice applies to the exact request');
      await shot('approval_00_confirm_390');

      // The incident: the account cannot be verified when the owner presses.
      identity = 'unverifiable';
      await confirm();
      await waitText('Nothing was submitted');
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await shot('approval_01_failure_390');
      final failure = '${await c.eval("[...document.querySelectorAll('flt-semantics')].map(n => n.getAttribute('aria-label') || n.textContent || '').join('\\n')")}';
      expect(failure, contains('could not confirm, just now'));
      expect(failure, isNot(contains('other_user')));
      expect(ownerActions(), isEmpty, reason: 'zero approval writes');

      // The retry, slowed so its steps are visible.
      identity = 'slow';
      await confirm();
      await waitText('Checking the decision');
      await shot('approval_02_retry_checking_390');
      await waitText('Submitting your decision');
      await shot('approval_03_retry_submitting_390');
      await waitText('Recorded: Authorize the stated operation');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      await shot('approval_04_saved_390');
      expect(ownerActions(), hasLength(1));
      expect(ownerActions().single['state'], 'authorized_by_owner');
      expect(
        h.decisions.authorizations.forDecision('demo', id)?['state'],
        'granted',
      );
    },
    timeout: const Timeout(Duration(minutes: 6)),
    skip: root == null
        ? 'build the Monitor first: dart run tool/build_monitor.dart'
        : false,
  );
}
