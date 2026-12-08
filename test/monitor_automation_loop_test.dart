import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

/// The real Bridge pipeline with fixture owner/reviewer identities and a fake
/// webhook receiver. No approval or ChatGPT Work run here is a real owner action.
void main() {
  test(
    'Monitor assignment -> event -> fenced review -> owner-scoped automatic correction -> restart -> automatic next cycle exactly once',
    () async {
      final h = await Harness.create(
        testCommandPatterns: [r'sh test/check\.sh'],
      );
      final receiver = <Map>[];
      var unavailable = false;
      Future<WebhookResponse> send(
        Uri _,
        Map<String, String> headers,
        List<int> bytes,
      ) async {
        final body = jsonDecode(utf8.decode(bytes)) as Map;
        if (body['type'] == 'verification') {
          return (
            status: 200,
            body: jsonEncode({'challenge': body['challenge']}),
            error: null,
          );
        }
        if (unavailable) return (status: 503, body: '', error: null);
        receiver.add(body);
        return (status: 200, body: '', error: null);
      }

      final subs = McpEventSubscriptions(
        h.config.stateDir,
        projectIds: () => ['demo', 'other'],
        send: send,
      );
      final subscribed = await subs.subscribe('simulated-work-chat', {
        'name': executionCompleted,
        'arguments': {'project_id': 'demo'},
        'delivery': {
          'mode': 'webhook',
          'url': 'https://receiver.example.com/demo',
          'secret': 'whsec_${base64.encode(List<int>.filled(32, 2))}',
        },
      });
      McpEventOutbox makeOutbox() => McpEventOutbox(
        h.config.stateDir,
        subscriptions: subs,
        lookup: (id) => h.manager.get(id),
        send: send,
        backoff: const [Duration.zero],
      );
      var outbox = makeOutbox();
      ContinuationReconciler? rec;
      ContinuationReconciler reconciler() => rec ??= ContinuationReconciler(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        launch: (p, args) async =>
            '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
      );
      void wire() {
        h.monitor
          ..automation = h.automation
          ..completions = h.store
          ..mcpSubscriptions = subs
          ..mcpOutbox = outbox;
        final prior = h.store.onCompleted;
        h.store.onCompleted = (e) {
          prior?.call(e);
          outbox.enqueue(e);
        };
      }

      wire();
      final server = BridgeHttpServer(
        config: h.config,
        mcp: McpProtocol(h.tools),
      );
      void monitor() {
        server.monitor = MonitorRoutes(
          service: h.monitor,
          webRoot: monitorWebRoot,
          port: () => server.port,
          allowLaunch: true,
          launch: (project, args) async => (await h.tools.runOwnerTask({
            'project': project,
            ...args,
          })).structured,
        );
      }

      monitor();
      await server.start();
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await server.close();
        rec?.dispose();
        outbox.dispose();
        await h.shutdown();
        h.dispose();
      });
      Directory('${h.tp.projectDir}/app').createSync();
      Directory('${h.tp.projectDir}/test').createSync();
      File(
        '${h.tp.projectDir}/test/check.sh',
      ).writeAsStringSync('sh app/greet.sh Owner | grep -q "Hello, Owner!"\n');
      String assignment(int n) =>
          'Project ID: demo\nRepository path: ${h.tp.projectDir}\n'
          'Implement and verify the complete greeting fixture milestone $n. Preserve project identity, check the real shell regression, '
          'record evidence in STATUS, and report all failing checks. MODE=greet ${n == 0 ? 'BREAK' : ''} DELAY=${n == 1 ? 1 : 0}';
      final request = await client.postUrl(
        Uri.parse(
          'http://127.0.0.1:${server.port}/monitor/api/projects/demo/tasks',
        ),
      );
      request.headers.set('X-Bridge-Monitor-Action', 'launch');
      request.headers.contentType = ContentType.json;
      request.write(
        jsonEncode({
          'confirm': 'demo',
          'confirm_workspace': h.tp.projectDir,
          'confirm_branch': 'main',
          'confirm_relationship': 'new',
          'assignment': assignment(0),
          'objective': 'Complete the greeting fixture milestone',
          'acceptance_criteria':
              'The greeting shell regression passes; existing behavior and execution identity are preserved.',
        }),
      );
      final response = await request.close();
      final initial =
          jsonDecode(await response.transform(utf8.decoder).join()) as Map;
      expect(response.statusCode, 200, reason: '$initial');
      var id = initial['execution_id'] as String;
      h.autonomy.enable(
        'demo',
        by: 'One explicit disposable fixture owner effort grant',
        objective: 'Complete the fixture greeting development effort',
        scope:
            'Implement and verify the fixture greeting only; preserve project identity and exclude protected operations.',
        fromExecution: id,
      );
      final effortId =
          (h.autonomy.read('demo')['development_effort'] as Map)['id'];
      final chain = <String>[];
      for (var cycle = 0; cycle < 3; cycle++) {
        await h.manager.waitFor(id, const Duration(seconds: 30));
        var e = h.manager.get(id)!;
        await h.completion(e);
        chain.add(id);
        await outbox.enqueue(e);
        if (cycle == 1) {
          final delivery =
              (outbox.read(eventIdFor(id))!['deliveries'] as Map).values.single
                  as Map;
          expect(delivery['state'], 'failed');
          unavailable = false;
          outbox.retry(eventIdFor(id), subscribed['id'] as String);
        }
        for (
          var wait = 0;
          wait < 100 &&
              !receiver.any((r) => (r['data'] as Map)['execution_id'] == id);
          wait++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          receiver.where((r) => (r['data'] as Map)['execution_id'] == id),
          hasLength(1),
        );
        final event = await h.tool('get_completion_event', {
          'project': 'demo',
          'event_id': eventIdFor(id),
        });
        expect((event['event'] as Map)['duplicate'], false);
        await h.tool('get_completion_event', {
          'project': 'demo',
          'event_id': eventIdFor(id),
        });
        final pending = await h.tool('get_pending_handoff', {
          'project': 'demo',
          'source': 'mcp_event',
        });
        final token = (pending['review_coordination'] as Map)['review_token'];
        await h.call('get_review_evidence', {
          'project': 'demo',
          'execution_id': id,
        });
        final review = {
          'project': 'demo',
          'execution_id': id,
          'review_token': token,
          'status': cycle == 0 ? 'needs_correction' : 'reviewed',
          'acceptance_met': cycle != 0,
          'note': cycle == 0
              ? 'The verified greeting shell check fails because the comma is missing.'
              : 'Independently checked finalized shell-test and change evidence.',
          if (cycle == 0)
            'open_issues': ['The greeting comma regression must pass.'],
        };
        await h.call('set_review_status', review);
        final at = h.store.reviewOf(e)['at'];
        await expectLater(
          h.call('set_review_status', review),
          throwsA(isA<ToolError>()),
        );
        expect(h.store.reviewOf(e)['at'], at);
        if (cycle == 2) {
          await h.tool('record_owner_report', {
            'execution_id': id,
            'summary':
                'The complete fixture development effort is verified and finished.',
            'next_action': 'goal_completed',
            'expected_review_at': at,
            'next_action_reason':
                'All three fixture milestones and their shell regression checks have been independently verified.',
          });
          expect(reconciler().assess('demo')['state'], 'goal_completed');
          break;
        }
        final proposal = await h.tool('propose_next_assignment', {
          'project': 'demo',
          'follows_execution_id': id,
          'assignment': assignment(cycle + 1),
          'objective':
              'Complete verified greeting fixture milestone ${cycle + 1}',
          'acceptance_criteria':
              'The shell check passes and only the selected fixture repository changes.',
          'starts_automatically': true,
          if (cycle == 0) 'continuation_kind': 'correction',
          if (cycle == 0)
            'correction_reason':
                'The independently verified greeting shell regression fails; restore its comma and rerun the check.',
        });
        await Future.wait([
          reconciler().reconcile('demo'),
          reconciler().reconcile('demo'),
        ]);
        final successors = h.manager
            .recent('demo')
            .where((x) => x.followsExecutionId == id)
            .toList();
        expect(successors, hasLength(1));
        final successor = successors.single;
        final duplicate = await h.tools.call('run_claude_task', {
          'project': 'demo',
          'proposal_id': proposal['proposal_id'],
        });
        expect(duplicate.structured['execution_id'], successor.id);
        id = successor.id;
        if (cycle == 0) {
          while (h.manager.get(id)!.pid == null) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          unavailable = true;
          rec!.dispose();
          rec = null;
          outbox.dispose();
          await h.restart();
          expect(
            (h.autonomy.read('demo')['development_effort'] as Map)['id'],
            effortId,
          );
          outbox = makeOutbox();
          wire();
          monitor();
          await h.manager.waitFor(id, const Duration(seconds: 30));
          e = h.manager.get(id)!;
          await h.completion(e);
          await reconcileMissedCompletion(
            'demo',
            executions: h.manager,
            completions: h.store,
            outbox: outbox,
          );
        }
      }
      expect(chain, hasLength(3));
      expect(h.manager.recent('demo'), hasLength(3));
      expect(h.manager.recent('other'), isEmpty);
      expect(subs.all(), hasLength(1));
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/monitor/api/overview'),
      );
      final res = await req.close();
      final overview =
          jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      final project = (overview['projects'] as List).cast<Map>().firstWhere(
        (p) => p['id'] == 'demo',
      );
      expect(
        (project['executions'] as List).cast<Map>().map((x) => x['id']).toSet(),
        chain.toSet(),
      );
    },
  );
}
