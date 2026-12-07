import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';

const cli = {'authenticated': true, 'oauth_client_id': 'local-cli'};
void main() {
  late Harness h;
  late Execution e;
  late Map<String, Object?> request;
  late Map original;
  late Map plan;
  setUp(() async {
    h = await Harness.create();
    e = await h.run('Documentation-only fixture MODE=docs_hold_fixture');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'architecture_concerns': true,
      'user_decision_required': false,
      'note':
          'Correct the six documentation defects under existing routine authority; no protected implementation or new owner decision.',
      'open_issues': [
        for (var i = 1; i <= 6; i++) 'Documentation issue $i remains open.',
      ],
    });
    original = Map.from(h.store.read(e)!['review'] as Map);
    h.autonomy.enable(
      'demo',
      by: 'Explicit isolated fixture scope',
      objective: 'Correct the fixture documentation',
      scope:
          'Routine documentation correction only; protected operations excluded.',
      fromExecution: e.id,
    );
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': e.id,
      'continuation_kind': 'correction',
      'correction_reason':
          'Correct all six recorded documentation defects without protected implementation.',
      'assignment':
          'Correct the six documentation issues and preserve the complete retained fixture evidence.',
      'objective': 'Correct the retained documentation',
      'acceptance_criteria':
          'All six documentation issues are addressed and independently reviewed.',
      'tests_to_rerun': 'Only focused documentation checks are needed.',
    });
    plan = Map.from(h.automation.read('demo')['planned'] as Map);
    request = {
      'execution_id': e.id,
      'expected_review_at': original['at'],
      'expected_review_identity': Execution.reviewEvidenceIdentity(
        h.store.read(e)!,
      ),
      'expected_generation': ReviewClaims(
        h.config.stateDir,
      ).read(e.id)['generation'],
      'amendment_id': 'fixture-doc-hold-amendment',
      'reason':
          'The independent note requires routine documentation correction and no protected implementation. The architecture hold was an unintended classification.',
    };
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });
  Future<ToolOutput> amend([
    Map<String, Object?>? args,
    Map<String, Object?> caller = cli,
  ]) => h.tools.call(
    'amend_review_architecture_hold',
    args ?? request,
    caller: caller,
  );
  test(
    'amendment preserves failed status, six issues, review identity/history and exact saved correction',
    () async {
      // A recorded concern no longer holds routine work (it holds only the protected architecture operation); the
      // amendment of a mistaken flag still preserves everything the reviewer recorded.
      expect(h.automation.continuation.evaluate('demo')!.block, isNull);
      await amend();
      final record = h.store.read(e)!, review = record['review'] as Map;
      expect(review, {...original, 'architecture_concerns': false});
      expect(review['open_issues'], hasLength(6));
      expect((record['review_history'] as List).last, original);
      expect((record['review_amendments'] as List), hasLength(1));
      expect(h.automation.read('demo')['planned'], plan);
      expect(
        reviewEvidenceMatches(e, record, plan['review_evidence_identity']),
        true,
      );
      expect(h.automation.continuation.evaluate('demo')!.plannedBlock, isNull);
      expect(h.decisions.open('demo'), isEmpty);
      final again = await amend();
      expect(again.structured['unchanged'], true);
      expect((h.store.read(e)!['review_amendments'] as List), hasLength(1));
      expect(
        ReviewClaims(h.config.stateDir).read(e.id)['generation'],
        (request['expected_generation'] as int) + 1,
      );
    },
  );
  test(
    'stale review/evidence/generation, conflicting replay and a consumed review token are refused',
    () async {
      for (final change in [
        {'expected_review_at': 'stale'},
        {'expected_review_identity': 'stale'},
        {'expected_generation': 999},
        {'review_token': request['expected_generation']},
      ]) {
        await expectLater(
          amend({...request, ...change}),
          throwsA(isA<ToolError>()),
        );
        expect(h.store.read(e)!['review'], original);
      }
      await amend();
      await expectLater(
        amend({
          ...request,
          'reason':
              'A conflicting explanation cannot replace the recorded amendment.',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(
        () => ReviewClaims(h.config.stateDir).decide(
          e.id,
          token: request['expected_generation'] as int,
          status: 'reviewed',
          write: () => null,
        ),
        throwsA(isA<StaleReviewToken>()),
      );
    },
  );
  test(
    'non-CLI callers and a project that already has a successor cannot amend',
    () async {
      await expectLater(
        amend(request, {
          'authenticated': true,
          'oauth_client_id': 'event-client',
        }),
        throwsA(isA<ToolError>()),
      );
      final next = h.manager.start('demo', 'Existing synthetic successor');
      await h.manager.waitFor(next.id, const Duration(seconds: 30));
      await expectLater(amend(), throwsA(isA<ToolError>()));
      expect(h.store.read(e)!['review'], original);
    },
  );
  test('an actual owner decision on the review cannot be amended away', () async {
    final current = await h.run(
      'Another documentation fixture MODE=docs_hold_fixture',
    );
    await h.completion(current);
    await h.call('set_review_status', {
      'execution_id': current.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'architecture_concerns': true,
      'user_decision_required': true,
      'decision_kind': 'judgment',
      'decision_operation':
          'Choose the actual fixture architecture direction before implementation.',
    });
    final record = h.store.read(current)!;
    final before = record['review'];
    await expectLater(
      amend({
        ...request,
        'execution_id': current.id,
        'expected_review_at': (before as Map)['at'],
        'expected_review_identity': Execution.reviewEvidenceIdentity(record),
        'expected_generation': ReviewClaims(
          h.config.stateDir,
        ).read(current.id)['generation'],
        'amendment_id': 'actual-decision-refused',
      }),
      throwsA(isA<ToolError>()),
    );
    expect(h.store.read(current)!['review'], before);
    expect(h.decisions.open('demo'), hasLength(1));
  });
  test(
    'implementation evidence cannot borrow the documentation-only amendment',
    () async {
      final current = await h.run('Implementation fixture MODE=edit');
      await h.completion(current);
      await h.call('set_review_status', {
        'execution_id': current.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'architecture_concerns': true,
        'user_decision_required': false,
      });
      final record = h.store.read(current)!;
      await expectLater(
        amend({
          ...request,
          'execution_id': current.id,
          'expected_review_at': (record['review'] as Map)['at'],
          'expected_review_identity': Execution.reviewEvidenceIdentity(record),
          'expected_generation': ReviewClaims(
            h.config.stateDir,
          ).read(current.id)['generation'],
          'amendment_id': 'implementation-refused',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.store.read(current)!['review_amendments'], isNull);
    },
  );
  test(
    'amended correction passes only normal reconciler launch and remains one successor',
    () async {
      final rec = ContinuationReconciler(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        launch: (p, args) async =>
            '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
      );
      addTearDown(rec.dispose);
      h.tools.review!.reconciler = rec;
      await amend();
      await rec.reconcile('demo');
      await rec.reconcile('demo');
      final successors = h.manager
          .recent('demo')
          .where((x) => x.followsExecutionId == e.id)
          .toList();
      expect(successors, hasLength(1));
      expect(
        (successors.single.continuation!['proposal'] as Map)['id'],
        plan['proposal_id'],
      );
      expect(h.store.read(e)!['review'], {
        ...original,
        'architecture_concerns': false,
      });
      expect((h.store.read(e)!['review'] as Map)['acceptance_met'], false);
    },
  );
}
