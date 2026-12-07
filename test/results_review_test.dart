import 'dart:convert';
import 'dart:io';
import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';
import 'support.dart';

void main() {
  test(
    'review endpoint preserves selected execution identity, findings and historical successor',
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
        webRoot: legacyMonitorWebRoot,
        port: () => server.port,
      );
      await server.start();
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.close();
        await h.shutdown();
        h.dispose();
      });
      Future<Map> get(Execution e) async {
        final res = await (await client.getUrl(
          Uri.parse(
            'http://127.0.0.1:${server.port}/monitor/api/executions/${e.id}/review',
          ),
        )).close();
        expect(res.statusCode, 200);
        return jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      }

      final old = await h.run('First accepted fixture');
      await h.completion(old);
      await h.call('set_review_status', {
        'execution_id': old.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'note': 'Verified first fixture only.',
      });
      final next = h.manager.start(
        'demo',
        'Second fixture with two verified findings',
        follows: old.id,
      );
      await h.manager.waitFor(next.id, const Duration(seconds: 30));
      await h.completion(next);
      await h.call('set_review_status', {
        'execution_id': next.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note':
            'Evidence count is inaccurate. Scope conclusion is unsupported.',
        'open_issues': [
          'Correct the evidence count.',
          'Remove the unsupported conclusion.',
        ],
      });
      final other = await h.run(
        'Other project remains unreviewed',
        project: 'other',
      );
      await h.completion(other);
      final a = await get(old), b = await get(next), c = await get(other);
      expect(a['execution_id'], old.id);
      expect(a['project'], 'demo');
      expect(a['decision']['note'], 'Verified first fixture only.');
      expect(a['engineering_outcome'], 'milestone_achieved');
      expect(a['current_predecessor'], false);
      expect(a['continuation'], isNull);
      expect(a['post_review'], isNull);
      expect(a['successor']['id'], next.id);
      expect(a['successor']['lifecycle'], 'completed');
      expect(b['decision']['open_issues'], [
        'Correct the evidence count.',
        'Remove the unsupported conclusion.',
      ]);
      expect(b['engineering_outcome'], 'defective_work');
      expect(b['verification'], h.store.read(next)!['verification']);
      expect(b['change_scope'], h.store.read(next)!['change_scope']);
      expect(c['project'], 'other');
      expect(c['decision']['status'], 'not_reviewed');
      expect(c['decision']['note'], isNull);
    },
  );
}
