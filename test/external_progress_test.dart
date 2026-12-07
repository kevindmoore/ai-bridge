import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Repository progress completed outside any Bridge execution (2026-10-31): it is
/// shown as newer than the latest execution, never as a review, acceptance or
/// verification, and the recorded review history is untouched. Also the explicit
/// manual-versus-autonomous operating mode and cycle state of the summary.
void main() {
  late Harness h;
  late ContinuationReconciler rec;
  late ProjectSummaries sums;

  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      delivery: (_) => null,
      launch: (p, args) async =>
          '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    sums = ProjectSummaries(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      reconciler: rec,
    );
    h.tools.review!
      ..reconciler = rec
      ..summaries = sums;
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });

  var runs = 0;

  Future<Execution> finished() async {
    final replay = bashRun(h.tp.root.path, 'ext${runs++}', const []);
    final out = await h.call('run_claude_task', {
      'assignment': 'Finish quickly. $replay',
      'objective': 'External progress fixture',
    });
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  Map<String, Object?> repo() =>
      (sums.summary('demo')['repository'] as Map).cast<String, Object?>();

  void commit(String name) {
    File('${h.tp.projectDir}/$name').writeAsStringSync('$name\n');
    h.tp.git(['add', '.']);
    h.tp.git(['commit', '-qm', 'external: $name']);
  }

  test('a project equal to its latest execution head is current', () async {
    await finished();
    expect(repo()['state'], 'current');
    expect(repo()['newer_than_latest_execution'], isFalse);
  });

  test('commits made outside the Bridge are listed, unreviewed and unverified; '
      'the recorded review is unchanged', () async {
    final e = await finished();
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'open_issues': ['a verified defect'],
      'note': 'Independent review.',
    });
    final before = Map.of(h.store.read(e)!['review'] as Map);
    commit('one.txt');
    commit('two.txt');
    final s = sums.summary('demo');
    final r = (s['repository'] as Map).cast<String, Object?>();
    expect(r['state'], 'ahead');
    expect(r['commit_count'], 2);
    expect((r['commits'] as List).first['subject'], 'external: two.txt');
    expect(r['verified'], isFalse);
    expect(r['reviewed'], isFalse);
    expect(r['latest_execution_id'], e.id);
    expect(s['headline'], contains('ahead of ${e.id}: 2 commit(s)'));
    expect(s['owner_report'], contains('completed outside the Bridge'));
    // Nothing about the review, the execution list or the successor changed.
    expect(h.store.read(e)!['review'], before);
    expect((s['outcome'] as Map)['review'], 'needs_correction');
    expect((s['execution'] as Map)['successor'], isNull);
    expect(h.manager.recent('demo', limit: 50).length, 1);
  });

  test('a proposal made for the latest execution is flagged stale once the '
      'repository moves on', () async {
    final e = await finished();
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'open_issues': ['x'],
      'note': 'n',
    });
    await h.call('propose_next_assignment', {
      'assignment': 'Correct the verified defect and rerun its tests.',
      'objective': 'Correction',
      'acceptance_criteria': 'Fixed.',
      'follows_execution_id': e.id,
      'continuation_kind': 'correction',
      'correction_reason':
          'The independent review found a verified defect in the report.',
      'starts_automatically': false,
    });
    expect(
      (sums.summary('demo')['automation']
          as Map)['proposal_stale_against_repository'],
      isFalse,
    );
    commit('later.txt');
    final a = (sums.summary('demo')['automation'] as Map)
        .cast<String, Object?>();
    expect(a['proposal_stale_against_repository'], isTrue);
    expect('${a['next']}', contains('predates 1 commit(s) in the repository'));
  });

  test('files saved after the execution without a commit count as external '
      'progress; files already saved before it do not', () async {
    File('${h.tp.projectDir}/before.txt').writeAsStringSync('before\n');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final e = await finished();
    expect(repo()['state'], 'current'); // before.txt predates the execution
    await Future<void>.delayed(const Duration(milliseconds: 20));
    File('${h.tp.projectDir}/after.txt').writeAsStringSync('after\n');
    File('${h.tp.projectDir}/lib.txt').writeAsStringSync('edited later\n');
    final r = repo();
    expect(r['state'], 'ahead');
    expect(r['commit_count'], 0);
    expect(r['uncommitted_files_saved_after'], 2);
    expect(r['uncommitted_files'], ['after.txt', 'lib.txt']);
    expect(r['verified'], isFalse);
    expect(sums.summary('demo')['headline'], contains('2 uncommitted file(s)'));
    expect(r['latest_execution_id'], e.id);
  });

  test('a rewritten history is diverged, not current', () async {
    await finished();
    h.tp.git(['commit', '--amend', '--allow-empty', '-qm', 'rewritten']);
    expect(repo()['state'], 'diverged');
    expect(repo()['newer_than_latest_execution'], isTrue);
  });

  test(
    'without a finished execution there is no anchor: unknown, not current',
    () async {
      expect(repo()['state'], 'unknown');
    },
  );

  test(
    'a later cancelled attempt does not erase externally advanced repository context',
    () async {
      final first = await finished();
      await h.call('set_review_status', {
        'execution_id': first.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note': 'Historical independent review.',
      });
      final review = Map.of(h.store.read(first)!['review'] as Map);
      commit('external-progress.txt');
      final run = h.manager.start(
        'demo',
        'Separate disposable cancelled attempt MODE=sleep',
      );
      while (run.pid == null) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await h.automation.cancelExecution(run.id, by: 'fixture owner');
      await h.completion(h.manager.get(run.id)!);
      final s = sums.summary('demo');
      expect((s['repository'] as Map)['newer_than_latest_execution'], true);
      expect((s['repository'] as Map)['latest_execution_id'], first.id);
      expect((s['automation'] as Map)['cycle_state'], 'cancelled');
      expect(h.store.read(first)!['review'], review);
    },
  );

  test('enabled automation is manual unless autonomy is enabled; the cycle '
      'state is separate', () async {
    final e = await finished();
    var a = (sums.summary('demo')['automation'] as Map).cast<String, Object?>();
    expect(a['operating_mode'], 'manual');
    expect(a['operating_label'], contains('manual'));
    expect(a['cycle_state'], 'waiting_for_chatgpt_review');
    h.autonomy.enable('demo', by: 'test');
    a = (sums.summary('demo')['automation'] as Map).cast<String, Object?>();
    expect(a['operating_mode'], 'autonomous');
    expect(a['operating_label'], 'Autonomous development authorized');
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'note': 'ok',
    });
    h.automation.pause('demo', by: 'test');
    a = (sums.summary('demo')['automation'] as Map).cast<String, Object?>();
    expect(a['operating_mode'], 'paused');
  });
}
