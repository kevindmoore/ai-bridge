import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  test(
    'one scoped grant carries rejected experiment, different next, defect and correction through four reviewed cycles',
    () async {
      final h = await Harness.create(
        testCommandPatterns: [r'sh test/check\.sh'],
      );
      Directory('${h.tp.projectDir}/app').createSync();
      Directory('${h.tp.projectDir}/test').createSync();
      final baseline = 'printf \'Hello, %s!\\n\' "\$1"\n';
      File('${h.tp.projectDir}/app/greet.sh').writeAsStringSync(baseline);
      File('${h.tp.projectDir}/test/check.sh').writeAsStringSync(
        'sh app/greet.sh Owner | grep -q "Hello, Owner!" && echo "All tests passed!"\n',
      );
      final received = <Map>[];
      var interrupted = false;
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
        if (interrupted) return (status: 503, body: '', error: null);
        received.add(body);
        return (status: 200, body: '', error: null);
      }

      final subs = McpEventSubscriptions(
        h.config.stateDir,
        projectIds: () => ['demo', 'other'],
        send: send,
      );
      final sub = await subs.subscribe('fixture-work', {
        'name': executionCompleted,
        'arguments': {'project_id': 'demo'},
        'delivery': {
          'mode': 'webhook',
          'url': 'https://receiver.example.com/fixture',
          'secret': 'whsec_${base64.encode(List<int>.filled(32, 3))}',
        },
      });
      McpEventOutbox outbox() => McpEventOutbox(
        h.config.stateDir,
        subscriptions: subs,
        lookup: h.manager.get,
        send: send,
        backoff: const [Duration.zero],
      );
      var box = outbox();
      ContinuationReconciler? rec;
      void wire() {
        rec = ContinuationReconciler(
          h.manager,
          automation: h.automation,
          recordOf: h.store.read,
          launch: (p, args) async =>
              '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
        );
        h.tools.review!.reconciler = rec;
        final prior = h.store.onCompleted;
        h.store.onCompleted = (e) {
          prior?.call(e);
          box.enqueue(e);
        };
      }

      wire();
      addTearDown(() async {
        rec?.dispose();
        box.dispose();
        await h.shutdown();
        h.dispose();
      });
      String assignment(int cycle) =>
          'Complete the substantial fixture milestone $cycle with retained evidence and focused verification. ${cycle == 0 ? 'MODE=reject_experiment' : 'MODE=greet'} ${cycle == 2 ? 'BREAK' : ''}';
      var execution = h.manager.start('demo', assignment(0));
      h.autonomy.enable(
        'demo',
        by: 'One explicit fixture-only owner grant',
        objective: 'Complete the fixture greeting effort',
        scope:
            'Investigate greeting hypotheses, preserve rejected baselines, implement verified improvements and correct actual defects; protected operations excluded.',
        fromExecution: execution.id,
      );
      final chain = <String>[];
      Map? rejectedReview;
      for (var cycle = 0; cycle < 4; cycle++) {
        await h.manager.waitFor(execution.id, const Duration(seconds: 30));
        execution = h.manager.get(execution.id)!;
        await h.completion(execution);
        chain.add(execution.id);
        await box.enqueue(execution);
        if (cycle == 1) {
          final delivery =
              (box.read(eventIdFor(execution.id))!['deliveries'] as Map)
                      .values
                      .single
                  as Map;
          expect(delivery['state'], 'failed');
          interrupted = false;
          box.retry(eventIdFor(execution.id), sub['id'] as String);
        }
        for (
          var wait = 0;
          wait < 100 &&
              !received.any(
                (r) => (r['data'] as Map)['execution_id'] == execution.id,
              );
          wait++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(
          received.where(
            (r) => (r['data'] as Map)['execution_id'] == execution.id,
          ),
          hasLength(1),
        );
        await h.tool('get_completion_event', {
          'project': 'demo',
          'event_id': eventIdFor(execution.id),
        });
        await h.tool('get_completion_event', {
          'project': 'demo',
          'event_id': eventIdFor(execution.id),
        });
        final handoff = await h.tool('get_pending_handoff', {
          'project': 'demo',
          'source': 'mcp_event',
        });
        await h.call('get_review_evidence', {
          'project': 'demo',
          'execution_id': execution.id,
        });
        final args = {
          'project': 'demo',
          'execution_id': execution.id,
          'review_token':
              (handoff['review_coordination'] as Map)['review_token'],
          'status': cycle == 2 ? 'needs_correction' : 'reviewed',
          'acceptance_met': cycle != 0 && cycle != 2,
          'note': cycle == 0
              ? 'Investigation valid; frozen gate rejected the candidate, baseline restored; product target unmet.'
              : 'Independent fixture review of finalized verification and change evidence.',
          if (cycle == 2)
            'open_issues': [
              'The retained greeting lacks its required comma; fix it and verify the real shell check.',
            ],
        };
        await h.call('set_review_status', args);
        await expectLater(
          h.call('set_review_status', args),
          throwsA(isA<ToolError>()),
        );
        if (cycle == 0) {
          rejectedReview = Map.of(h.store.read(execution)!['review'] as Map);
          expect(
            File('${h.tp.projectDir}/app/greet.sh').readAsStringSync(),
            baseline,
          );
          expect(h.store.reviewOf(execution)['acceptance_met'], false);
          await h.tool('record_owner_report', {
            'project': 'demo',
            'execution_id': execution.id,
            'summary':
                'Independently verified gate rejection, complete restored baseline and passing retained checks; no product improvement demonstrated.',
            'engineering_outcome': 'valid_rejected_experiment',
            'expected_review_at': rejectedReview['at'],
            'hypothesis_id': 'rejected-heading-dedup',
            'candidate_disposition': 'reverted',
          });
          expect(h.store.read(execution)!['review'], rejectedReview);
          expect(h.autonomy.kindFor(execution), 'next');
        }
        if (cycle == 3) {
          await h.tool('record_owner_report', {
            'execution_id': execution.id,
            'summary':
                'All defined disposable greeting milestones and correction checks are complete.',
            'next_action': 'goal_completed',
            'expected_review_at': h.store.reviewOf(execution)['at'],
            'next_action_reason':
                'The owner-scoped fixture behavior and all required focused checks are independently verified.',
          });
          expect(rec!.assess('demo')['state'], 'goal_completed');
          break;
        }
        final proposalArgs = {
          'project': 'demo',
          'follows_execution_id': execution.id,
          'assignment': assignment(cycle + 1),
          'objective': 'Complete fixture milestone ${cycle + 1}',
          'acceptance_criteria':
              'Focused greeting checks pass; original evidence and owner scope are preserved.',
          'starts_automatically': true,
          'hypothesis_id': 'different-approach-${cycle + 1}',
          if (cycle == 2) 'continuation_kind': 'correction',
          if (cycle == 2)
            'correction_reason':
                'Fix the independently verified missing comma; rerun the real greeting shell check.',
        };
        final proposal = await h.tool('propose_next_assignment', proposalArgs);
        final duplicate = await h.tool('propose_next_assignment', proposalArgs);
        expect(duplicate['proposal_id'], proposal['proposal_id']);
        await Future.wait([rec!.reconcile('demo'), rec!.reconcile('demo')]);
        final successors = h.manager
            .recent('demo')
            .where((x) => x.followsExecutionId == execution.id)
            .toList();
        expect(successors, hasLength(1));
        final launched = await h.tools.call('run_claude_task', {
          'project': 'demo',
          'proposal_id': proposal['proposal_id'],
        });
        expect(launched.structured['execution_id'], successors.single.id);
        execution = successors.single;
        if (cycle == 0) {
          while (execution.pid == null) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          interrupted = true;
          rec!.dispose();
          box.dispose();
          await h.restart();
          box = outbox();
          wire();
          execution = h.manager.get(execution.id)!;
        }
      }
      expect(chain, hasLength(4));
      expect(h.manager.recent('demo'), hasLength(4));
      expect(h.manager.recent('other'), isEmpty);
      expect(subs.all(), hasLength(1));
      expect(
        h.store.read(h.manager.get(chain.first)!)!['review'],
        rejectedReview,
      );
      expect(h.autonomy.enabled('other'), false);
    },
  );
}
