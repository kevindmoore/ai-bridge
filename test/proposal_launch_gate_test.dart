import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_activity.dart';
import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The manager's last check before spawning a queued proposal must use the rule the continuation policy launched it
/// under. Regression: exec_20261116_220708_871f26 followed an accepted review whose evidence still counted one
/// unresolved failed check (seen and accepted by the reviewer, bound in the proposal's evidence identity); the manager
/// held it forever as "the predecessor review or its verified evidence changed" while every surface said
/// "snapshotting working tree / launching".
void main() {
  late Harness h;
  setUp(() async {
    h = await Harness.create();
    h.manager.launchGate = null; // Only the proposal's own predecessor gate.
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  const reviewAt = '2026-11-16T22:06:00.554574Z';

  /// A finished predecessor whose accepted review saw one unresolved failed check, like ead0de.
  Future<(Execution, Map<String, Object?>)> predecessor({
    int unresolvedNew = 0,
  }) async {
    final p = h.manager.start('demo', 'Disposable predecessor MODE=greet');
    await h.manager.waitFor(p.id, const Duration(seconds: 20));
    final f = File('${p.dir}/completion.json');
    while (!f.existsSync() ||
        ((jsonDecode(f.readAsStringSync()) as Map)['verification']
                as Map?)?['evidence_finalized'] !=
            true) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final record = (jsonDecode(f.readAsStringSync()) as Map)
        .cast<String, Object?>();
    record
      ..['review'] = {
        'status': 'reviewed',
        'at': reviewAt,
        'by': 'ChatGPT (set_review_status)',
        'acceptance_met': true,
        'user_decision_required': false,
      }
      ..['verification'] = {
        ...(record['verification'] as Map).cast<String, Object?>(),
        'checks_passed': 6,
        'checks_failed': 1,
        'checks_command_error': 1,
        'unresolved_checks_failed': 1,
        'unresolved_checks_unknown': 1,
      }
      ..['unresolved_new'] = unresolvedNew
      ..['new_regressions'] = 0;
    f.writeAsStringSync(jsonEncode(record));
    return (p, record);
  }

  Execution successor(Execution p, String identity) {
    final project = h.config.project('demo')!;
    final defaults = h.manager.agents.resolve(project);
    return h.manager.start(
      'demo',
      'Disposable queued proposal MODE=greet',
      follows: p.id,
      launchAuthority: 'autonomous',
      agent: defaults.agent,
      requestedModel: defaults.model,
      effort: defaults.effort,
      continuation: {
        'kind': 'next',
        'predecessor': p.id,
        'predecessor_review': {'status': 'reviewed', 'at': reviewAt},
        'proposal': {
          'id': 'proposal_fixture',
          'branch': 'main',
          'review_at': reviewAt,
          'review_evidence_identity': identity,
          'workspace': project.path,
          'continuation_kind': 'next',
          'agent': defaults.agent,
          'model': defaults.model,
          'effort': defaults.effort,
        },
      },
    );
  }

  Future<void> settle(Execution e) async {
    final until = DateTime.now().add(const Duration(seconds: 20));
    while (e.heldReason == null &&
        e.pid == null &&
        DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test(
    'a proposal bound to the unchanged accepted evidence launches despite failed checks the review saw',
    () async {
      final (p, record) = await predecessor();
      final e = successor(p, Execution.reviewEvidenceIdentity(record));
      await settle(e);
      expect(e.heldReason, isNull);
      expect(e.pid, isNotNull);
      await h.manager.waitFor(e.id, const Duration(seconds: 20));
      expect(e.state, ExecutionState.completed);
      // Exactly one successor: the queued execution itself launched, nothing was duplicated.
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == p.id),
        hasLength(1),
      );
    },
  );

  test(
    'changed predecessor evidence still holds, and every surface says held, not snapshotting',
    () async {
      final (p, _) = await predecessor();
      final e = successor(p, 'stale-identity');
      await settle(e);
      expect(e.pid, isNull);
      expect(e.state, ExecutionState.queued);
      expect(e.heldReason, contains('verified evidence changed'));
      final activity = currentActivity(
        m: ExecutionMetrics(),
        lifecycle: 'queued',
        processAlive: null,
        managerPhase: null,
        lastStreamWrite: null,
        heldReason: e.heldReason,
      )!;
      expect(activity['kind'], 'held');
      expect(activity['title'], contains('Held before launch'));
      final progress = await h.tools.call('get_task_result', {
        'execution_id': e.id,
      });
      expect(progress.text, contains('held before launch'));
      expect(progress.text, isNot(contains('snapshotting')));
    },
  );

  test(
    'new unresolved errors the review does not cover hold a next proposal for correction',
    () async {
      final (p, record) = await predecessor(unresolvedNew: 1);
      final e = successor(p, Execution.reviewEvidenceIdentity(record));
      await settle(e);
      expect(e.pid, isNull);
      expect(e.heldReason, contains('held for a correction'));
    },
  );
}
