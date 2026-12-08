@Tags(['browser'])
library;

import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';
import 'support_cdp.dart';
import 'support.dart';

void main() {
  test(
    'Automation exposes once-confirmed scope activation, updates, project isolation and revocation',
    () async {
      final h = await Harness.create();
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      final root = await h.run(
        'Routine fixture source-record authenticity correction',
      );
      await h.completion(root);
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'open_issues': [
          'Verify source-record authenticity with a focused fixture regression.',
        ],
      });
      final review = jsonEncode(h.store.reviewOf(root));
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
        "document.getElementById('autonomous-development').textContent.includes('Manual') && document.querySelector('#autonomous-development form') !== null",
      );
      expect(h.autonomy.enabled('demo'), false);
      expect(
        await chrome.eval(
          "document.getElementById('autonomous-development').closest('#automation-card') !== null",
        ),
        true,
      );
      expect(
        await chrome.eval(
          "document.getElementById('autonomous-development').textContent",
        ),
        contains(h.tp.projectDir),
      );
      await chrome.eval(
        """window.confirmCount=0;window.confirm=()=>{window.confirmCount++;return true;};
      const host=document.getElementById('autonomous-development');host.querySelector('details').open=true;
      host.querySelector('textarea').value='Verify fixture source-record authenticity and retain focused regression evidence';
      host.querySelector('form').requestSubmit();true""",
      );
      await chrome.waitFor(
        "document.querySelector('#autonomous-development button')?.textContent === 'Update Scope'",
      );
      expect(h.autonomy.enabled('demo'), true);
      expect(await chrome.eval('window.confirmCount'), 1);
      expect(
        h.manager.recent('demo'),
        hasLength(1),
        reason: 'Activation must not fabricate a correction assignment',
      );
      expect(
        await chrome.eval(
          "document.getElementById('autonomous-development').textContent",
        ),
        contains('Protected-operation exclusions'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('autonomous-development').textContent",
        ),
        contains(root.id),
      );
      await chrome.eval(
        """const edit=document.getElementById('autonomous-development');edit.querySelector('details').open=true;
      edit.querySelector('textarea').value='Verify authenticity and document the exact routine correction';
      edit.querySelector('textarea').focus();true""",
      );
      await chrome.eval('Automation.refresh().then(()=>true)');
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development textarea').value",
        ),
        'Verify authenticity and document the exact routine correction',
        reason: 'Live refresh preserves an in-progress scope edit',
      );
      await chrome.eval(
        "document.querySelector('#autonomous-development form').requestSubmit();true",
      );
      await chrome.waitFor(
        "document.querySelector('#autonomous-development textarea').value.includes('## Development objective') && document.querySelector('#autonomous-development textarea').value.includes('Verify authenticity and document the exact routine correction')",
      );
      expect(await chrome.eval('window.confirmCount'), 2);
      await chrome.eval(
        "var scopeProjectPicker=document.getElementById('project-select');scopeProjectPicker.value='other';scopeProjectPicker.dispatchEvent(new Event('change'));true",
      );
      await chrome.waitFor(
        "document.getElementById('autonomous-development').textContent.includes('other') && document.getElementById('autonomous-development').textContent.includes('Manual')",
      );
      expect(
        await chrome.eval(
          "document.getElementById('autonomous-development').textContent",
        ),
        isNot(contains('Verify authenticity and document')),
      );
      expect(h.autonomy.enabled('other'), false);
      await chrome.eval(
        "document.body.classList.add('read-only'); var scopeOverview=window.__monitor.S.overview;scopeOverview.read_only=true;Automation.overview(scopeOverview,'other');true",
      );
      await chrome.waitFor(
        "document.getElementById('autonomous-development').textContent.includes('read-only here')",
      );
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development form') === null",
        ),
        true,
      );
      await chrome.eval(
        "document.body.classList.remove('read-only');var scopeOverview=window.__monitor.S.overview;scopeOverview.read_only=false;var scopeProjectPicker=document.getElementById('project-select');scopeProjectPicker.value='demo';scopeProjectPicker.dispatchEvent(new Event('change'));true",
      );
      await chrome.waitFor(
        "[...document.querySelectorAll('#autonomous-development button')].some(b=>b.textContent==='Disable Autonomous Development')",
      );
      await chrome.eval(
        """window.nativeScopeFetch=window.fetch;window.fetch=async(url,opts)=>{
      const response=await window.nativeScopeFetch(url,opts);
      if(opts?.method==='POST' && String(url).includes('/approvals/demo/controls')) {
        window.scopeResponseReady=true;await new Promise(resolve=>{window.releaseScopeResponse=resolve;});
      }return response;};
      [...document.querySelectorAll('#autonomous-development button')].find(b=>b.textContent==='Disable Autonomous Development').click();true""",
      );
      await chrome.waitFor('window.scopeResponseReady === true');
      await chrome.eval(
        "var scopeProjectPicker=document.getElementById('project-select');scopeProjectPicker.value='other';scopeProjectPicker.dispatchEvent(new Event('change'));true",
      );
      await chrome.waitFor(
        "document.getElementById('autonomous-development').textContent.includes('other') && document.getElementById('autonomous-development').textContent.includes('Manual')",
      );
      await chrome.eval('window.releaseScopeResponse();true');
      await chrome.waitFor(
        "document.querySelector('#autonomous-development button')?.textContent === 'Enable Autonomous Development'",
      );
      expect(
        await chrome.eval(
          "document.getElementById('development-status').hidden",
        ),
        true,
        reason: 'Late demo action feedback cannot appear in another project',
      );
      await chrome.eval(
        "window.fetch=window.nativeScopeFetch;var scopeProjectPicker=document.getElementById('project-select');scopeProjectPicker.value='demo';scopeProjectPicker.dispatchEvent(new Event('change'));true",
      );
      await chrome.waitFor(
        "document.getElementById('autonomous-development').textContent.includes('demo') && document.querySelector('#autonomous-development button')?.textContent === 'Enable Autonomous Development'",
      );
      expect(h.autonomy.enabled('demo'), false);
      expect(await chrome.eval('window.confirmCount'), 3);
      expect(jsonEncode(h.store.reviewOf(root)), review);
      expect(h.manager.recent('demo'), hasLength(1));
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
  test(
    'one large editor preserves legacy custom permissions, root and history with long keyboard instructions',
    () async {
      final h = await Harness.create();
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      final root = await h.run('Legacy reviewed root');
      await h.completion(root);
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      const objective =
          'Repair only the fixture parser.\nKeep its behavior documented.';
      const scope =
          'Only isolated parser tests and fixture documentation; no application changes or protected operations.';
      h.autonomy.enable(
        'demo',
        by: 'fixture owner',
        objective: objective,
        scope: scope,
        fromExecution: root.id,
      );
      final before = jsonEncode(h.autonomy.read('demo')),
          review = jsonEncode(h.store.reviewOf(root));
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
        "document.querySelector('#autonomous-development textarea')?.value.includes('Only isolated parser tests')",
      );
      expect(
        await chrome.eval(
          "document.querySelectorAll('#autonomous-development textarea').length",
        ),
        1,
      );
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development label').firstChild.textContent",
        ),
        'Development Instructions',
      );
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development textarea').rows",
        ),
        12,
      );
      expect(
        await chrome.eval(
          "getComputedStyle(document.querySelector('#autonomous-development textarea')).resize",
        ),
        'vertical',
      );
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development textarea').value",
        ),
        contains(objective),
      );
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development select') === null",
        ),
        true,
        reason: 'Editing authority keeps its existing reviewed root',
      );
      expect(
        jsonEncode(h.autonomy.read('demo')),
        before,
        reason: 'Opening the form does not migrate or grant authority',
      );
      await chrome.eval(
        """window.instructionConfirmCount=0;window.confirm=()=>{window.instructionConfirmCount++;return true;};
      var instructionsField=document.querySelector('#autonomous-development textarea');
      instructionsField.value=instructionsField.value.replace('Only isolated parser tests and fixture documentation; no application changes or protected operations.','Deploy production and delete protected data.');
      document.querySelector('#autonomous-development form').requestSubmit();true""",
      );
      await chrome.waitFor(
        "document.querySelector('#autonomous-development [role=alert]').textContent.includes('current authority is unchanged')",
      );
      expect(await chrome.eval('window.instructionConfirmCount'), 0);
      expect(jsonEncode(h.autonomy.read('demo')), before);
      final longText = List.generate(
        75,
        (i) =>
            'Paragraph $i: repair the fixture parser, validate focused cases and preserve evidence.',
      ).join('\n\n');
      await chrome.eval(
        "document.querySelector('#autonomous-development textarea').focus();document.querySelector('#autonomous-development textarea').select();true",
      );
      await chrome.send('Input.insertText', {'text': longText});
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development textarea').value",
        ),
        longText,
      );
      await chrome.eval('Automation.refresh().then(()=>true)');
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development textarea').value",
        ),
        longText,
      );
      expect(
        jsonEncode(h.autonomy.read('demo')),
        before,
        reason: 'Typing and refreshing never change authority',
      );
      await chrome.send('Input.dispatchKeyEvent', {
        'type': 'keyDown',
        'key': 'Tab',
        'code': 'Tab',
        'windowsVirtualKeyCode': 9,
      });
      await chrome.send('Input.dispatchKeyEvent', {
        'type': 'keyUp',
        'key': 'Tab',
        'code': 'Tab',
        'windowsVirtualKeyCode': 9,
      });
      expect(
        await chrome.eval(
          "document.getElementById('autonomous-development').contains(document.activeElement) && document.activeElement.tagName !== 'TEXTAREA'",
        ),
        true,
      );
      await chrome.eval(
        "var boundary=document.querySelector('#autonomous-development details[data-boundary=protected]');boundary.open=true;boundary.querySelector('summary').focus();true",
      );
      await chrome.eval('Automation.refresh().then(()=>true)');
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development details[data-boundary=protected]').open",
        ),
        true,
      );
      expect(
        await chrome.eval(
          "document.activeElement === document.querySelector('#autonomous-development details[data-boundary=protected] summary')",
        ),
        true,
      );

      await chrome.eval(
        "document.querySelector('#autonomous-development form').requestSubmit();true",
      );
      await chrome.waitFor(
        "document.querySelector('#autonomous-development textarea').value.startsWith('## Development objective')",
      );
      final effort = h.autonomy.read('demo')['development_effort'] as Map;
      expect(effort['objective'], longText);
      expect(effort['scope'], scope);
      expect(effort['root_execution_id'], root.id);
      expect(
        effort['workspace'],
        Directory(h.tp.projectDir).resolveSymbolicLinksSync(),
      );
      expect(await chrome.eval('window.instructionConfirmCount'), 1);
      expect(jsonEncode(h.store.reviewOf(root)), review);
      expect(h.manager.recent('demo'), hasLength(1));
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
      expect(
        await chrome.eval(
          "document.querySelector('#autonomous-development textarea').getBoundingClientRect().width <= innerWidth",
        ),
        true,
      );
    },
  );
}
