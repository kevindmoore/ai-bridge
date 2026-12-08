@Tags(['browser'])
library;

import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_cdp.dart';
import 'support_review.dart';
import 'support.dart';

void main() {
  test(
    'Monitor separates accepted investigation, rejected hypothesis and no product improvement',
    () async {
      final h = await Harness.create(
        testCommandPatterns: [r'sh test/check\.sh'],
      );
      Directory('${h.tp.projectDir}/app').createSync();
      Directory('${h.tp.projectDir}/test').createSync();
      File(
        '${h.tp.projectDir}/app/greet.sh',
      ).writeAsStringSync('printf \'Hello, %s!\\n\' "\$1"\n');
      File('${h.tp.projectDir}/test/check.sh').writeAsStringSync(
        'sh app/greet.sh Owner | grep -q "Hello, Owner!" && echo "All tests passed!"\n',
      );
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
        'Substantial rejected fixture experiment with restored baseline MODE=reject_experiment',
      );
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': false,
      });
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'Independent fixture review verifies candidate rejection, restored baseline and passing checks.',
        'engineering_outcome': 'valid_rejected_experiment',
        'candidate_disposition': 'reverted',
        'hypothesis_id': 'rejected-test-hypothesis',
        'expected_review_at': h.store.reviewOf(e)['at'],
      });
      await chrome.navigate('http://127.0.0.1:${server.port}/monitor/html/');
      await chrome.waitFor(
        "document.getElementById('os-outcome').textContent.includes('Not demonstrated')",
      );
      expect(
        await chrome.eval("document.getElementById('os-outcome').textContent"),
        contains('Evaluated and rejected; investigation accepted'),
      );
      expect(
        await chrome.eval("document.getElementById('os-outcome').textContent"),
        contains('Previous implementation restored and preserved'),
      );
      expect(
        await chrome.eval("document.getElementById('os-headline').textContent"),
        contains('Experiment evaluated and rejected'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('os-automation').textContent",
        ),
        contains('manual authority'),
      );
      await chrome.waitFor(
        "document.getElementById('rn-state').textContent === 'Experiment evaluated and rejected'",
      );
      expect(
        await chrome.eval("document.getElementById('rn-facts').textContent"),
        contains('Investigation accepted; hypothesis rejected'),
      );
      expect(
        await chrome.eval("document.getElementById('rn-facts').textContent"),
        contains('Not demonstrated'),
      );
      expect(
        await chrome.eval("document.getElementById('rn-correction').hidden"),
        true,
      );
      expect(h.store.reviewOf(e)['acceptance_met'], false);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
}
