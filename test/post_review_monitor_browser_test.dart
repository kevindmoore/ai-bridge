@Tags(['browser'])
library;

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_cdp.dart';
import 'support_review.dart';
import 'support.dart';

void main() {
  test(
    'Monitor distinguishes manual gap, scoped successor planning and explicit goal completion',
    () async {
      final h = await Harness.create();
      final rec = ContinuationReconciler(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        launch: (p, args) async =>
            '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
      );
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..reconciler = rec
        ..summaries = ProjectSummaries(
          h.manager,
          automation: h.automation,
          recordOf: h.store.read,
          reconciler: rec,
        );
      h.tools.review!.reconciler = rec;
      final server = BridgeHttpServer(
        config: h.config,
        mcp: McpProtocol(h.tools),
      );
      server.monitor = MonitorRoutes(
        service: h.monitor,
        webRoot: monitorWebRoot,
        htmlRoot: htmlMonitorRoot,
        port: () => server.port,
      );
      await server.start();
      final chrome = await HeadlessChrome.start();
      addTearDown(() async {
        await chrome.close();
        await server.close();
        rec.dispose();
        await h.shutdown();
        h.dispose();
      });
      final e = await h.run(
        'Substantial disposable Monitor lifecycle fixture MODE=edit',
      );
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await chrome.navigate('http://127.0.0.1:${server.port}/monitor/html/');
      await chrome.waitFor(
        "document.getElementById('os-automation').textContent.includes('manual authority')",
      );
      expect(
        await chrome.eval("document.getElementById('os-headline').textContent"),
        contains('publish the next action'),
      );
      h.autonomy.enable(
        'demo',
        by: 'fixture owner',
        objective: 'Complete the fixture owner effort',
        scope:
            'Only the substantial fixture milestone and its focused verification; protected operations excluded.',
        fromExecution: e.id,
        maxTaskMinutes: 12,
      );
      await chrome.navigate('http://127.0.0.1:${server.port}/monitor/html/');
      await chrome.waitFor(
        "document.getElementById('os-automation').textContent.includes('Only the substantial fixture')",
      );
      expect(
        await chrome.eval(
          "document.getElementById('os-automation').textContent",
        ),
        contains('12 minutes'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('os-automation').textContent",
        ),
        contains('next action missing'),
      );
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'The complete fixture owner effort is independently verified and finished.',
        'next_action': 'goal_completed',
        'expected_review_at': h.store.reviewOf(e)['at'],
        'next_action_reason':
            'The defined fixture objective and all required checks are complete.',
      });
      await chrome.navigate('http://127.0.0.1:${server.port}/monitor/html/');
      await chrome.waitFor(
        "document.getElementById('os-headline').textContent.includes('Development goal completed')",
      );
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
}
