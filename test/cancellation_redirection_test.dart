import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  late Harness h;
  const owner = {
    'authenticated': true,
    'principal': 'test-owner',
    'oauth_client': 'test',
  };

  setUp(() async {
    h = await Harness.create(testCommandPatterns: [r'sh test/check\.sh']);
    h.monitor
      ..automation = h.automation
      ..completions = h.store;
    h.autonomy.enable('demo', by: 'test');
  });

  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<Execution> runAndReview({
    required bool correction,
    bool fail = false,
    String project = 'demo',
  }) async {
    final e = await h.run(
      fail ? 'Initial work for $project. MODE=fail please.' : 'Initial work for $project.',
      project: project,
    );
    await h.completion(e);
    if (fail) {
      expect(e.state, ExecutionState.failed);
    }
    final pending = await h.tool('get_pending_handoff', {
      'project': project,
      'source': 'mcp_event',
    });
    await h.call('get_review_evidence', {
      'project': project,
      'execution_id': e.id,
    });
    await h.call('set_review_status', {
      'project': project,
      'execution_id': e.id,
      'review_token': (pending['review_coordination'] as Map?)?['review_token'],
      'status': correction ? 'needs_correction' : 'reviewed',
      'acceptance_met': !correction,
      'note': correction
          ? 'Verification failed: boundary errors.'
          : 'Independently checked finalized evidence.',
      if (correction) 'open_issues': ['Verification failed: boundary errors.'],
    });
    return e;
  }

  test('queued cancelled execution has no review obligations and does not block handoff', () async {
    final a = await runAndReview(correction: true);

    // Queue a successor and cancel it while queued (no process started).
    final q = h.manager.start('demo', 'Queued corrective successor.', follows: a.id);
    expect(q.startedAt, isNull);
    expect(q.pid, isNull);

    await h.call('stop_claude_task', {
      'project': 'demo',
      'execution_id': q.id,
      'reason': 'Owner requests cancelling to change architecture direction.',
    });

    final cancelled = h.manager.get(q.id)!;
    expect(cancelled.state, ExecutionState.cancelled);
    expect(cancelled.startedAt, isNull);
    expect(cancelled.pid, isNull);

    // Record completion
    await h.store.record(cancelled);

    // 1. Completion record review status must be not_applicable
    final record = h.store.read(cancelled);
    expect((record?['review'] as Map?)?['status'], 'not_applicable');

    // 2. awaitingReview must NOT contain the cancelled queued execution
    final awaiting = h.store.awaitingReview('demo');
    expect(awaiting.map((x) => x['execution_id']), isNot(contains(cancelled.id)));

    // 3. set_review_status must reject reviewing the unstarted execution
    await expectLater(
      h.call('set_review_status', {
        'project': 'demo',
        'execution_id': cancelled.id,
        'status': 'reviewed',
        'acceptance_met': false,
        'review_token': 1,
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('was abandoned before starting a process'),
      )),
    );

    // 4. get_pending_handoff must NOT request review of the cancelled execution
    final handoff = await h.tool('get_pending_handoff', {
      'project': 'demo',
      'source': 'mcp_event',
    });
    expect(handoff['action'], isNot('review'));
  });

  test('owner redirection: propose next assignment following needs_correction creates owner-approved proposal and launches on approval', () async {
    final a = await runAndReview(correction: true);

    // Proposing continuation_kind "next" after a needs_correction predecessor
    // must NOT throw "The continuation kind must match the verified review".
    // It should record an owner-approved proposal (autoStart = false).
    final proposal = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'New architecture direction replacing prior defective approach.',
      'objective': 'Architecture redirection',
      'acceptance_criteria': 'Architecture criteria pass completely.',
    });

    expect(proposal['proposal_id'], isNotNull);
    expect(proposal['continuation_kind'], 'next');
    expect(proposal['continuation_mode'], 'owner_approved');
    expect((proposal['approval'] as Map?)?['state'], 'pending');

    // Launch before owner approval must fail
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': proposal['proposal_id'],
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('owner approval'),
      )),
    );

    // Owner approves the proposal via submit_assignment_decision
    await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
      'outcome': 'approve',
      'user_request': 'Owner approves this new architecture direction.',
    }, caller: owner);

    // Now launching the approved redirection proposal succeeds
    final launched = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
    });

    expect(launched.structured['execution_id'], isNotNull);
    final exec = h.manager.get(launched.structured['execution_id'] as String)!;
    expect(exec.followsExecutionId, a.id);
    expect(exec.continuation?['kind'], 'next');

    // Duplicate launch of the same proposal returns already_started: true
    final repeat = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
    });
    expect(repeat.structured['already_started'], isTrue);
    expect(repeat.structured['execution_id'], exec.id);

    // Launch of a different assignment following the same predecessor is refused
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'follows_execution_id': a.id,
        'assignment': 'Another different assignment following the same predecessor.',
        'objective': 'Another attempt',
        'acceptance_criteria': 'Criteria pass.',
        'shown_to_user': true,
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('already started as'),
      )),
    );
  });

  test('safety gates: protected architecture_change in redirection proposal still requires separate owner authorization', () async {
    final a = await runAndReview(correction: true);

    final proposal = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'New architecture direction: rewrite the core AST layout.',
      'objective': 'Architecture rewrite',
      'acceptance_criteria': 'AST tests pass completely.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'core AST layout',
    });

    // Owner approves the proposal
    await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
      'outcome': 'approve',
      'user_request': 'Owner approves this new architecture proposal.',
    }, caller: owner);

    // Launch MUST fail because protected operation architecture_change is not covered
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': proposal['proposal_id'],
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('architecture_change'),
      )),
    );

    // Now owner authorizes the protected architecture_change operation
    await h.tools.call('authorize_assignment', {
      'project': 'demo',
      'operations': ['architecture_change'],
      'target': 'core AST layout',
      'user_request': 'I authorize the architecture change for core AST layout.',
      'scope': 'core AST layout rewrite for demo',
    }, caller: owner);

    // Now launch succeeds
    final launched = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
    });

    expect(launched.structured['execution_id'], isNotNull);
    final exec = h.manager.get(launched.structured['execution_id'] as String)!;
    expect(exec.followsExecutionId, a.id);
  });

  test('owner redirection after failed predecessor (process failure) launches when approved and authorized', () async {
    final a = await runAndReview(correction: true, fail: true);
    expect(a.state, ExecutionState.failed);

    // Queue and cancel a successor
    final q = h.manager.start('demo', 'Queued corrective successor.', follows: a.id);
    await h.call('stop_claude_task', {
      'project': 'demo',
      'execution_id': q.id,
      'reason': 'Owner requests cancelling to change architecture direction.',
    });

    // Propose an owner redirection with continuation_kind "next" and protected architecture_change
    final proposal = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'Alternative architecture direction following failed process run.',
      'objective': 'Alternative architecture implementation',
      'acceptance_criteria': 'Alternative architecture passes all test gates.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'Alternative architecture prototype',
    });

    expect(proposal['continuation_kind'], 'next');
    expect(proposal['is_redirection'], true);
    expect((proposal['approval'] as Map?)?['state'], 'pending');

    // Negative control: unapproved next proposal following failure cannot launch
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': proposal['proposal_id'],
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('owner approval'),
      )),
    );

    // Grant exact protected authorization
    await h.tools.call('authorize_assignment', {
      'project': 'demo',
      'operations': ['architecture_change'],
      'target': 'Alternative architecture prototype',
      'user_request': 'Authorize alternative architecture prototype for demo.',
      'scope': 'Alternative architecture prototype scope',
    }, caller: owner);

    // Owner approves the redirection proposal via submit_assignment_decision
    // This automatically launches the approved proposal
    final decision = await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
      'outcome': 'approve',
      'user_request': 'Owner approves alternative architecture proposal.',
    }, caller: owner);

    expect(decision.structured['execution_id'], isNotNull);
    final execId = decision.structured['execution_id'] as String;
    final exec = h.manager.get(execId)!;
    expect(exec.followsExecutionId, a.id);

    // Repeated launch request returns already_started: true (starts nothing new)
    final repeat = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
    });
    expect(repeat.structured['already_started'], true);
    expect(repeat.structured['execution_id'], execId);

    // Launching a different assignment following a.id is refused (one successor per predecessor)
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'follows_execution_id': a.id,
        'assignment': 'Completely different task attempting duplicate successor.',
        'objective': 'Duplicate successor attempt',
        'acceptance_criteria': 'Criteria here.',
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('already started'),
      )),
    );
  });

  test('proposal revision that grows its protected scope gets proper versioning and approval invalidation', () async {
    final a = await runAndReview(correction: true);

    const assignmentText = 'Structure-preserving serialization prototype with generic evidence selection.';

    // 1. Create initial proposal
    final initial = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'Serialization prototype',
    });

    final initialId = initial['proposal_id'] as String;
    expect(initialId, isNotNull);

    // Owner approves initial proposal
    await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': initialId,
      'outcome': 'approve',
      'user_request': 'Approve initial serialization proposal.',
    }, caller: owner);

    // 2. Revise the proposal: it now also declares a schema migration.
    final revised = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass, including round-trip tests.',
      'protected_operations': ['architecture_change', 'schema_migration'],
      'protected_target': 'Serialization prototype',
    });

    final revisedId = revised['proposal_id'] as String;
    expect(revisedId, isNotNull);
    expect(revisedId, isNot(equals(initialId)));

    // Approval must be invalidated (reset to pending)
    expect((revised['approval'] as Map?)?['state'], 'pending');

    // Protected operations from priorScope must be retained (not silently broadened or erased)
    final scope = revised['scope'] as Map;
    expect(scope['protected_operations'], containsAll(['architecture_change', 'schema_migration']));
    expect(scope['protected_target'], 'Serialization prototype');

    // Old proposal approval cannot launch the revised proposal
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': revisedId,
      }),
      throwsA(isA<ToolError>().having(
        (e) => e.message,
        'message',
        contains('owner approval'),
      )),
    );

    // Grant exact authorization and approve the revised proposal
    await h.tools.call('authorize_assignment', {
      'project': 'demo',
      'operations': ['architecture_change', 'schema_migration'],
      'target': 'Serialization prototype',
      'user_request': 'Authorize serialization prototype for demo.',
      'scope': 'Serialization prototype scope',
    }, caller: owner);

    await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': revisedId,
      'outcome': 'approve',
      'user_request': 'Approve revised serialization proposal.',
    }, caller: owner);

    // Launch of the approved revised proposal succeeds
    final launched = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': revisedId,
    });
    expect(launched.structured['execution_id'], isNotNull);
  });

  test('redirection launch is not held when predecessor completion has unresolved_new failures', () async {
    final a = await runAndReview(correction: true, fail: true);
    // Inject unresolved_new into predecessor completion record
    final compFile = File('${a.dir}/completion.json');
    final compData = jsonDecode(compFile.readAsStringSync()) as Map<String, dynamic>;
    compData['unresolved_new'] = 2;
    compFile.writeAsStringSync(jsonEncode(compData));

    final proposal = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'Redirection assignment following failure with unresolved items.',
      'objective': 'Redirection objective',
      'acceptance_criteria': 'Criteria pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'Redirection target',
    });

    await h.tools.call('authorize_assignment', {
      'project': 'demo',
      'operations': ['architecture_change'],
      'target': 'Redirection target',
      'user_request': 'Authorize redirection target.',
      'scope': 'Redirection scope',
    }, caller: owner);

    final decision = await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': proposal['proposal_id'],
      'outcome': 'approve',
      'user_request': 'Approve redirection.',
    }, caller: owner);

    final execId = decision.structured['execution_id'] as String;
    final exec = h.manager.get(execId)!;
    expect(exec.heldReason, isNull);
  });

  test('propose_next_assignment can revise protected_target, resetting approval and matching exact authorization', () async {
    final a = await runAndReview(correction: true);
    const assignmentText = 'Implement isolated prototype for selection serialization.';
    const authorizedTarget = 'Isolated V4 selection/serialization prototype and non-shipping Flutter adapter/test path; default app behavior unchanged.';
    const mistypedTarget = 'Same isolated selection prototype';

    // 1. Propose assignment with authorizedTarget first
    final setupPlan = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': authorizedTarget,
    });
    expect(setupPlan['proposal_id'], isNotNull);

    // 2. Authorize the exact target (binds to the current plan)
    final authResult = await h.tools.call('authorize_assignment', {
      'project': 'demo',
      'operations': ['architecture_change'],
      'target': authorizedTarget,
      'user_request': 'Authorize isolated prototype for demo.',
      'scope': 'Prototype scope',
    }, caller: owner);
    final authId = authResult.structured['authorization_id'] as String;

    // 3. Propose with mistyped target and named authorization
    final mistyped = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': mistypedTarget,
      'owner_authorization_id': authId,
    });
    final mistypedId = mistyped['proposal_id'] as String;

    // Verify mistyped proposal is not covered because target doesn't match
    final coverage1 = OwnerAuthorizations(h.manager).cover(
      'demo',
      AssignmentScope.fromJson(
        mistyped['scope'] as Map,
        promptSha: mistyped['sha256'] as String,
      )!,
    );
    expect(coverage1.missing, isNotNull);
    expect(coverage1.missing, contains('target'));

    // 4. Propose again with the corrected target and same prompt text
    final revised = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': authorizedTarget,
      'owner_authorization_id': authId,
    });
    final revisedId = revised['proposal_id'] as String;
    expect(revisedId, isNot(equals(mistypedId)));

    // Approval state is pending and history contains the mistyped proposal
    expect((revised['approval'] as Map?)?['state'], 'pending');
    final history = (h.automation.read('demo')['proposal_history'] as List?) ?? [];
    expect(history.map((p) => (p as Map)['proposal_id']), contains(mistypedId));

    // Revised proposal is now covered by the existing authorization
    final coverage2 = OwnerAuthorizations(h.manager).cover(
      'demo',
      AssignmentScope.fromJson(
        revised['scope'] as Map,
        promptSha: revised['sha256'] as String,
      )!,
    );
    expect(coverage2.missing, isNull);

    // 5. Owner approves the revised proposal
    await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': revisedId,
      'outcome': 'approve',
      'user_request': 'Approve revised proposal.',
    }, caller: owner);

    // 6. Launch succeeds
    final launched = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': revisedId,
    });
    final execId = launched.structured['execution_id'] as String;
    expect(execId, isNotNull);

    // 7. Negative control: duplicate launch returns already_started
    final duplicateLaunch = await h.tools.call('run_claude_task', {
      'project': 'demo',
      'proposal_id': revisedId,
    });
    expect(duplicateLaunch.structured['already_started'], true);
  });

  test('propose_next_assignment target revision to unauthorized target remains blocked', () async {
    final a = await runAndReview(correction: true);
    const assignmentText = 'Implement isolated prototype for selection serialization.';

    // Create proposal with target
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'Initial prototype target',
    });

    // Revise to unauthorized target
    final revised = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'Unauthorized production change',
    });

    final revisedId = revised['proposal_id'] as String;

    // Without authorization, launch must fail with missing authorization / owner approval
    await expectLater(
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': revisedId,
      }),
      throwsA(isA<ToolError>()),
    );
  });

  test('MonitorOwnerActions authorize_and_approve_proposal succeeds on proposal with uncovered owner_authorization_id', () async {
    final a = await runAndReview(correction: true);
    const assignmentText = 'Implement isolated prototype for selection serialization.';

    // 1. Propose with other target first
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'Other target',
    });

    // 2. Authorize other target
    final authResult = await h.tools.call('authorize_assignment', {
      'project': 'demo',
      'operations': ['architecture_change'],
      'target': 'Other target',
      'user_request': 'Authorize other target.',
      'scope': 'Other scope',
    }, caller: owner);
    final otherAuthId = authResult.structured['authorization_id'] as String;

    // 3. Create proposal referencing otherAuthId which does not cover it
    final initial = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': assignmentText,
      'objective': 'Serialization prototype',
      'acceptance_criteria': 'All serialization tests pass.',
      'protected_operations': ['architecture_change'],
      'protected_target': 'My actual target',
      'owner_authorization_id': otherAuthId,
    });
    final proposalId = initial['proposal_id'] as String;

    // In MonitorOwnerActions, owner submits authorize_and_approve_proposal
    final actions = MonitorOwnerActions(
      h.monitor,
      allowLaunch: true,
      launch: (project, args) async =>
          (await h.tools.runOwnerTask({...args, 'project': project})).structured,
    );
    final plan = h.automation.read('demo')['planned'] as Map;
    final version = canonicalSha256(plan);
    final confirmation =
        'Authorize and approve demo $proposalId SHA256 ${plan['sha256']}: architecture_change; target: My actual target. Start this exact assignment once. No other protected work.';
    final res = await actions.submit('demo', {
      'action': 'authorize_and_approve_proposal',
      'proposal_id': proposalId,
      'proposal_version': version,
      'confirmation': confirmation,
    }, remote: false);

    expect(res['authorization_state'], 'granted');
    expect(res['approval_state'], 'approved');
    expect(res['authorization'], isNotNull);
  });

  test('proposal revision cleanly transitions between depends_on_decisions and independent_of_decisions', () async {
    final a = await runAndReview(correction: false);

    // Initial proposal with depends_on_decisions
    final p1 = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'Scope transition test assignment.',
      'objective': 'Test decision transition',
      'acceptance_criteria': 'Passes cleanly.',
      'depends_on_decisions': ['dec-1'],
    });
    expect(p1['proposal_id'], isNotNull);

    // Revise same prompt with independent_of_decisions instead
    final p2 = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'Scope transition test assignment.',
      'objective': 'Test decision transition',
      'acceptance_criteria': 'Passes cleanly.',
      'independent_of_decisions': ['dec-1'],
    });
    expect(p2['proposal_id'], isNotNull);
    final scope = (h.automation.read('demo')['planned'] as Map)['scope'] as Map;
    expect(scope['independent_of_decisions'], ['dec-1']);
    expect(scope['depends_on_decisions'], isEmpty);
  });

  test('owner approval of proposal matching cancelled prompt launches cleanly', () async {
    final a = await runAndReview(correction: false);

    // Queue an execution and cancel it while queued
    final b = h.manager.start('demo', 'Cancelled prompt task.', follows: a.id);
    await h.call('stop_claude_task', {'execution_id': b.id});
    expect(b.state, ExecutionState.cancelled);

    // Propose an assignment with the same prompt that was cancelled
    final prop = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': a.id,
      'continuation_kind': 'next',
      'assignment': 'Cancelled prompt task.',
      'objective': 'Re-run cancelled task with owner approval',
      'acceptance_criteria': 'Passes cleanly.',
    });
    final proposalId = prop['proposal_id'] as String;

    // Owner approves the proposal
    final decision = await h.tools.call('submit_assignment_decision', {
      'project': 'demo',
      'proposal_id': proposalId,
      'outcome': 'approve',
      'user_request': 'Owner authorizes re-running this exact assignment.',
    }, caller: owner);

    // Launch should succeed without allow_repeat error
    expect(decision.structured['execution_id'], isNotNull);
  });
}
