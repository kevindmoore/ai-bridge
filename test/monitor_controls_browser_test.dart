@Tags(['browser'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_cdp.dart';
import 'support_review.dart';
import 'support.dart';

void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HeadlessChrome chrome;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store;
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: monitorWebRoot,
      htmlRoot: htmlMonitorRoot,
      port: () => server.port,
      allowStop: true,
      allowLaunch: true,
      launch: (project, args) async => (await h.tools.runOwnerTask({
        'project': project,
        ...args,
      })).structured,
    );
    await server.start();
    chrome = await HeadlessChrome.start();
  });
  tearDown(() async {
    await chrome.close();
    await server.close();
    await h.shutdown();
    h.dispose();
  });

  Future<Execution> running(String project, {String mode = 'sleep'}) async {
    final e = h.manager.start(
      project,
      'Disposable Monitor control fixture MODE=$mode',
    );
    while (e.pid == null) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return e;
  }

  Future<void> open() async {
    await chrome.navigate('http://127.0.0.1:${server.port}/monitor/html/');
    await chrome.waitFor('!!(window.__monitor && window.__monitor.S.overview)');
  }

  Future<void> choose(String project) async {
    await chrome.eval(
      "document.getElementById('project-select').value = '$project'; document.getElementById('project-select').dispatchEvent(new Event('change')); true",
    );
    await chrome.waitFor("window.__monitor.S.projectId === '$project'");
  }

  Future<void> stopDialog() async {
    await chrome.waitFor(
      "!document.getElementById('stop-button').hidden && !document.getElementById('stop-button').disabled",
    );
    await chrome.eval("document.getElementById('stop-button').click(); true");
    await chrome.waitFor("!document.getElementById('modal').hidden");
  }

  test(
    'local Stop is available and freezes exact project/execution through duplicate click and project switch',
    () async {
      final demo = await running('demo');
      final other = await running('other');
      await open();
      await choose('demo');
      await stopDialog();
      expect(
        await chrome.eval(
          "document.getElementById('modal-project').textContent",
        ),
        contains('Demo Project'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('modal-workspace').textContent",
        ),
        h.tp.projectDir,
      );
      expect(
        await chrome.eval("document.getElementById('modal-exec').textContent"),
        demo.id,
      );
      await chrome.eval(
        '''window.originalFetch = window.fetch; window.stopRequests = 0;
      window.fetch = async (url, options) => {
        if (String(url).endsWith('/stop')) { window.stopRequests++; await new Promise(resolve => window.releaseStop = resolve); }
        return window.originalFetch(url, options);
      };
      document.getElementById('modal-confirm').click(); document.getElementById('modal-confirm').click(); true''',
      );
      await chrome.waitFor('window.stopRequests === 1');
      await choose('other');
      expect(
        await chrome.eval("document.getElementById('modal-exec').textContent"),
        demo.id,
      );
      await chrome.eval('window.releaseStop(); true');
      await chrome.waitFor("document.getElementById('modal').hidden");
      expect(demo.state, ExecutionState.cancelled);
      expect(other.cancelRequested, false);
      expect(isActive(other.state), true);
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(
        h.automation.read('demo')['owner_cancellations'] as List,
        hasLength(1),
      );
      expect(File(demo.evidencePath).existsSync(), true);
    },
  );

  test(
    'HTTP refusal is shown as failure; cancellation refresh works without event streams',
    () async {
      final e = await running('demo');
      await open();
      await choose('demo');
      await stopDialog();
      await chrome.eval('''window.originalFetch = window.fetch;
      window.fetch = async (url, options) => String(url).endsWith('/stop')
        ? new Response(JSON.stringify({error:'Fixture cancellation forbidden'}), {status:403, headers:{'Content-Type':'application/json'}})
        : window.originalFetch(url, options);
      document.getElementById('modal-confirm').click(); true''');
      await chrome.waitFor("!document.getElementById('modal-error').hidden");
      expect(
        await chrome.eval("document.getElementById('modal-error').textContent"),
        contains('Fixture cancellation forbidden'),
      );
      expect(e.cancelRequested, false);
      await chrome.eval('''window.fetch = window.originalFetch;
      const state = window.__monitor.S;
      if (state.es) state.es.close(); if (state.bridgeEs) state.bridgeEs.close();
      window.EventSource = class { constructor() {this.readyState=0;} addEventListener() {} close() {} };
      document.getElementById('modal-confirm').click(); true''');
      await chrome.waitFor(
        "document.getElementById('modal').hidden && document.getElementById('stop-button').hidden",
      );
      expect(e.state, ExecutionState.cancelled);
      expect(
        await chrome.eval("document.getElementById('ct-state').textContent"),
        contains('cancelled'),
      );
    },
  );

  test(
    'an execution finishing after the dialog opens is reported accurately',
    () async {
      final e = await running('demo', mode: 'replay');
      await open();
      await choose('demo');
      await stopDialog();
      await h.manager.waitFor(e.id, const Duration(seconds: 30));
      expect(e.state, ExecutionState.completed);
      await chrome.eval(
        "document.getElementById('modal-confirm').click(); true",
      );
      await chrome.waitFor("document.getElementById('modal').hidden");
      expect(
        await chrome.eval("document.getElementById('toast').textContent"),
        contains('already finished'),
      );
      expect(e.cancellation, isNull);
    },
  );

  test(
    'wrong-worktree assignment is conspicuous and refused before either fixture executes',
    () async {
      await open();
      await choose('other');
      final assignment =
          '# Bridge engineering\nPrimary Bridge repository:\n`${h.tp.projectDir}`\n## Objective\nImprove Bridge reliability.\n## Acceptance criteria\nAll Bridge checks pass.';
      await chrome.eval(
        "document.getElementById('start-button').click(); document.getElementById('st-assignment').value = ${jsonEncode(assignment)}; true",
      );
      await chrome.waitFor("!document.getElementById('st-next').disabled");
      await chrome.eval("document.getElementById('st-next').click(); true");
      expect(
        await chrome.eval("document.getElementById('st-confirm').disabled"),
        false,
      );
      expect(
        await chrome.eval("document.getElementById('st-review').textContent"),
        contains(h.config.project('other')!.path),
      );
      await chrome.eval("document.getElementById('st-confirm').click(); true");
      await chrome.waitFor("!document.getElementById('st-error').hidden");
      expect(
        await chrome.eval("document.getElementById('st-error').textContent"),
        contains('Assignment target metadata'),
      );
      expect(h.manager.recent(null), isEmpty);
    },
  );
}
