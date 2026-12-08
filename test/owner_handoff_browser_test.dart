@Tags(['browser'])
library;

import 'dart:convert';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';
import 'support_cdp.dart';
import 'support.dart';

void main() {
  test(
    'owner explanations, exact next instructions, timeline receipt and delayed project switching',
    () async {
      final h = await Harness.create();
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      final other = await h.run('Other independent fixture', project: 'other');
      await h.completion(other);
      final launch = await h.tools.runOwnerTask({
        'project': 'demo',
        'assignment': 'Verify the source-record fixture MODE=edit',
        'objective': 'Authenticate the fixture source records',
        'acceptance_criteria':
            'Pinned fixture records are authenticated and focused tests pass.',
        'shown_to_user': true,
      });
      final rootId = launch.structured['execution_id'] as String;
      await h.manager.waitFor(rootId, const Duration(seconds: 30));
      final root = h.manager.get(rootId)!;
      await h.completion(root);
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note':
            'The integrity check used unverified source records. Authenticate them against the pinned fixture manifest.',
        'open_issues': [
          'Authenticate the source records before accepting their claims.',
        ],
      });
      final reviewBefore = jsonEncode(h.store.reviewOf(root));
      final server = BridgeHttpServer(
        config: h.config,
        mcp: McpProtocol(h.tools),
      );
      server.monitor = MonitorRoutes(
        service: h.monitor,
        webRoot: monitorWebRoot,
        htmlRoot: htmlMonitorRoot,
        port: () => server.port,
        allowLaunch: true,
        launch: (project, args) async => (await h.tools.runOwnerTask({
          ...args,
          'project': project,
        })).structured,
      );
      await server.start();
      final chrome = await HeadlessChrome.start();
      addTearDown(() async {
        await chrome.close();
        await server.close();
        await h.shutdown();
        h.dispose();
      });
      await chrome.navigate(
        'http://127.0.0.1:${server.port}/monitor/html/#exec=${root.id}',
      );
      await chrome.waitFor(
        "document.getElementById('rn-explanations').textContent.includes('Authenticate the fixture source records')",
      );
      expect(
        await chrome.eval(
          "document.querySelectorAll('#rn-explanations > div').length",
        ),
        4,
      );
      expect(
        await chrome.eval(
          "document.getElementById('rn-explanations').textContent",
        ),
        contains('The integrity check used unverified source records.'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('rn-handoff-stage').textContent",
        ),
        anyOf('Preparing next assignment', 'Blocked'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('next-assignment-content').textContent",
        ),
        contains('No next assignment has been published'),
      );
      expect(
        await chrome.eval(
          "document.querySelectorAll('#rn-timeline li').length",
        ),
        6,
      );
      expect(
        await chrome.eval(
          "[...document.querySelectorAll('#rn-timeline li')].find(x=>x.textContent.startsWith('Claude launched')).textContent",
        ),
        contains('Not recorded'),
      );
      final text =
          'Correct the recorded authentication defect using pinned fixture records.\n\n${List.generate(200, (i) => 'Exact instruction $i: preserve raw evidence, <unsafe markup> & independent review.').join('\n')}\nFinal exact instruction.';
      final proposed = await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': root.id,
        'starts_automatically': false,
        'assignment': text,
        'objective': 'Authenticate the pinned fixture source records',
        'acceptance_criteria':
            'The forged-record regression and prior integrity checks pass.',
        'continuation_kind': 'correction',
        'correction_reason':
            'Independent review found that source-record authenticity was not verified.',
        'tests_to_rerun': 'Run the fixture integrity regression.',
      });
      await chrome.eval('Automation.refresh().then(()=>true)');
      await chrome.waitFor(
        "document.getElementById('next-assignment-content').textContent.includes('Authenticate the pinned fixture source records')",
      );
      final persisted =
          (h.automation.read('demo')['planned'] as Map)['assignment'];
      expect(
        await chrome.eval(
          "document.querySelector('#next-assignment-content pre').textContent",
        ),
        persisted,
      );
      expect(
        await chrome.eval(
          "document.getElementById('next-assignment-content').textContent",
        ),
        contains('Independent review found'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('next-assignment-content').textContent",
        ),
        contains(root.id),
      );
      await chrome.eval(
        "document.querySelector('#next-assignment-content details summary').focus();true",
      );
      await chrome.send('Input.dispatchKeyEvent', {
        'type': 'keyDown',
        'key': 'Enter',
        'code': 'Enter',
        'text': '\r',
        'unmodifiedText': '\r',
        'windowsVirtualKeyCode': 13,
        'nativeVirtualKeyCode': 13,
      });
      await chrome.send('Input.dispatchKeyEvent', {
        'type': 'keyUp',
        'key': 'Enter',
        'code': 'Enter',
        'windowsVirtualKeyCode': 13,
      });
      await chrome.waitFor(
        "document.querySelector('#next-assignment-content details').open",
        timeout: const Duration(seconds: 5),
      );
      expect(
        await chrome.eval(
          "document.querySelector('#next-assignment-content details').open",
        ),
        true,
      );
      expect(
        await chrome.eval(
          "document.querySelector('#next-assignment-content pre unsafe') === null",
        ),
        true,
      );
      await chrome.eval(
        """window.savedHandoffFetch=window.fetch;window.fetch=async(url,opts)=>{const response=await window.savedHandoffFetch(url,opts);
   if(String(url).endsWith('/projects/demo/automation') && !window.handoffCaptured){window.handoffCaptured=true;await new Promise(resolve=>{window.releaseHandoff=resolve;});}return response;};window.pendingHandoff=Automation.refresh();true""",
      );
      await chrome.waitFor('window.handoffCaptured === true');
      await chrome.eval(
        "var projectPicker=document.getElementById('project-select');projectPicker.value='other';projectPicker.dispatchEvent(new Event('change'));true",
      );
      await chrome.waitFor(
        "window.__monitor.S.projectId==='other' && document.getElementById('next-assignment-content').textContent.includes('No next assignment has been published')",
      );
      await chrome.eval(
        'window.releaseHandoff();window.pendingHandoff.then(()=>true)',
      );
      expect(
        await chrome.eval(
          "document.getElementById('next-assignment-content').textContent",
        ),
        isNot(contains('Authenticate the pinned fixture')),
      );
      await chrome.eval(
        "window.fetch=window.savedHandoffFetch;var projectPicker=document.getElementById('project-select');projectPicker.value='demo';projectPicker.dispatchEvent(new Event('change'));true",
      );
      await chrome.waitFor(
        "document.getElementById('next-assignment-content').textContent.includes('Authenticate the pinned fixture')",
      );
      h.automation.decideProposal(
        'demo',
        proposed['proposal_id'] as String,
        outcome: 'approve',
        userRequest: 'Fixture owner approves this exact isolated correction.',
        caller: const {'channel': 'local_cli'},
      );
      final started = await h.tools.runOwnerTask({
        'project': 'demo',
        'proposal_id': proposed['proposal_id'],
        'shown_to_user': true,
      });
      final successorId = started.structured['execution_id'] as String;
      await h.manager.waitFor(successorId, const Duration(seconds: 30));
      await h.completion(h.manager.get(successorId)!);
      await chrome.eval('Automation.refresh().then(()=>true)');
      await chrome.waitFor(
        "document.getElementById('next-assignment-content').textContent.includes('Status: completed')",
      );
      await chrome.eval(
        "document.querySelector('#next-assignment-content button').click();true",
      );
      await chrome.waitFor(
        "window.__monitor.S.execId==='$successorId' && document.querySelector('#tab-assignment .prompt-text')?.textContent.includes('Final exact instruction.')",
      );
      expect(
        await chrome.eval(
          "document.querySelector('#tab-assignment .prompt-text').textContent",
        ),
        contains(persisted),
      );
      expect(jsonEncode(h.store.reviewOf(root)), reviewBefore);
      expect(
        h.manager.recent('demo').where((e) => e.followsExecutionId == root.id),
        hasLength(1),
      );
      await chrome.send('Emulation.setDeviceMetricsOverride', {
        'width': 375,
        'height': 812,
        'deviceScaleFactor': 1,
        'mobile': true,
      });
      expect(
        await chrome.eval(
          'document.documentElement.scrollWidth <= innerWidth + 1',
        ),
        true,
      );
    },
  );
}
