@Tags(['browser'])
library;

import 'dart:convert';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_cdp.dart';
import 'support_review.dart';
import 'support.dart';

void main() {
  test(
    'visible review updates, history/project scoping, faithful long notes and accessible mobile evidence',
    () async {
      final h = await Harness.create();
      h.monitor
        ..automation = h.automation
        ..completions = h.store;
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
        await h.shutdown();
        h.dispose();
      });
      final old = await h.run('Accepted historical fixture');
      await h.completion(old);
      await h.call('set_review_status', {
        'execution_id': old.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'note': 'Historical acceptance belongs only to this execution.',
      });
      final current = await h.run('Completed fixture waiting for review');
      await h.completion(current);
      final other = await h.run('Unreviewed other project', project: 'other');
      await h.completion(other);
      await chrome.navigate(
        'http://127.0.0.1:${server.port}/monitor/html/#exec=${current.id}',
      );
      await chrome.waitFor(
        "!document.getElementById('review-next').hidden && document.getElementById('rn-state').textContent === 'Awaiting review'",
      );
      expect(
        await chrome.eval("document.getElementById('rn-h').textContent"),
        'Results & Review',
      );
      // Hold an older results response while the independent review changes.
      await chrome.eval(
        """window.savedFetch = window.fetch;
      window.fetch = async (url, options) => {
        const response = await window.savedFetch(url, options);
        if (String(url).endsWith('/results') && window.holdReviewResults) {
          const text = await response.text(); window.reviewResultsCaptured = true;
          await new Promise(resolve => { window.releaseReviewResults = resolve; });
          return new Response(text, { status: response.status, headers: response.headers });
        }
        return response;
      };
      window.holdReviewResults = true; window.pendingReviewResults = loadResults(false); true""",
      );
      await chrome.waitFor('window.reviewResultsCaptured === true');
      final note =
          'Two independently verified documentation defects.\n${List.filled(20, 'Exact retained reviewer explanation with evidence references.').join('\n')}\nFinal limitation is preserved.';
      final issues = [
        'Correct the count: delivered records are not all authenticated.',
        'Remove the claim that every alternative was exhausted.',
      ];
      await h.call('set_review_status', {
        'execution_id': current.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note': note,
        'open_issues': issues,
      });
      await chrome.waitFor(
        "document.getElementById('rn-state').textContent === 'Needs correction'",
      );
      await chrome.eval(
        'window.holdReviewResults = false; window.releaseReviewResults(); window.pendingReviewResults.then(() => true)',
      );
      expect(
        await chrome.eval("document.getElementById('rn-state').textContent"),
        'Needs correction',
        reason: 'older results cannot overwrite the new independent review',
      );
      expect(
        await chrome.eval("document.getElementById('rn-note').textContent"),
        note,
      );
      expect(
        await chrome.eval("document.getElementById('rn-note-box').open"),
        false,
      );
      for (final issue in issues) {
        expect(
          await chrome.eval(
            "[...document.querySelectorAll('#rn-issues .report')].some(x => x.textContent === ${jsonEncode(issue)} && x.getClientRects().length > 0)",
          ),
          true,
        );
      }
      expect(
        await chrome.eval("document.getElementById('rn-summary').textContent"),
        contains('Two independently verified'),
      );
      expect(
        await chrome.eval("document.getElementById('rn-facts').textContent"),
        contains('Not met (independent review)'),
      );
      await chrome.eval("""(async () => {
      const rv = await (await fetch('/monitor/api/executions/${current.id}/review')).json();
      for (const key of ['execution_id', 'project', 'engineering_outcome', 'review_disposition', 'change_scope', 'continuation', 'post_review', 'successor', 'current_predecessor']) delete rv[key];
      // Recorded-like legacy digest: a past failure plus unverified evidence.
      rv.digest = { errors: { unverified: 2 }, open_items: [], failing_runs: [{ command: 'Historical failed check later corrected', seq: 1 }] };
      Review.panel(rv, window.__monitor.S.overview); return true;
    })()""");
      expect(
        await chrome.eval("document.getElementById('rn-state').textContent"),
        'Needs correction',
      );
      expect(
        await chrome.eval(
          "document.getElementById('rn-limitations').textContent",
        ),
        contains('2 unverified'),
      );
      expect(
        await chrome.eval(
          "document.getElementById('rn-limitations').textContent",
        ),
        isNot(contains('Historical failed')),
      );
      final freshContext = await chrome.eval("""(async () => {
      const rv = await (await fetch('/monitor/api/executions/${current.id}/review')).json();
      const project = window.__monitor.S.overview.projects.find(p => p.id === 'demo');
      const latest = project.control.latest_execution;
      project.control.latest_execution = { id: '${old.id}' };
      Review.panel(rv, window.__monitor.S.overview);
      const text = document.getElementById('rn-next').textContent;
      project.control.latest_execution = latest; return text;
    })()""");
      expect(
        freshContext,
        isNot(contains('Historical execution')),
        reason: 'fresh explicit review context overrides stale overview',
      );
      await chrome.eval("window.select('${old.id}', true); true");
      expect(
        await chrome.eval("document.getElementById('review-next').hidden"),
        true,
        reason: 'clear stale findings synchronously',
      );
      await chrome.waitFor(
        "document.getElementById('rn-summary').textContent.includes('Historical acceptance') && !document.getElementById('review-next').hidden",
      );
      expect(
        await chrome.eval("document.getElementById('rn-issues-box').hidden"),
        true,
      );
      expect(
        await chrome.eval("document.getElementById('rn-selected').textContent"),
        contains(old.id),
      );
      await chrome.eval("""(async () => {
      const rv = await (await fetch('/monitor/api/executions/${old.id}/review')).json();
      for (const key of ['execution_id', 'project', 'engineering_outcome', 'review_disposition', 'change_scope', 'continuation', 'post_review', 'successor', 'current_predecessor']) delete rv[key];
      Review.panel(rv, window.__monitor.S.overview); return true;
    })()""");
      expect(
        await chrome.eval("document.getElementById('rn-next').textContent"),
        contains('Historical execution'),
      );

      await chrome.eval(
        "document.getElementById('project-select').value = 'other'; document.getElementById('project-select').dispatchEvent(new Event('change')); true",
      );
      expect(
        await chrome.eval("document.getElementById('review-next').hidden"),
        true,
      );
      await chrome.waitFor(
        "window.__monitor.S.execId === '${other.id}' && !document.getElementById('review-next').hidden",
      );
      expect(
        await chrome.eval("document.getElementById('rn-state').textContent"),
        'Awaiting review',
      );
      expect(
        await chrome.eval("document.getElementById('rn-summary').textContent"),
        isNot(contains('Historical acceptance')),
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
      await chrome.eval("document.getElementById('rn-tests').focus(); true");
      await chrome.send('Input.dispatchKeyEvent', {
        'type': 'keyDown',
        'key': 'Enter',
        'code': 'Enter',
        'windowsVirtualKeyCode': 13,
        'nativeVirtualKeyCode': 13,
        'text': '\r',
        'unmodifiedText': '\r',
      });
      await chrome.send('Input.dispatchKeyEvent', {
        'type': 'keyUp',
        'key': 'Enter',
        'code': 'Enter',
        'windowsVirtualKeyCode': 13,
      });
      await chrome.waitFor("window.__monitor.S.tab === 'tests'");
      expect(
        await chrome.eval(
          "document.getElementById('review-next').getAttribute('aria-labelledby')",
        ),
        'rn-h',
      );
    },
  );
}
