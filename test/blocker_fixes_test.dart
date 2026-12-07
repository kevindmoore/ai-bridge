import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Fixes found in the Monitor/approval investigation: a workspace mismatch is the owner's to resolve (and says so), and a
/// correction is not held to the new-hypothesis rule of the rejected experiment it repairs.
void main() {
  late Harness h;
  late ContinuationReconciler rec;
  setUp(() async {
    h = await Harness.create(testCommandPatterns: [r'sh test/check\.sh']);
    Directory('${h.tp.projectDir}/app').createSync();
    Directory('${h.tp.projectDir}/test').createSync();
    File(
      '${h.tp.projectDir}/app/greet.sh',
    ).writeAsStringSync('printf \'Hello, %s!\\n\' "\$1"\n');
    File('${h.tp.projectDir}/test/check.sh').writeAsStringSync(
      'sh app/greet.sh Owner | grep -q "Hello, Owner!" && echo "All tests passed!"\n',
    );
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async =>
          '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    h.tools.review!
      ..reconciler = rec
      ..summaries = ProjectSummaries(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        reconciler: rec,
      );
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });
  Future<Execution> rejected({
    String mode = 'reject_experiment',
    List<String>? issues,
  }) async {
    final e = await h.run(
      'Evaluate one substantial disposable hypothesis against its predeclared gate and restore a rejected candidate. MODE=$mode',
    );
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': false,
      'note':
          'Independent investigation valid, candidate rejected against the predeclared gate; no product improvement retained.',
      'open_issues': ?issues,
    });
    return e;
  }

  Future<Map<String, Object?>> disposition(
    Execution e, {
    String id = 'rejected-heading-hypothesis',
    String preserved = 'reverted',
  }) => h.tool('record_owner_report', {
    'execution_id': e.id,
    'summary':
        'Independently verified candidate rejection, unchanged production baseline and passing restored-baseline tests.',
    'engineering_outcome': 'valid_rejected_experiment',
    'expected_review_at': h.store.reviewOf(e)['at'],
    'hypothesis_id': id,
    'candidate_disposition': preserved,
  });
  void grant(Execution e) {
    h.autonomy.enable(
      'demo',
      by: 'Explicit disposable fixture owner',
      objective: 'Improve the fixture greeting behavior',
      scope:
          'Routine greeting investigation and implementation only; independently review every candidate and exclude protected operations.',
      fromExecution: e.id,
    );
  }

  Future<Map<String, Object?>> plan(
    Execution e, {
    String? hypothesis = 'different-evidence-backed-hypothesis',
    bool auto = true,
    String? text,
  }) => h.tool('propose_next_assignment', {
    'project': 'demo',
    'follows_execution_id': e.id,
    'assignment':
        text ??
        'Implement and verify a different evidence-backed greeting mechanism, preserving its baseline and focused controls. MODE=greet',
    'objective': 'Complete the different greeting milestone',
    'acceptance_criteria':
        'Greeting checks pass, no baseline safety gate is weakened.',
    'starts_automatically': auto,
    'hypothesis_id': ?hypothesis,
  });

  test('a changed effort workspace is an owner blocker naming both folders, not a reviewer republish', () async {
    final e = await rejected();
    grant(e);
    await disposition(e);
    expect(h.autonomy.gate('demo', e.id), isNull);
    final path = '${h.config.stateDir}/autonomy/demo.json';
    final state = (jsonDecode(File(path).readAsStringSync()) as Map).cast<String, Object?>();
    final effort = (state['development_effort'] as Map).cast<String, Object?>();
    effort['workspace'] = '/authorized/elsewhere';
    File(path).writeAsStringSync(jsonEncode({...state, 'development_effort': effort}));
    final block = h.autonomy.check('demo', e.id)!;
    expect(block.code, 'effort_workspace');
    expect(block.reason, contains('/authorized/elsewhere'));
    expect(block.reason, contains('Only the owner'));
    expect(blockerActor(block.code), 'owner');
    expect(blockerAffectedScope(block.code), 'project');
    expect(blockerResolvingAction(block.code, executionId: e.id), contains('Settings'));
    expect(ContinuationReconciler.nextActor('blocked', blockedBy: block.code), 'owner');
    // The reviewer-fixable variant is unchanged.
    expect(blockerActor('effort_scope'), contains('proposing reviewer'));
  });

  test('a correction or routine work after a rejected experiment needs no hypothesis_id', () async {
    final e = await rejected();
    grant(e);
    await disposition(e);
    // Routine work that declares no experiment tests no hypothesis (owner rule, 2026-11-23).
    expect(h.automation.rejectedHypothesisBlock('demo', e.id, null, 'sha-new'), isNull);
    // Repeating the exact rejected assignment is still refused.
    expect(h.automation.rejectedHypothesisBlock('demo', e.id, null, e.promptSha256), contains('already rejected'));
    expect(h.automation.rejectedHypothesisBlock('demo', e.id, null, 'sha-new', continuationKind: 'correction'), isNull);
    expect(
      h.automation.rejectedHypothesisBlock('demo', e.id, null, e.promptSha256 ?? 'x', continuationKind: 'correction'),
      contains('already rejected'),
    );
    expect(
      h.automation.rejectedHypothesisBlock('demo', e.id, 'rejected-heading-hypothesis', 'sha-new', continuationKind: 'correction'),
      contains('already rejected'),
    );
  });
}
