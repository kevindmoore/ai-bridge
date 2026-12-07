import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Adversarial checks of owner authorizations (the code review of
/// 2026-10-30): an authorization permits exactly the protected work the
/// owner approved, never a whole category, through every launch mode; and
/// authorized development and its corrections continue without asking the
/// owner again.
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
    'principal': 'principal-of-the-owner',
  };
  const page = 'Release page';
  const uiPlan =
      'Add per-requirement Approve, Reject and Defer controls to the '
      'Source Review page, with fixture data only.';

  Future<Map<String, Object?>> tool(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> caller = owner,
  }) async => (await h.tools.call(name, {
    'project': 'demo',
    ...args,
  }, caller: caller)).structured;

  /// Finishes [id] and records its review.
  Future<void> finish(String id, {bool accept = true, String? decision}) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    await h.completion(h.manager.get(id)!);
    await h.tool('set_review_status', {
      'execution_id': id,
      'status': accept ? 'reviewed' : 'needs_correction',
      'acceptance_met': accept,
      if (!accept) 'open_issues': ['The decision does not persist on reload.'],
      if (decision != null) ...{
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': decision,
      },
    });
  }

  Future<String> first({String? decision}) async {
    final e = await h.run('Prepare the review queue.');
    await finish(e.id, decision: decision);
    return e.id;
  }

  Future<Map<String, Object?>> launch(
    String follows,
    String assignment, {
    Map<String, Object?> scope = const {},
    bool correction = false,
  }) async => (await h.call('run_claude_task', {
    'assignment': assignment,
    'follows_execution_id': follows,
    if (correction) ...{
      'continuation_kind': 'correction',
      'correction_reason': 'The decision does not persist on reload; fix it.',
    },
    ...scope,
  })).structured;

  Future<void> propose(String assignment, Map<String, Object?> scope) =>
      tool('propose_next_assignment', {
        'assignment': assignment,
        'objective': 'Review page decision controls.',
        'acceptance_criteria': 'Decisions persist after reload.',
        ...scope,
      });

  Future<Map<String, Object?>> approve({
    List<String> operations = const ['significant_ui_change'],
    String scope = 'Decision controls on the Source Review page only.',
  }) => tool('authorize_assignment', {
    'operations': operations,
    'scope': scope,
    'user_request': 'I approve the Source Review UI fix.',
  });

  Matcher refused([String? text]) => throwsA(
    isA<ToolError>().having(
      (x) => x.message,
      'message',
      text == null ? anything : contains(text),
    ),
  );

  const ui = {
    'protected_operations': ['significant_ui_change'],
    'protected_target': page,
  };

  /// The approved plan, launched and finished: (its execution, the grant).
  Future<(String, String)> approvedRun({bool accept = false}) async {
    final a = await first();
    await propose(uiPlan, ui);
    final grant = (await approve())['authorization_id'] as String;
    final run = await launch(a, uiPlan);
    final id = run['execution_id'] as String;
    await finish(id, accept: accept);
    return (id, grant);
  }

  int launched() => h.manager.recent('demo').length;

  group('scope and lineage', () {
    test('legitimate corrections continue without a new approval, through '
        'the verified chain', () async {
      final (id, grant) = await approvedRun();
      final fix = await launch(
        id,
        'Correct the decision persistence.',
        scope: {...ui, 'owner_authorization_id': grant},
        correction: true,
      );
      final fixId = fix['execution_id'] as String;
      await finish(fixId, accept: false);
      // A correction of the correction stays in the lineage.
      final again = await launch(
        fixId,
        'Correct the reload handling once more.',
        scope: {...ui, 'owner_authorization_id': grant},
        correction: true,
      );
      expect(again['execution_id'], isNotNull);
      final a = h.autonomy.authorizations
          .forProject('demo')
          .firstWhere((x) => x['id'] == grant);
      expect(
        [for (final x in a['executions'] as List) (x as Map)['via']],
        ['plan', 'correction', 'correction'],
      );
    });

    test(
      'a reused authorization id for an unrelated plan is refused',
      () async {
        final (id, grant) = await approvedRun(accept: true);
        await expectLater(
          launch(
            id,
            'Redesign the main navigation of the app.',
            scope: {
              'protected_operations': ['significant_ui_change'],
              'owner_authorization_id': grant,
            },
          ),
          refused('needs a new explicit approval'),
        );
      },
    );

    test('the same category on a different target is refused, even as a '
        'correction', () async {
      final (id, grant) = await approvedRun();
      await expectLater(
        launch(
          id,
          'Correct the layout of the Search results page.',
          scope: {
            'protected_operations': ['significant_ui_change'],
            'protected_target': 'Search results page',
            'owner_authorization_id': grant,
          },
          correction: true,
        ),
        refused('another protected target needs a new approval'),
      );
    });

    test('a correction that declares protected operations but omits the '
        'approved target is refused and launches nothing', () async {
      final (id, grant) = await approvedRun();
      final before = launched();
      await expectLater(
        launch(
          id,
          'Correct the decision persistence.',
          scope: {
            'protected_operations': ['significant_ui_change'],
            'owner_authorization_id': grant,
          },
          correction: true,
        ),
        refused('must name the approved protected target'),
      );
      expect(launched(), before);
    });

    test('an unrelated or forged predecessor chain is refused', () async {
      final (_, grant) = await approvedRun();
      // An unrelated execution becomes the latest; a correction of it may
      // not borrow the UI approval.
      final other = h.manager.start(
        'demo',
        'Unrelated routine work.',
        follows: h.manager.recent('demo').first.id,
      );
      await finish(other.id, accept: false);
      await expectLater(
        launch(
          other.id,
          'Correct it with UI changes.',
          scope: {...ui, 'owner_authorization_id': grant},
          correction: true,
        ),
        refused('needs a new explicit approval'),
      );
      // Naming the authorized execution instead of the latest is refused.
      final authorized =
          (h.autonomy.authorizations
                          .forProject('demo')
                          .firstWhere((x) => x['id'] == grant)['executions']
                      as List)
                  .first
              as Map;
      await expectLater(
        launch(
          '${authorized['id']}',
          'Correct the decision persistence.',
          scope: {...ui, 'owner_authorization_id': grant},
          correction: true,
        ),
        refused(),
      );
    });

    test('the approved plan launches once; a replay in another chain is '
        'refused', () async {
      final (id, _) = await approvedRun(accept: true);
      await expectLater(launch(id, uiPlan), refused('already launched'));
    });

    test('a decision authorization never covers a launch', () async {
      final a = await first();
      final e = h.manager.get(a)!;
      await h.tool('set_review_status', {
        'execution_id': a,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Deploy the review site locally.',
      });
      final d = h.decisions.forExecution(e).single['id'] as String;
      final out = await tool('resolve_user_decision', {
        'decision_id': d,
        'user_request': 'I approve deploying the review site locally.',
      });
      await expectLater(
        launch(
          a,
          'Change other UI pages.',
          scope: {...ui, 'owner_authorization_id': out['authorization_id']},
        ),
        refused('approves decision'),
      );
    });
  });

  group('changed owner authorization', () {
    test('an identical grant returns the record in force', () async {
      await first();
      await propose(uiPlan, ui);
      final a = await approve();
      final b = await approve(
        scope: '  Decision controls on the   Source Review page only. ',
      );
      expect(b['unchanged'], isTrue);
      expect(b['authorization_id'], a['authorization_id']);
      expect(h.autonomy.authorizations.forProject('demo'), hasLength(1));
    });

    test('a narrowed approval supersedes the broader one, which can never '
        'authorize again', () async {
      final a = await first();
      await propose(uiPlan, ui);
      final broad = await approve(
        operations: ['significant_ui_change', 'architecture_change'],
        scope: 'Controls and a new review architecture.',
      );
      final narrow = await approve(scope: 'Controls only; no architecture.');
      expect(narrow['authorization_id'], isNot(broad['authorization_id']));
      final old = h.autonomy.authorizations
          .forProject('demo')
          .firstWhere((x) => x['id'] == broad['authorization_id']);
      expect(old['state'], 'superseded');
      expect(old['superseded_by'], narrow['authorization_id']);
      // The superseded broader record is refused by id.
      await expectLater(
        launch(
          a,
          uiPlan,
          scope: {
            'protected_operations': [
              'significant_ui_change',
              'architecture_change',
            ],
            'owner_authorization_id': broad['authorization_id'],
          },
        ),
        refused('superseded'),
      );
      // The plan launch uses the narrow version, which lacks architecture.
      await expectLater(
        launch(
          a,
          uiPlan,
          scope: {
            'protected_operations': ['architecture_change'],
          },
        ),
        refused('not architecture_change'),
      );
      final ok = await launch(a, uiPlan);
      final x = h.manager.get(ok['execution_id'] as String)!;
      expect(
        ((x.continuation!['owner_authorization'] as Map)['id']),
        narrow['authorization_id'],
      );
    });

    test('an expanded approval is a new version too', () async {
      await first();
      await propose(uiPlan, ui);
      final a = await approve();
      final b = await approve(
        operations: ['significant_ui_change', 'architecture_change'],
      );
      expect(b['unchanged'], isFalse);
      expect(
        h.autonomy.authorizations
            .forProject('demo')
            .firstWhere((x) => x['id'] == a['authorization_id'])['state'],
        'superseded',
      );
    });

    test('a changed plan is not covered by the old plan\'s approval', () async {
      final a = await first();
      await propose(uiPlan, ui);
      await approve();
      const changed = '$uiPlan Also restyle the navigation.';
      await propose(changed, ui);
      await expectLater(launch(a, changed), refused('explicit authorization'));
    });

    test('a revoked approval authorizes nothing new', () async {
      final (id, grant) = await approvedRun();
      await tool('revoke_owner_authorization', {
        'authorization_id': grant,
        'user_request': 'I withdraw the Source Review UI approval.',
      });
      await expectLater(
        launch(
          id,
          'Correct the decision persistence.',
          scope: {...ui, 'owner_authorization_id': grant},
          correction: true,
        ),
        refused('revoked'),
      );
    });

    test('a grant must name the plan or a decision', () async {
      await first();
      await expectLater(approve(), refused('names exactly what it approves'));
    });
  });

  group('declarations', () {
    test('a plan declaring significant_ui_change stays protected when the '
        'launch supplies only independent_of_decisions', () async {
      final a = await first(decision: 'Decide the 30 source-review groups.');
      final d = h.decisions.forProject('demo').first['id'] as String;
      await propose(uiPlan, ui);
      await expectLater(
        launch(
          a,
          uiPlan,
          scope: {
            'independent_of_decisions': [d],
          },
        ),
        refused('significant_ui_change'),
      );
      await approve();
      final ok = await launch(
        a,
        uiPlan,
        scope: {
          'independent_of_decisions': [d],
        },
      );
      final x = h.manager.get(ok['execution_id'] as String)!;
      final scope = x.continuation!['scope'] as Map;
      expect(scope['protected_operations'], ['significant_ui_change']);
      expect(scope['protected_target'], page);
      expect(continuationPrompt(x.continuation)!, contains(d));
    });

    test('conflicting declarations are refused, not merged away', () async {
      final a = await first(decision: 'Decide the 30 source-review groups.');
      final d = h.decisions.forProject('demo').first['id'] as String;
      await propose(uiPlan, {
        ...ui,
        'depends_on_decisions': [d],
      });
      await expectLater(
        launch(
          a,
          uiPlan,
          scope: {
            'independent_of_decisions': [d],
          },
        ),
        refused('both a dependency and independent'),
      );
      await expectLater(
        launch(a, uiPlan, scope: {'protected_target': 'Search page'}),
        refused('protected_target'),
      );
      expect(launched(), 1);
    });

    test(
      'an authorization id without protected operations is refused',
      () async {
        final (id, grant) = await approvedRun();
        await expectLater(
          launch(
            id,
            'Correct the decision persistence.',
            scope: {'owner_authorization_id': grant},
            correction: true,
          ),
          refused('declares no protected operation'),
        );
      },
    );
  });

  group('every launch mode', () {
    test('a batch cannot bypass decisions or protected operations; '
        'independent work proceeds with exclusions recorded', () async {
      final a = await first(decision: 'Decide the 30 source-review groups.');
      final d = h.decisions.forProject('demo').first['id'] as String;
      h.autonomy.disable('demo', by: 'test');
      h.batches.start('demo', maxCycles: 3);
      await expectLater(launch(a, uiPlan, scope: ui), refused());
      await expectLater(
        launch(
          a,
          'Record the owner decisions for the 30 groups.',
          scope: {
            'depends_on_decisions': [d],
          },
        ),
        refused('depends on it'),
      );
      // Undeclared independent work needs no declaration either.
      final ok = await launch(a, 'Fix the flaky retrieval unit test.');
      final x = h.manager.get(ok['execution_id'] as String)!;
      expect(x.launchAuthority, 'batch');
      expect(
        (x.continuation!['excluded_decisions'] as List).map(
          (e) => (e as Map)['id'],
        ),
        [d],
      );
    });

    test('an ordinary (manual) assignment passes the same check', () async {
      final a = await first();
      h.autonomy.disable('demo', by: 'test');
      await expectLater(launch(a, uiPlan, scope: ui), refused());
    });
  });

  group('routine development continues', () {
    test('restarting a test or evaluation session needs no approval', () async {
      final a = await first();
      final ok = await launch(
        a,
        'Restart the dedicated evaluation session and rerun the focused '
        'tests.',
      );
      expect(ok['execution_id'], isNotNull);
    });

    test('a replayed launch starts nothing new', () async {
      final (id, grant) = await approvedRun();
      Future<Map<String, Object?>> fix() => launch(
        id,
        'Correct the decision persistence.',
        scope: {...ui, 'owner_authorization_id': grant},
        correction: true,
      );
      final one = await fix();
      final two = await fix();
      expect(two['already_started'], isTrue);
      expect(two['execution_id'], one['execution_id']);
      final a = h.autonomy.authorizations
          .forProject('demo')
          .firstWhere((x) => x['id'] == grant);
      expect(a['executions'], hasLength(2), reason: 'plan + one correction');
    });
  });

  group('code-review findings (2026-10-30)', () {
    test(
      'a grant recorded before lineage tracking cannot replay its plan',
      () async {
        final (id, grant) = await approvedRun(accept: true);
        // An older record: no executions list.
        final f = File(
          '${h.config.stateDir}/decisions/demo-authorizations.json',
        );
        final j = jsonDecode(f.readAsStringSync()) as Map;
        for (final a in j['authorizations'] as List) {
          (a as Map).remove('executions');
        }
        f.writeAsStringSync(jsonEncode(j));
        await expectLater(launch(id, uiPlan), refused('already launched'));
        expect(grant, isNotEmpty);
      },
    );

    test('a "correction" of accepted authorized work is new work, also in a '
        'batch', () async {
      final (id, grant) = await approvedRun(accept: true);
      h.autonomy.disable('demo', by: 'test');
      h.batches.start('demo', maxCycles: 3);
      await expectLater(
        launch(
          id,
          'Add a second review screen as a correction.',
          scope: {...ui, 'owner_authorization_id': grant},
          correction: true,
        ),
        refused('does not need correction'),
      );
    });

    test('re-approving a launched plan with changed words does not reopen '
        'its one launch', () async {
      final (id, _) = await approvedRun(accept: true);
      final v2 = await approve(scope: 'Controls only; nothing else at all.');
      expect(v2['unchanged'], isFalse);
      await expectLater(launch(id, uiPlan), refused('already launched'));
    });

    test('an earlier plan keeps its protected declaration after another plan '
        'is proposed', () async {
      final a = await first();
      await propose(uiPlan, ui);
      await propose('Routine: rerun the focused tests and the analyzer.', {});
      await expectLater(launch(a, uiPlan), refused('significant_ui_change'));
    });
  });
}
