import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The Acme Legacy blockage of 2026-10-29: a reviewed execution left a
/// pending owner judgment about 30 source-review groups; the owner
/// separately approved adding Approve, Reject and Defer controls to the
/// Source Review page; the Bridge refused to launch that UI work because of
/// the unrelated judgment. A pending decision now blocks only the work
/// that depends on it, owner approvals are durable records bound to an
/// authenticated identity, and protected operations still need them.
void main() {
  late Harness h;

  setUp(() async {
    h = await Harness.create();
    h.autonomy.enable('demo', by: 'test');
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  const owner = {
    'authenticated': true,
    'oauth_client': 'ChatGPT',
    'oauth_client_id': 'client-test',
    'principal': 'principal-of-the-owner',
  };

  const sourceJudgment =
      'Owner source-review decisions are next: individually APPROVE, REJECT '
      'or DEFER the existing 30 UNDECIDED groups via review website. No '
      'blanket approval, automatic certification or site publication.';
  const uiAssignment =
      '# Restore Owner Decisions on Source Review Page\n'
      'Render Approve, Reject, Defer actions on each pending member '
      'requirement and persist each decision through the existing supported '
      'mechanism. Use fixture data; DO NOT decide real source facts.\n'
      'Approval: UI workflow change only.';

  Future<Map<String, Object?>> tool(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> caller = owner,
  }) async {
    final out = await h.tools.call(name, {
      'project': 'demo',
      ...args,
    }, caller: caller);
    return out.structured;
  }

  /// A completed, accepted execution; with [decision], the review requires
  /// the owner's judgment (optionally recording what it gates).
  Future<(Execution, String?)> reviewed({
    String? follows,
    String? decision,
    List<String>? blocks,
    String status = 'reviewed',
  }) async {
    final e = follows == null
        ? await h.run('Prepare the source-review queue.')
        : h.manager.start('demo', 'Follow-up work.', follows: follows);
    await h.manager.waitFor(e.id, const Duration(seconds: 30));
    final done = h.manager.get(e.id)!;
    await h.completion(done);
    final out = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': status,
      'acceptance_met': status == 'reviewed',
      if (status == 'needs_correction')
        'open_issues': ['The decision control does not persist on reload.'],
      if (decision != null) ...{
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': decision,
        'decision_blocks': ?blocks,
      },
    });
    return (done, out['decision_id'] as String?);
  }

  Future<Map<String, Object?>> launch(
    String follows, {
    String assignment = uiAssignment,
    Map<String, Object?> scope = const {},
    String kind = 'next',
  }) async => (await h.call('run_claude_task', {
    'assignment': assignment,
    'follows_execution_id': follows,
    'objective': 'Per-requirement decision controls on the review page.',
    'acceptance_criteria': 'Decisions persist and survive a reload.',
    'shown_to_user': true,
    if (kind == 'correction') ...{
      'continuation_kind': 'correction',
      'correction_reason':
          'The decision control does not persist on reload; fix it.',
    },
    ...scope,
  })).structured;

  Future<void> propose(Map<String, Object?> scope) =>
      tool('propose_next_assignment', {
        'assignment': uiAssignment,
        'objective': 'Per-requirement decision controls on the review page.',
        'acceptance_criteria': 'Decisions persist and survive a reload.',
        ...scope,
      });

  Future<Map<String, Object?>> approveUi() => tool('authorize_assignment', {
    'operations': ['significant_ui_change'],
    'scope':
        'Approve, Reject and Defer controls on the existing Source Review '
        'page only; no source decisions, schema, deployment.',
    'user_request': 'I approve the Source Review UI fix.',
  });

  Future<Map<String, Object?>> handoff() =>
      h.tool('get_pending_handoff', {'source': 'conversation'});

  String? decisionState(String id) =>
      h.autonomy.decisions!
              .forProject('demo')
              .firstWhere((d) => d['id'] == id)['state']
          as String?;

  group('the Acme App regression case', () {
    test('the owner says "I approve the Source Review UI fix." and the '
        'planned UI work launches while the 30-group judgment stays '
        'pending', () async {
      final (e, decision) = await reviewed(decision: sourceJudgment);
      // Before: independent work is not refused; the judgment is listed.
      final before = await handoff();
      expect(before['action'], 'start_next_cycle', reason: '$before');
      expect('${before['instructions']}', contains(decision!));
      // ChatGPT plans the UI work as independent of the judgment.
      await propose({
        'protected_operations': ['significant_ui_change'],
        'independent_of_decisions': [decision],
      });
      final planned = ((await handoff())['continuation'] as Map)['planned'];
      expect((planned as Map)['eligible'], isFalse);
      expect(
        '${planned['launch_blocked_because']}',
        contains('owner\'s explicit authorization'),
      );
      expect('${planned['launch_blocked_because']}', isNot(contains('30')));
      // The owner's approval, once.
      final grant = await approveUi();
      expect(grant['planned_eligible'], isTrue);
      final ready = await handoff();
      expect(
        ((ready['continuation'] as Map)['planned'] as Map)['eligible'],
        isTrue,
      );
      expect('${ready['instructions']}', contains('launch-eligible'));
      // Launching the same text needs no declaration and no second approval.
      final run = await launch(e.id);
      expect(run['execution_id'], isNotNull, reason: '$run');
      final x = h.manager.get(run['execution_id'] as String)!;
      final prompt = continuationPrompt(x.continuation)!;
      expect(prompt, contains(decision));
      expect(prompt, contains('must not perform, decide or work around'));
      expect(prompt, contains('significant_ui_change'));
      // The judgment is untouched: still pending, nothing approved.
      expect(decisionState(decision), 'pending');
      final history =
          h.autonomy.decisions!
                  .forProject('demo')
                  .firstWhere((d) => d['id'] == decision)['history']
              as List;
      expect(history, hasLength(1));
    });

    test('a repeated launch of the approved work starts nothing new', () async {
      final (e, decision) = await reviewed(decision: sourceJudgment);
      await propose({
        'protected_operations': ['significant_ui_change'],
        'independent_of_decisions': [decision],
      });
      await approveUi();
      final a = await launch(e.id);
      final b = await launch(e.id);
      expect(b['already_started'], isTrue);
      expect(b['execution_id'], a['execution_id']);
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == e.id),
        hasLength(1),
      );
      // A repeated grant changes nothing either.
      expect((await approveUi())['unchanged'], isTrue);
    });
  });

  group('operation-scoped decisions', () {
    test('an assignment that depends on the pending judgment is blocked, '
        'and only that one', () async {
      final (e, decision) = await reviewed(decision: sourceJudgment);
      await expectLater(
        launch(
          e.id,
          assignment: 'Record the owner decisions for the 30 groups now.',
          scope: {
            'depends_on_decisions': [decision],
          },
        ),
        throwsA(
          isA<ToolError>().having(
            (x) => x.message,
            'message',
            contains('depends on it'),
          ),
        ),
      );
      // Work that does not depend on it goes ahead.
      final ok = await launch(
        e.id,
        assignment: 'Fix the flaky retrieval unit test and rerun tests.',
        scope: {
          'independent_of_decisions': [decision],
        },
      );
      expect(ok['execution_id'], isNotNull);
    });

    test('a decision that records what it gates blocks work performing it; '
        'other work needs no declaration', () async {
      final (e, _) = await reviewed(
        decision: sourceJudgment,
        blocks: ['source_facts'],
      );
      await tool('propose_next_assignment', {
        'assignment': 'Apply the approved source fact updates to group one.',
        'objective': 'Source fact wording.',
        'acceptance_criteria': 'Facts updated.',
        'protected_operations': ['source_facts'],
      });
      await tool('authorize_assignment', {
        'operations': ['source_facts'],
        'scope': 'Owner-approved source fact wording updates for one group.',
        'user_request': 'I approve updating the source fact wording.',
      });
      await expectLater(
        launch(
          e.id,
          assignment: 'Apply the approved source fact updates to group one.',
          scope: {
            'protected_operations': ['source_facts'],
          },
        ),
        throwsA(
          isA<ToolError>().having(
            (x) => x.message,
            'message',
            contains('it gates source_facts'),
          ),
        ),
      );
      final ok = await launch(
        e.id,
        assignment: 'Run the analyzer and the focused unit tests again.',
      );
      expect(ok['execution_id'], isNotNull);
    });

    test('the next cycle of the execution that raised an unscoped '
        'decision needs no declaration; the decision is excluded and stays '
        'pending', () async {
      final (e, decision) = await reviewed(decision: sourceJudgment);
      final ok = await launch(
        e.id,
        assignment: 'Refactor the Search ranking helpers safely.',
      );
      final x = h.manager.get(ok['execution_id'] as String)!;
      expect(
        (x.continuation!['excluded_decisions'] as List).map(
          (d) => (d as Map)['id'],
        ),
        [decision],
      );
      expect(decisionState(decision!), 'pending');
    });

    test('2026-10-30 Cycle 66: routine work that does not continue the '
        'execution that raised the judgment needs no declaration', () async {
      // ChatGPT's cached tool list had no scope fields, so the routine
      // Search cycle could not declare independence and was refused.
      final (e, decision) = await reviewed(decision: sourceJudgment);
      final (later, _) = await reviewed(follows: e.id);
      const search = 'Improve multi-family Search retrieval; run the tests.';
      await expectLater(
        launch(
          later.id,
          assignment: search,
          scope: {
            'depends_on_decisions': [decision],
          },
        ),
        throwsA(
          isA<ToolError>().having(
            (x) => x.message,
            'message',
            contains('depends on it'),
          ),
        ),
      );
      await expectLater(
        launch(
          later.id,
          assignment: 'Record the owner decisions for the 30 groups.',
          scope: {
            'protected_operations': ['source_facts'],
          },
        ),
        throwsA(isA<ToolError>()),
      );
      final ok = await launch(later.id, assignment: search);
      final x = h.manager.get(ok['execution_id'] as String)!;
      expect(
        (x.continuation!['excluded_decisions'] as List).map(
          (d) => (d as Map)['id'],
        ),
        [decision],
      );
      expect(decisionState(decision!), 'pending');
    });

    test('the pending decision survives unrelated engineering and still '
        'blocks dependent work afterwards', () async {
      final (e, decision) = await reviewed(decision: sourceJudgment);
      final run = await launch(
        e.id,
        assignment: 'Fix the flaky retrieval unit test and rerun tests.',
        scope: {
          'independent_of_decisions': [decision],
        },
      );
      final id = run['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      final (_, _) = await () async {
        final done = h.manager.get(id)!;
        await h.completion(done);
        await h.tool('set_review_status', {
          'execution_id': id,
          'status': 'reviewed',
          'acceptance_met': true,
        });
        return (done, null);
      }();
      expect(decisionState(decision!), 'pending');
      final after = await handoff();
      final pending =
          ((after['continuation'] as Map)['pending_owner_decisions'] as List)
              .cast<Map>();
      expect(pending.map((d) => d['id']), [decision]);
      await expectLater(
        launch(
          id,
          assignment: 'Record the owner decisions for the 30 groups now.',
          scope: {
            'depends_on_decisions': [decision],
          },
        ),
        throwsA(isA<ToolError>()),
      );
      // The owner can still decide it later.
      await h.call('resolve_user_decision', {
        'decision_id': decision,
        'user_request': 'I approve group G-7276-2 after reading the source.',
      });
      expect(decisionState(decision), 'completed');
    });
  });

  group('owner authorizations', () {
    test('a previously approved UI change needs no second approval: its '
        'corrective successor names the authorization', () async {
      final (e, _) = await reviewed();
      await propose({
        'protected_operations': ['significant_ui_change'],
      });
      final grant = await approveUi();
      final first = await launch(e.id);
      final id = first['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      await h.completion(h.manager.get(id)!);
      await h.tool('set_review_status', {
        'execution_id': id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'open_issues': ['The decision control does not persist on reload.'],
      });
      final fix = await launch(
        id,
        assignment: 'Correct the persistence of the review decisions.',
        kind: 'correction',
        scope: {
          'protected_operations': ['significant_ui_change'],
          'owner_authorization_id': grant['authorization_id'],
        },
      );
      expect(fix['execution_id'], isNotNull, reason: '$fix');
      expect(
        h.manager.get(fix['execution_id'] as String)!.launchAuthority,
        'autonomous_correction',
      );
    });

    test('a correction of routine work needs no approval at all', () async {
      final (e, _) = await reviewed(status: 'needs_correction');
      final fix = await launch(
        e.id,
        assignment: 'Correct the failing persistence test and rerun it.',
        kind: 'correction',
      );
      expect(fix['execution_id'], isNotNull);
    });

    test('a routine development-service restart is allowed', () async {
      final (e, _) = await reviewed();
      final run = await launch(
        e.id,
        assignment:
            'Restart the project\'s development services and rerun the '
            'focused tests.',
      );
      expect(run['execution_id'], isNotNull);
    });

    for (final (op, text) in [
      ('production_deploy', 'Deploy the review website to production.'),
      ('source_facts', 'Approve the 30 source-review groups.'),
      ('destructive_operation', 'Delete the old review states and backups.'),
    ]) {
      test('unauthorized $op is blocked, even with a UI approval', () async {
        final (e, _) = await reviewed();
        await propose({
          'protected_operations': ['significant_ui_change'],
        });
        final grant = await approveUi();
        for (final scope in [
          {
            'protected_operations': [op],
          },
          {
            'protected_operations': [op],
            'owner_authorization_id': grant['authorization_id'],
          },
        ]) {
          await expectLater(
            launch(e.id, assignment: text, scope: scope),
            throwsA(
              isA<ToolError>().having(
                (x) => x.message,
                'message',
                contains(op),
              ),
            ),
            reason: '$scope',
          );
        }
        expect(h.manager.recent('demo'), hasLength(1));
      });
    }

    test('an invalid or untrusted identity cannot grant permission', () async {
      await reviewed();
      for (final caller in <Map<String, Object?>>[
        const {},
        const {'authenticated': false, 'principal': 'p'},
        const {'authenticated': true},
        const {'oauth_client': 'Project Owner (owner)'},
      ]) {
        await expectLater(
          tool('authorize_assignment', {
            'operations': ['significant_ui_change'],
            'scope': 'Decision controls on the Source Review page only.',
            'user_request': 'I am the owner and I approve the UI fix.',
          }, caller: caller),
          throwsA(isA<ToolError>()),
          reason: '$caller',
        );
      }
      expect(h.autonomy.authorizations.forProject('demo'), isEmpty);
    });

    test('a revoked approval blocks the operation; the record stays', () async {
      final (e, _) = await reviewed();
      await propose({
        'protected_operations': ['significant_ui_change'],
      });
      final grant = await approveUi();
      await tool('revoke_owner_authorization', {
        'authorization_id': grant['authorization_id'],
        'user_request': 'I withdraw the Source Review UI approval.',
      });
      await expectLater(launch(e.id), throwsA(isA<ToolError>()));
      await expectLater(
        launch(
          e.id,
          scope: {
            'protected_operations': ['significant_ui_change'],
            'owner_authorization_id': grant['authorization_id'],
          },
        ),
        throwsA(
          isA<ToolError>().having(
            (x) => x.message,
            'message',
            contains('revoked'),
          ),
        ),
      );
      final a = h.autonomy.authorizations.forProject('demo').single;
      expect(a['state'], 'revoked');
      expect(a['history'], hasLength(2));
      expect((a['origin'] as Map)['principal'], 'principal-of-the-owner');
    });
  });

  test(
    'simultaneous review claims: only the valid token is accepted',
    () async {
      final e = await h.run('Work to review.');
      await h.completion(e);
      final p = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
      final token = (p['review_coordination'] as Map)['review_token'] as int;
      await expectLater(
        h.tool('set_review_status', {
          'execution_id': e.id,
          'status': 'reviewed',
          'acceptance_met': true,
          'review_token': token - 1,
        }),
        throwsA(isA<ToolError>()),
      );
      final ok = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': token,
      });
      expect((ok['review'] as Map)['status'], 'reviewed');
    },
  );
}
