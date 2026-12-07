import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/decision_aftermath.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

/// After the owner saves a decision the Monitor must say what the project
/// actually does next, from current durable state, never that work started
/// when it did not; the request is idempotent so a retry after a lost
/// acknowledgment records nothing twice.
void main() {
  group('decisionAftermath', () {
    Map<String, Object?> after(String state, [Map<String, Object?> extra = const {}]) =>
        decisionAftermath({
          'state': state,
          'reason': 'why $state',
          'predecessor': 'exec_1',
          ...extra,
        });

    test('only a running execution says work started', () {
      for (final s in [
        'ready',
        'awaiting_review_disposition',
        'awaiting_review',
        'awaiting_next_action',
        'waiting_for_owner',
        'blocked',
        'paused',
        'stopped',
        'manual',
        'no_executions',
        'goal_completed',
      ]) {
        expect(after(s)['work_started'], false, reason: s);
      }
      final running = after('running');
      expect(running['state'], 'running');
      expect(running['work_started'], true);
    });

    test('waiting on ChatGPT says so, since when, and the words to send it',
        () {
      final w = decisionAftermath(
        {
          'state': 'awaiting_next_action',
          'predecessor': 'exec_1',
          'post_review': {
            'state': 'awaiting_next_action',
            'next_actor': 'reviewer',
            'review_at': '2026-11-15T17:33:18Z',
          },
        },
        decision: {
          'id': 'dec-1',
          'project': 'demo',
          'selection': {'option_id': 'A'},
          'resolution': {'at': '2026-11-15T17:33:56Z'},
        },
      );
      expect(w['waiting_for'], 'chatgpt');
      expect(w['work_started'], false);
      expect(w['label'], contains('Waiting for ChatGPT'));
      expect(w['waiting_since'], '2026-11-15T17:33:56Z', reason: 'the later of review and decision');
      expect(
        w['chatgpt_prompt'],
        'Continue demo. I chose option A on decision dec-1. Call get_pending_handoff for demo, then propose the next assignment with propose_next_assignment (follows exec_1).',
      );
      expect(after('running').containsKey('waiting_for'), false);
      expect(after('waiting_for_owner').containsKey('chatgpt_prompt'), false);
    });

    test('each assessment maps to one owner-facing state with its reason', () {
      expect(after('ready', {'launch_now': true})['state'], 'queued');
      final blocked = after('awaiting_review_disposition');
      expect(blocked['state'], 'blocked');
      expect(blocked['blocked_by'], 'review_disposition');
      expect(blocked['reason'], 'why awaiting_review_disposition');
      expect(blocked['label'], contains('No work has started'));
      expect(after('waiting_for_owner')['state'], 'waiting_for_owner');
      expect(after('paused')['blocked_by'], 'owner_control');
      expect(after('goal_completed')['state'], 'idle');
      expect(after('something_new')['state'], 'blocked');
    });
  });

  group('the decision route', () {
    late Harness h;
    late BridgeHttpServer server;
    late HttpClient client;
    late ContinuationReconciler rec;

    setUp(() async {
      h = await Harness.create();
      h.autonomy.enable('demo', by: 'test');
      h.monitor
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      rec = ContinuationReconciler(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        launch: (p, args) async => fail('saving a decision must not launch'),
      );
      h.monitor.reconciler = rec;
      server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
      server.monitor = MonitorRoutes(
        service: h.monitor,
        webRoot: legacyMonitorWebRoot,
        port: () => server.port,
      );
      await server.start();
      client = HttpClient();
    });
    tearDown(() async {
      client.close(force: true);
      await server.close();
      await h.shutdown();
      h.dispose();
      rec.dispose();
    });

    Future<(int, Map<String, Object?>)> send(
      String method,
      String path, {
      Object? body,
    }) async {
      final req = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${server.port}$path'),
      );
      if (method != 'GET') {
        req.headers
          ..set('origin', 'http://127.0.0.1:${server.port}')
          ..set('x-bridge-monitor-action', 'decision')
          ..contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final res = await req.close();
      final text = await res.transform(utf8.decoder).join();
      return (res.statusCode, (jsonDecode(text) as Map).cast<String, Object?>());
    }

    Future<String> raise() async {
      final e = await h.run('Work that raises a decision.');
      await h.completion(e);
      final out = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': false,
        'note': 'Rationale.',
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation':
            'Choose (A) supply the missing material, or (B) defer the experiment indefinitely.',
      });
      return out['decision_id'] as String;
    }

    Map<String, Object?> offered(Map<String, Object?> d, String option) =>
        (d['actions'] as List).cast<Map<String, Object?>>().firstWhere(
          (a) => a['option'] == option,
        );

    test('a saved choice reports its real next state and timings; a repeat records nothing twice', () async {
      final id = await raise();
      final path = '/monitor/api/approvals/demo/$id';
      final (_, open) = await send('GET', path);
      expect(open['after'], isNull, reason: 'an open decision has no aftermath');
      final a = offered(open, 'A');
      final body = {
        'expected_version': open['version'],
        'outcome': 'choose',
        'option': 'A',
        'confirmation': a['confirmation'],
        'request_id': 'req-1',
      };
      final (status, saved) = await send('POST', path, body: body);
      expect(status, 200);
      expect(saved['durable'], true);
      expect((saved['decision'] as Map)['open'], false);
      final next = saved['after'] as Map;
      expect(next['work_started'], false);
      expect(next['state'], isNot('running'));
      expect(h.manager.recent('demo'), hasLength(1), reason: 'saving a decision launched nothing');
      final t = saved['timings'] as Map;
      for (final k in [
        'request_received_at',
        'durable_commit_at',
        'response_sent_at',
        'read_body_ms',
        'durable_commit_ms',
        'status_assessment_ms',
        'server_total_ms',
      ]) {
        expect(t[k], isNotNull, reason: k);
      }
      expect(
        DateTime.parse('${t['request_received_at']}').isAfter(DateTime.parse('${t['durable_commit_at']}')),
        false,
      );

      // The acknowledgment was lost: the same request id again records nothing new.
      final historyBefore = (h.decisions.stored('demo').single['history'] as List).length;
      final (again, repeat) = await send('POST', path, body: body);
      expect(again, 200);
      expect(repeat['unchanged'], true);
      expect((h.decisions.stored('demo').single['history'] as List).length, historyBefore);

      // Reload: the closed decision still carries the same honest state and offers no action.
      final (_, reloaded) = await send('GET', path);
      expect(reloaded['actions'], isEmpty);
      expect((reloaded['after'] as Map)['work_started'], false);
      expect((reloaded['after'] as Map)['state'], next['state']);
    });

    test('a stale version is refused and nothing is recorded', () async {
      final id = await raise();
      final path = '/monitor/api/approvals/demo/$id';
      final (_, open) = await send('GET', path);
      final (status, out) = await send('POST', path, body: {
        'expected_version': 'old',
        'outcome': 'choose',
        'option': 'A',
        'confirmation': offered(open, 'A')['confirmation'],
        'request_id': 'req-stale',
      });
      expect(status, 409);
      expect(out['error'], contains('changed since it was shown'));
      expect(h.decisions.stored('demo').single['state'], 'pending');
    });

    test('a decision of an older execution carries no aftermath of today\'s state', () async {
      final id = await raise();
      final path = '/monitor/api/approvals/demo/$id';
      final (_, open) = await send('GET', path);
      await send('POST', path, body: {
        'expected_version': open['version'],
        'outcome': 'choose',
        'option': 'A',
        'confirmation': offered(open, 'A')['confirmation'],
        'request_id': 'req-old',
      });
      final newer = await h.run('Later work.');
      await h.completion(newer);
      final (_, d) = await send('GET', path);
      expect(d['after'], isNull);
    });
  });
}
