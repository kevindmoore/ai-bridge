import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  late Harness h;
  ContinuationReconciler? reconciler;
  const owner = {
    'authenticated': true,
    'principal': 'proposal-owner',
    'oauth_client': 'test',
  };
  const assignment = 'Extend the parser with verified boundary cases.';
  const reason =
      'The verified boundary test fails for empty input; fix and rerun it.';

  setUp(() async {
    h = await Harness.create(testCommandPatterns: [r'sh test/check\.sh']);
  });
  tearDown(() async {
    reconciler?.dispose();
    reconciler = null;
    await h.shutdown();
    h.dispose();
  });

  Future<Execution> reviewed({
    bool correction = false,
    String project = 'demo',
  }) async {
    final e = await h.run(
      'Initial disposable work for $project.',
      project: project,
    );
    await h.completion(e);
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
          ? reason
          : 'Independently checked the finalized evidence.',
      if (correction) 'open_issues': [reason],
    });
    return e;
  }

  Future<Map<String, Object?>> propose(
    Execution e, {
    Map<String, Object?> extra = const {},
  }) => h.tool('propose_next_assignment', {
    'project': e.projectId,
    'follows_execution_id': e.id,
    'assignment': assignment,
    'objective': 'Parser boundary cases',
    'acceptance_criteria': 'Boundary tests pass and existing tests stay green.',
    'milestone_number': 7,
    'milestone_name': 'Parser reliability',
    ...extra,
  });

  Future<ToolOutput> decide(
    Map p, {
    String outcome = 'approve',
    Map<String, Object?> caller = owner,
    String project = 'demo',
  }) => h.tools.call('submit_assignment_decision', {
    'project': project,
    'proposal_id': p['proposal_id'],
    'outcome': outcome,
    'user_request': 'I $outcome this exact proposed parser assignment.',
  }, caller: caller);

  Future<ToolOutput> launch(Map p, {Map<String, Object?> extra = const {}}) =>
      h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': p['proposal_id'],
        ...extra,
      });

  List<Execution> successors(Execution e) => h.manager
      .recent(e.projectId)
      .where((x) => x.followsExecutionId == e.id)
      .toList();

  Future<void> settle(Execution e) async {
    await h.manager.waitFor(e.id, const Duration(seconds: 30));
    await h.completion(h.manager.get(e.id)!);
  }

  ContinuationReconciler rec() => reconciler ??= ContinuationReconciler(
    h.manager,
    automation: h.automation,
    recordOf: h.store.read,
    launch: (p, args) async =>
        '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
  );

  test(
    'accepted review persists complete exact proposal without truncation',
    () async {
      final e = await reviewed();
      final longCriteria = 'Verify all parser cases. ' * 250;
      final p = await propose(e, extra: {'acceptance_criteria': longCriteria});
      expect(p['follows_execution_id'], e.id);
      expect(p['review_outcome'], 'accepted');
      expect(p['continuation_kind'], 'next');
      expect(p['acceptance_criteria'], longCriteria.trim());
      expect(p['assignment'], assignment);
      expect(p['branch'], 'main');
      expect((p['approval'] as Map)['state'], 'pending');
      expect(rec().assess('demo')['state'], 'waiting_for_owner');
      expect(successors(e), isEmpty);
    },
  );

  test(
    'correction retains exact findings, rerun tests and milestone identity',
    () async {
      final first = h.manager.start(
        'demo',
        'Disposable numbered milestone.',
        milestoneNumber: 4,
        milestoneName: 'Initial milestone',
      );
      await settle(first);
      await h.call('set_review_status', {
        'execution_id': first.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note': reason,
        'open_issues': [reason],
      });
      final p = await propose(
        first,
        extra: {
          'continuation_kind': 'correction',
          'correction_reason': reason,
          'tests_to_rerun': 'dart test test/parser_test.dart',
        },
      );
      expect(p['review_outcome'], 'needs_correction');
      expect(p['milestone_number'], 4);
      expect(p['milestone_name'], 'Initial milestone');
      final result = await decide(p);
      expect(result.structured['execution_id'], isNotNull);
      final next = successors(first).single;
      expect(next.milestoneNumber, 4);
      expect(next.correctionAttempt, 1);
      expect(next.continuation!['reason'], reason);
      expect(
        next.continuation!['tests_to_rerun'],
        'dart test test/parser_test.dart',
      );
      await settle(next);
    },
  );

  test(
    'owner approval launches and simultaneous duplicate approvals return one execution',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      final results = await Future.wait([decide(p), decide(p)]);
      expect(
        results.map((r) => r.structured['execution_id']).toSet(),
        hasLength(1),
      );
      expect(results.first.structured['execution_id'], isNotNull);
      expect(successors(e), hasLength(1));
      final again = await launch(p);
      expect(again.structured['already_started'], true);
      await settle(successors(e).single);
    },
  );

  test(
    'rejected proposal cannot launch even with autonomous authority',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      await decide(p, outcome: 'reject');
      h.autonomy.enable('demo', by: 'test owner');
      await rec().reconcile('demo');
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      expect(successors(e), isEmpty);
    },
  );

  test(
    'autonomy is explicit; enabled automation alone grants no launch',
    () async {
      final e = await reviewed();
      await propose(e, extra: {'starts_automatically': true});
      expect(h.automation.stateOf('demo'), 'enabled');
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
      h.autonomy.enable('demo', by: 'test owner');
      await rec().reconcile('demo');
      expect(successors(e), hasLength(1));
      await settle(successors(e).single);
    },
  );

  for (final control in ['paused', 'stopped']) {
    test(
      '$control retains approval durably without launching; other project still runs',
      () async {
        final e = await reviewed();
        final p = await propose(e);
        if (control == 'paused') {
          h.automation.pause('demo', by: 'test');
        } else {
          await h.automation.stop('demo', by: 'test');
        }
        final r = await decide(p);
        expect(r.structured['launch_state'], 'blocked');
        await rec().reconcile('demo');
        expect(successors(e), isEmpty);
        final other = await h.run(
          'Independent other project work.',
          project: 'other',
        );
        expect(other.state, ExecutionState.completed);
      },
    );
  }

  test(
    'protected architecture cannot be authorized by proposal approval',
    () async {
      final e = await reviewed();
      final p = await propose(
        e,
        extra: {
          'protected_operations': ['architecture_change'],
          'protected_target': 'Parser architecture',
        },
      );
      h.autonomy.enable('demo', by: 'test');
      final r = await decide(p);
      expect(r.structured['launch_state'], 'blocked');
      expect(
        '${r.structured['launch_blocked_because']}',
        contains('authorization'),
      );
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
    },
  );

  test(
    'approval needs authenticated owner identity and rejects other project',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      await expectLater(decide(p, caller: const {}), throwsA(isA<ToolError>()));
      await expectLater(decide(p, project: 'other'), throwsA(isA<ToolError>()));
      await expectLater(
        propose(
          e,
          extra: {
            'follows_execution_id': (await reviewed(project: 'other')).id,
          },
        ),
        throwsA(isA<ToolError>()),
      );
      expect(successors(e), isEmpty);
    },
  );

  test(
    'an edit within the approved scope keeps the approval (the owner\'s rule); '
    'growth asks again; the approved text cannot be bypassed',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      h.automation.pause('demo', by: 'test');
      await decide(p);
      final edited = await propose(
        e,
        extra: {'acceptance_criteria': 'A different adoption gate must pass.'},
      );
      expect(edited['proposal_id'], isNot(p['proposal_id']));
      expect((edited['approval'] as Map)['state'], 'approved');
      expect((edited['approval'] as Map)['carried_from'], p['proposal_id']);
      final grown = await propose(
        e,
        extra: {
          'acceptance_criteria': 'A different adoption gate must pass.',
          'protected_operations': ['schema_migration'],
          'protected_target': 'The fixture schema',
        },
      );
      expect((grown['approval'] as Map)['state'], 'pending');
      await expectLater(decide(p), throwsA(isA<ToolError>()));
      await expectLater(
        launch(
          edited,
          extra: {'assignment': 'Bypass by replacing the approved prompt.'},
        ),
        throwsA(isA<ToolError>()),
      );
      await expectLater(
        h.call('run_claude_task', {
          'assignment': 'Bypass by omitting the proposal id.',
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
      );
      expect(successors(e), isEmpty);
    },
  );

  test(
    'pending proposal and approved manual continuation survive service restart',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      await h.restart();
      expect(
        (h.automation.read('demo')['planned'] as Map)['proposal_id'],
        p['proposal_id'],
      );
      expect(rec().assess('demo')['state'], 'waiting_for_owner');
      // A crash after recording approval but before dispatch must recover.
      h.automation.decideProposal(
        'demo',
        p['proposal_id'] as String,
        outcome: 'approve',
        userRequest: 'I approve this exact pending assignment.',
        caller: owner,
      );
      final ready = h.automation.continuation.evaluate('demo')!;
      expect(ready.authorized, isTrue);
      expect(ready.blockedBecause, isNull);
      expect(ready.authorization, 'exact_proposal_approved');
      reconciler!.dispose();
      reconciler = null;
      await h.restart();
      await rec().reconcile('demo', trigger: 'start');
      expect(successors(e), hasLength(1));
      await settle(successors(e).single);
    },
  );

  for (final reportFirst in [false, true]) {
    test(
      'reviewer ends without launch; report ${reportFirst ? 'before' : 'after'} proposal is not a scheduling gate',
      () async {
        final e = await reviewed();
        h.autonomy.enable('demo', by: 'test');
        if (reportFirst) {
          await h.call('record_owner_report', {
            'execution_id': e.id,
            'summary':
                'The review is accepted; the next assignment is being prepared.',
          });
        }
        await propose(e);
        // No ChatGPT callback, report or reviewer liveness is needed once
        // the exact proposal is durable and explicitly authorized.
        await rec().reconcile('demo');
        expect(successors(e), hasLength(1));
        if (!reportFirst) {
          await h.call('record_owner_report', {
            'execution_id': e.id,
            'summary':
                'Accepted and launched the authorized next parser assignment.',
            'successor_execution_id': successors(e).single.id,
          });
        }
        await rec().reconcile('demo');
        expect(successors(e), hasLength(1));
        await settle(successors(e).single);
      },
    );
  }

  test('no proposal is explicit idle; no objective is invented', () async {
    await reviewed();
    h.autonomy.enable('demo', by: 'test');
    expect((await rec().reconcile('demo'))['state'], 'awaiting_next_action');
    expect(h.manager.recent('demo'), hasLength(1));
  });

  test(
    'duplicate completion events preserve fenced independent review ownership',
    () async {
      final e = await h.run('Disposable review ownership check.');
      await h.completion(e);
      final first = await h.tool('get_pending_handoff', {
        'source': 'mcp_event',
      });
      await h.call('get_review_evidence', {'execution_id': e.id});
      final conflict = await h.tool('get_pending_handoff', {
        'source': 'github_event',
      });
      expect(conflict['action'], 'wait');
      final token = (first['review_coordination'] as Map)['review_token'];
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': token,
      });
      await h.call('get_completion_event', {'execution_id': e.id});
      await h.call('get_completion_event', {'execution_id': e.id});
      final reviewedAt = h.store.reviewOf(e)['at'];
      await expectLater(
        h.call('set_review_status', {
          'execution_id': e.id,
          'status': 'reviewed',
          'acceptance_met': true,
          'review_token': token,
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.store.reviewOf(e)['at'], reviewedAt);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'owner-cancelled predecessor never recovers from assignment approval',
    () async {
      final out = await h.call('run_claude_task', {
        'assignment': 'Disposable task to cancel. MODE=sleep',
      });
      final id = out.structured['execution_id'] as String;
      while (h.manager.get(id)!.pid == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await h.automation.cancelExecution(id, by: 'test owner');
      final e = h.manager.get(id)!;
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note': reason,
      });
      final p = await propose(
        e,
        extra: {'continuation_kind': 'correction', 'correction_reason': reason},
      );
      final r = await decide(p);
      expect(r.structured['launch_state'], 'blocked');
      expect(successors(e), isEmpty);
    },
  );

  test(
    'stale review, newer execution, branch changes and manual no-proposal bypass are refused',
    () async {
      final e = await reviewed();
      await expectLater(
        h.call('run_claude_task', {
          'assignment': assignment,
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
      );
      final p = await propose(e);
      h.tp.git(['checkout', '-b', 'changed-branch']);
      final r = await decide(p);
      expect(r.structured['launch_state'], 'blocked');
      expect('${r.structured['launch_blocked_because']}', contains('branch'));
      h.tp.git(['checkout', 'main']);
      final path = File('${e.dir}/completion.json');
      final record = jsonDecode(path.readAsStringSync()) as Map;
      (record['review'] as Map)['at'] = DateTime.now()
          .toUtc()
          .add(const Duration(seconds: 1))
          .toIso8601String();
      path.writeAsStringSync(jsonEncode(record));
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      await h.run('Newer owner work through the local execution mechanism.');
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      expect(successors(e), isEmpty);
    },
  );

  for (final fullFields in [false, true]) {
    test(
      'queued approval (${fullFields ? 'full fields' : 'proposal id'}) holds on changed branch across restart and resumes without duplication',
      () async {
        final e = await reviewed();
        final p = await propose(e);
        h.automation.decideProposal(
          'demo',
          p['proposal_id'] as String,
          outcome: 'approve',
          userRequest: 'I approve this exact parser assignment.',
          caller: owner,
        );
        final args = h.automation.proposalArguments(
          'demo',
          p['proposal_id'] as String,
        );
        if (fullFields) args.remove('proposal_id');
        final out = await h.tools.call(
          'run_claude_task',
          fullFields
              ? args
              : {'project': 'demo', 'proposal_id': p['proposal_id']},
        );
        final id = out.structured['execution_id'] as String;
        h.tp.git(['checkout', '-b', 'unapproved-branch']);
        while (h.manager.get(id)!.heldReason == null) {
          expect(
            h.manager.get(id)!.pid,
            isNull,
            reason: 'unapproved branch must never spawn',
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(
          h.manager.get(id)!.heldReason,
          contains('approved proposal branch'),
        );
        await h.restart();
        expect(
          h.manager.get(id)!.continuation!['proposal'],
          containsPair('id', p['proposal_id']),
        );
        expect(h.manager.get(id)!.pid, isNull);
        h.tp.git(['checkout', 'main']);
        await h.automation.resume(
          'demo',
          by: 'test owner',
          userRequest:
              'Resume the exact approved parser assignment on its original branch.',
        );
        await settle(h.manager.get(id)!);
        expect(h.manager.get(id)!.state, ExecutionState.completed);
        expect(successors(e), hasLength(1));
      },
    );
  }

  test(
    'queued approved settings survive restart and hold if the model changes',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      final id = (await decide(p)).structured['execution_id'] as String;
      h.tp.git(['checkout', '-b', 'temporarily-held']);
      while (h.manager.get(id)!.heldReason == null) {
        expect(h.manager.get(id)!.pid, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      h.tp.git(['checkout', 'main']);
      h.manager.dispose();
      final config = jsonDecode(File(h.configPath).readAsStringSync()) as Map;
      ((config['projects'] as List).first as Map)['claude'] = {
        'model': 'changed-after-approval',
      };
      final resumed = ExecutionManager(
        BridgeConfig.fromJson(config.cast<String, Object?>()),
      );
      addTearDown(resumed.dispose);
      await resumed.init();
      while (!(resumed.get(id)!.heldReason ?? '').contains('model or effort')) {
        expect(resumed.get(id)!.pid, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(resumed.get(id)!.state, ExecutionState.queued);
      expect(
        resumed.get(id)!.continuation!['proposal'],
        containsPair('id', p['proposal_id']),
      );
    },
  );

  test(
    'queued exact approval holds if the project id is rebound to another worktree after restart',
    () async {
      final e = await reviewed();
      final p = await propose(e);
      expect(p['workspace'], h.tp.projectDir);
      final id = (await decide(p)).structured['execution_id'] as String;
      h.tp.git(['checkout', '-b', 'temporarily-held']);
      while (h.manager.get(id)!.heldReason == null) {
        expect(h.manager.get(id)!.pid, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      h.manager.dispose();
      final config = jsonDecode(File(h.configPath).readAsStringSync()) as Map;
      final projects = config['projects'] as List;
      (projects.first as Map)['path'] = (projects.last as Map)['path'];
      projects.removeLast();
      final resumed = ExecutionManager(
        BridgeConfig.fromJson(config.cast<String, Object?>()),
      );
      addTearDown(resumed.dispose);
      await resumed.init();
      while (!(resumed.get(id)!.heldReason ?? '').contains(
        'workspace changed',
      )) {
        expect(resumed.get(id)!.pid, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(resumed.get(id)!.state, ExecutionState.queued);
      expect(resumed.get(id)!.host!['workspace'], h.tp.projectDir);
      expect(resumed.get(id)!.pid, isNull);
      resumed.dispose();
      h.tp.git(['checkout', 'main']);
      final restored = ExecutionManager(h.config);
      addTearDown(restored.dispose);
      await restored.init();
      await restored.waitFor(id, const Duration(seconds: 10));
      expect(restored.get(id)!.state, ExecutionState.completed);
      expect(restored.get(id)!.host!['workspace'], h.tp.projectDir);
    },
  );

  test(
    'manual approval cannot override recorded architecture concerns',
    () async {
      final e = await h.run('Disposable architecture review.');
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'architecture_concerns': true,
      });
      // A concern holds the protected architecture operation, never routine work or an approval's exactness.
      expect(
        h.autonomy
            .reviewBlock(
              'demo',
              e.id,
              scope: const AssignmentScope(protectedOperations: {'architecture_change'}, target: 'Parser'),
            )
            ?.code,
        'owner_judgment',
      );
      final p = await propose(e);
      final started = await decide(p);
      expect(started.structured['launch_state'], isNot('blocked'));
      expect(successors(e), hasLength(1));
      await settle(successors(e).single);
    },
  );

  group('architecture concerns answered by an exact owner approval', () {
    const target = 'Isolated research harness only; production integration excluded.';
    Future<Execution> concerned() async {
      final e = await h.run('Disposable architecture review.');
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'architecture_concerns': true,
        'note': reason,
        'open_issues': [reason],
      });
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      return e;
    }

    MonitorOwnerActions monitor() => MonitorOwnerActions(
      h.monitor,
      allowLaunch: true,
      launch: (p, args) async =>
          (await h.tools.runOwnerTask({...args, 'project': p})).structured,
    );

    Future<Map> proposeProtected(Execution e, {String text = assignment, String tgt = target}) => propose(
      e,
      extra: {
        'assignment': text,
        'continuation_kind': 'correction',
        'correction_reason': reason,
        'protected_operations': ['architecture_change'],
        'protected_target': tgt,
      },
    );

    Future<Map<String, Object?>> approveInMonitor(Map given) {
      final p = h.automation.read('demo')['planned'] as Map;
      return monitor().submit('demo', {
      'action': 'authorize_and_approve_proposal',
      'proposal_id': p['proposal_id'],
      'proposal_version': canonicalSha256(p),
      'confirmation':
          'Authorize and approve demo ${p['proposal_id']} SHA256 ${p['sha256']}: architecture_change; target: ${p['scope']['protected_target']}. Start this exact assignment once. No other protected work.',
    }, remote: false);
    }

    test('exact Monitor approval and grant satisfy the hold, launch one successor once, and the review is untouched', () async {
      final e = await concerned();
      final reviewBefore = jsonEncode(h.store.reviewOf(e));
      final p = await proposeProtected(e);
      expect(rec().assess('demo')['state'], 'waiting_for_owner');
      expect(h.decisions.open('demo'), isEmpty);
      final out = await approveInMonitor(p);
      expect(out['execution_id'], isNotNull, reason: jsonEncode(out));
      final next = successors(e).single;
      expect(out['execution_id'], next.id);
      expect(jsonEncode(h.store.reviewOf(e)), reviewBefore);
      expect((h.store.reviewOf(e))['architecture_concerns'], true);
      // Repeated approval, reconciliation and a restart-style second pass cannot launch another successor.
      await approveInMonitor(p).then<void>((_) {}, onError: (_) {});
      await rec().reconcile('demo');
      await rec().reconcile('demo', trigger: 'restart');
      expect(successors(e), hasLength(1));
      expect((await h.tool('get_pending_handoff', {'project': 'demo'}))['action'], isNot('needs_user'));
      await settle(next);
      expect(OwnerAuthorizations(h.manager).forProject('demo'), hasLength(1));
    });

    test('the owner deciding the review\'s linked judgment answers the hold: planning is next, nothing launches, the review is unchanged, and a protected proposal still needs its own grant', () async {
      final e = await h.run('Disposable architecture review.');
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'architecture_concerns': true,
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': 'Choose the next direction; this authorizes no architecture change.',
        'decision_summary': {
          'title': 'Choose next direction',
          'explanation': 'Two directions are available; the owner chooses one.',
          'options': [
            {'id': 'A', 'title': 'Design guarded integration', 'description': 'Prepare a new exact proposal.'},
            {'id': 'B', 'title': 'Prioritize evaluation', 'description': 'Evaluate the existing path first.'},
          ],
          'recommendation': {'option_id': 'B', 'text': 'Evaluate first.'},
        },
        'note': reason,
        'open_issues': [reason],
      });
      final reviewBefore = jsonEncode(h.store.reviewOf(e));
      final center = OwnerDecisionCenter(h.decisions);
      final open = h.decisions.open('demo').single;
      expect(rec().assess('demo')['state'], 'waiting_for_owner');
      expect((await h.tool('get_pending_handoff', {'project': 'demo'}))['action'], 'needs_user');
      final d = center.get('demo', '${open['id']}')!;
      final choose = (d['actions'] as List).cast<Map>().firstWhere((a) => a['outcome'] == 'choose' && a['option'] == 'B');
      center.submit(
        'demo',
        '${d['id']}',
        outcome: 'choose',
        option: 'B',
        expectedVersion: '${d['version']}',
        userRequest: 'Fixture owner chooses B in the Monitor.',
        caller: const {'channel': 'monitor', 'authenticated': true, 'access': 'remote'},
        source: 'monitor',
        requestId: 'fixture-choose-b',
        confirmation: '${choose['confirmation']}',
      );
      expect(h.decisions.open('demo'), isEmpty);
      expect(jsonEncode(h.store.reviewOf(e)), reviewBefore, reason: 'the review is preserved');
      expect((h.store.reviewOf(e))['architecture_concerns'], true);
      final state = rec().assess('demo');
      expect(state['state'], isNot('waiting_for_owner'), reason: jsonEncode(state));
      final handoff = await h.tool('get_pending_handoff', {'project': 'demo'});
      expect(handoff['action'], isNot('needs_user'), reason: jsonEncode(handoff['post_review']));
      await rec().reconcile('demo');
      expect(successors(e), isEmpty, reason: 'no complete proposal exists, so nothing launches');
      // The choice authorizes no protected operation: an architecture proposal still needs its own exact grant.
      final p = await proposeProtected(e);
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
      // A proposal that declares no protected operation proceeds under the normal approval.
      final plain = await propose(e, extra: {'continuation_kind': 'correction', 'correction_reason': reason, 'assignment': 'Evaluate the existing path on original source cases; no app change.'});
      expect(plain['proposal_id'], isNotNull);
    });

    test('without the exact owner grant the architecture hold still blocks', () async {
      final e = await concerned();
      final p = await proposeProtected(e);
      // Approving the assignment text alone (no protected-scope grant) never answers the concern.
      await h.tools.call('submit_assignment_decision', {
        'project': 'demo',
        'proposal_id': p['proposal_id'],
        'outcome': 'approve',
        'user_request': 'I approve this exact proposed assignment.',
      }, caller: owner);
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
      expect(rec().assess('demo')['state'], isNot('launched'));
    });

    test('a grant for another target or other text does not answer the hold', () async {
      final e = await concerned();
      final p = await proposeProtected(e);
      OwnerAuthorizations(h.manager).grant(
        'demo',
        operations: {'architecture_change'},
        scope: 'A different target entirely, not this proposal.',
        userRequest: 'Fixture owner approves a different target.',
        caller: const {'channel': 'local_cli'},
        by: 'fixture owner',
        planSha: p['sha256'] as String,
        target: 'Production scoring architecture',
      );
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
    });

    test('an open owner decision about the reviewed execution keeps the hold even with an exact grant', () async {
      final e = await concerned();
      final p = await proposeProtected(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'architecture_concerns': true,
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': 'Decide whether the harness architecture is acceptable.',
        'note': reason,
        'open_issues': [reason],
      });
      expect(h.decisions.open('demo'), isNotEmpty);
      final q = await proposeProtected(e);
      final out = await approveInMonitor(q).catchError((_) => <String, Object?>{});
      expect(successors(e), isEmpty, reason: jsonEncode(out));
      expect(p['proposal_id'], isNotNull);
    });
  });

  test(
    'owner-approved mode stays pending after project autonomy is enabled',
    () async {
      final e = await reviewed();
      final p = await propose(e, extra: {'starts_automatically': false});
      h.autonomy.enable('demo', by: 'test owner');
      final cont = h.automation.continuation.evaluate('demo')!.toJson();
      expect(cont['authorization'], 'per_assignment');
      expect((cont['planned'] as Map)['needs_user_confirmation'], isTrue);
      await rec().reconcile('demo');
      await expectLater(launch(p), throwsA(isA<ToolError>()));
      expect(successors(e), isEmpty);
    },
  );

  test(
    'republishing the identical protected prompt cannot erase its scope',
    () async {
      final e = await reviewed();
      h.autonomy.enable('demo', by: 'test owner');
      await propose(
        e,
        extra: {
          'protected_operations': ['architecture_change'],
          'protected_target': 'Parser architecture',
        },
      );
      final weakened = await propose(
        e,
        extra: {'protected_operations': <String>[]},
      );
      expect(
        (weakened['scope'] as Map)['protected_operations'],
        contains('architecture_change'),
      );
      await expectLater(launch(weakened), throwsA(isA<ToolError>()));
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
    },
  );

  test(
    'owner-approved identical text cannot be upgraded by republishing its mode',
    () async {
      final e = await reviewed();
      h.autonomy.enable('demo', by: 'test owner');
      await propose(e, extra: {'starts_automatically': false});
      final upgraded = await propose(e, extra: {'starts_automatically': true});
      expect(upgraded['continuation_mode'], 'owner_approved');
      await expectLater(launch(upgraded), throwsA(isA<ToolError>()));
      expect(successors(e), isEmpty);
      final approved = await decide(upgraded);
      expect(approved.structured['execution_id'], isNotNull);
      await settle(successors(e).single);
    },
  );

  test(
    'rejected autonomous text retains owner approval after metadata changes',
    () async {
      final e = await reviewed();
      h.autonomy.enable('demo', by: 'test owner');
      final rejected = await propose(e, extra: {'starts_automatically': true});
      await decide(rejected, outcome: 'reject');
      final changed = await propose(
        e,
        extra: {
          'starts_automatically': true,
          'objective': 'Changed metadata only',
        },
      );
      expect(changed['continuation_mode'], 'owner_approved');
      expect((changed['approval'] as Map)['state'], 'pending');
      await expectLater(launch(changed), throwsA(isA<ToolError>()));
      expect(successors(e), isEmpty);
      await decide(changed);
      expect(successors(e), hasLength(1));
      await settle(successors(e).single);
    },
  );

  test(
    'publishing B cannot clear the historical owner decision on A',
    () async {
      final e = await reviewed();
      h.autonomy.enable('demo', by: 'test owner');
      final first = await propose(e, extra: {'starts_automatically': false});
      await decide(first, outcome: 'reject');
      await propose(
        e,
        extra: {
          'assignment': 'A different independent parser assignment B.',
          'starts_automatically': true,
        },
      );
      await expectLater(
        h.call('run_claude_task', {
          'assignment': assignment,
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
      );
      final again = await propose(
        e,
        extra: {
          'starts_automatically': true,
          'objective': 'Return to assignment A',
        },
      );
      expect(again['continuation_mode'], 'owner_approved');
      await rec().reconcile('demo');
      expect(successors(e), isEmpty);
      final history = h.automation.read('demo')['proposal_history'] as List;
      expect(
        history.whereType<Map>().any(
          (p) => (p['approval'] as Map?)?['state'] == 'rejected',
        ),
        isTrue,
      );
      await decide(again);
      await settle(successors(e).single);
    },
  );

  test(
    'real Bridge process lifecycle edits disposable repository and executes its actual test',
    () async {
      final e = await reviewed();
      final root = h.tp.projectDir;
      Directory('$root/app').createSync();
      Directory('$root/test').createSync();
      File('$root/app/greet.sh').writeAsStringSync('echo "Hello \$1"\n');
      File('$root/test/expected.txt').writeAsStringSync('Hello, World!\n');
      File('$root/test/check.sh').writeAsStringSync('''#!/bin/sh
out="\$(sh app/greet.sh World)"
expected="\$(cat test/expected.txt)"
[ "\$out" = "\$expected" ] || exit 1
echo "PASS greeting: \$out"
''');
      h.tp.git(['add', '.']);
      h.tp.git(['commit', '-m', 'disposable greeting fixture']);
      final p = await propose(
        e,
        extra: {'assignment': 'Fix the greeting and run its test. MODE=greet'},
      );
      final out = await decide(p);
      final id = out.structured['execution_id'] as String;
      await settle(h.manager.get(id)!);
      final testResult = await Process.run('sh', [
        'test/check.sh',
      ], workingDirectory: root);
      expect(testResult.exitCode, 0);
      expect('${testResult.stdout}', contains('PASS greeting: Hello, World!'));
      final evidence = await h.tool('get_code_changes', {'execution_id': id});
      expect(jsonEncode(evidence), contains('app/greet.sh'));
      final tests = await h.tool('get_test_evidence', {'execution_id': id});
      expect(jsonEncode(tests), contains('sh test/check.sh'));
      expect(
        h.store.reviewOf(h.manager.get(id)!)['status'],
        isNot('reviewed'),
        reason: 'process exit zero is never independent acceptance',
      );
    },
  );
}
