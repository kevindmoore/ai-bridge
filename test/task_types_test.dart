import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  late Harness h;
  const findings =
      'The recorded parser boundary check fails for empty input; fix it and rerun the check.';
  setUp(() async {
    h = await Harness.create();
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Map<String, Object?> types([String project = 'demo']) =>
      h.automation.status(project)['task_types'] as Map<String, Object?>;

  Future<Execution> finished({String? status}) async {
    final e = await h.run(
      'Disposable parser assignment for task type suggestions.',
    );
    await h.completion(e);
    if (status != null) {
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': status,
        'acceptance_met': status == 'reviewed',
        'note': findings,
        if (status == 'needs_correction') 'open_issues': [findings],
      });
    }
    return e;
  }

  test('no history suggests a new task only', () {
    final t = types();
    expect(t['suggested'], '');
    expect(t['options'] as List, hasLength(1));
    expect((t['options'] as List).single, containsPair('allowed', true));
  });

  test(
    'unreviewed execution offers unrelated work without a successor relationship',
    () async {
      await finished();
      expect(types()['suggested'], '');
      expect(types()['options'] as List, hasLength(1));
    },
  );

  test(
    'accepted work suggests the exact next predecessor without granting autonomous authority',
    () async {
      final e = await finished(status: 'reviewed');
      final t = types();
      expect(t['suggested'], 'next:${e.id}');
      final next = (t['options'] as List).last as Map;
      expect(next['label'], 'Continue previous work');
      expect(next['review_at'], h.store.reviewOf(e)['at']);
      expect(next['allowed'], true);
      expect(h.autonomy.enabled('demo'), false);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'needs-correction suggests correction with recorded findings and keeps unrelated work available',
    () async {
      final e = await finished(status: 'needs_correction');
      final t = types();
      expect(t['suggested'], 'correction:${e.id}');
      final options = (t['options'] as List).cast<Map>();
      expect(options.first['value'], '');
      expect(options.first['allowed'], true);
      expect(options.last['label'], 'Correct previous execution');
      expect(options.last['correction_reason'], findings);
      expect(
        options.where((x) => '${x['value']}'.startsWith('next:')),
        isEmpty,
      );
    },
  );

  for (final committed in [false, true]) {
    test(
      'external ${committed ? 'commits' : 'saved files'} default to new work without changing the historical review',
      () async {
        final e = await finished(status: 'needs_correction');
        final before = Map.of(h.store.reviewOf(e));
        final path = File('${h.tp.projectDir}/external-progress.txt')
          ..writeAsStringSync('newer independent work');
        // Explicit fixture timestamp models a later owner save, without a sleep.
        path.setLastModifiedSync(e.finishedAt!.add(const Duration(seconds: 1)));
        if (committed) {
          h.tp.git(['add', '.']);
          h.tp.git(['commit', '-qm', 'External repository progress']);
        }
        final t = types();
        expect(t['suggested'], '');
        expect((t['repository'] as Map)['newer_than_latest_execution'], true);
        final correction = (t['options'] as List).last as Map;
        expect(correction['predecessor'], e.id);
        expect(
          correction['allowed'],
          true,
          reason: 'owner may deliberately select valid correction work',
        );
        expect(correction['repository_advanced'], true);
        expect(correction['explanation'], contains('historical review'));
        expect(h.store.reviewOf(e), before);
        expect((t['target'] as Map)['workspace'], h.tp.projectDir);
        expect(h.manager.recent('demo'), hasLength(1));
      },
    );
  }

  test(
    'owner cancellation cannot suggest recovery without separate authorization',
    () async {
      final out = await h.call('run_claude_task', {
        'assignment': 'Disposable task type cancellation fixture. MODE=sleep',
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
        'note': findings,
      });
      expect(types()['suggested'], '');
      final correction = (types()['options'] as List).last as Map;
      expect(correction['allowed'], false);
      expect('${correction['blocked_because']}', contains('cancelled'));
      h.autonomy.recoveries.authorize(
        'demo',
        id,
        userRequest:
            'I explicitly authorize recovery of this cancelled execution.',
        by: 'test owner',
      );
      expect(types()['suggested'], 'correction:$id');
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'pause blocks continuation eligibility and another project stays independent',
    () async {
      final e = await finished(status: 'reviewed');
      h.automation.pause('demo', by: 'test owner');
      expect(types()['suggested'], '');
      expect(
        (types()['options'] as List).every(
          (x) => (x as Map)['allowed'] == false,
        ),
        true,
      );
      expect(types('other')['suggested'], '');
      expect(
        ((types('other')['options'] as List).single as Map)['allowed'],
        true,
      );
      expect(h.store.reviewOf(e)['status'], 'reviewed');
    },
  );

  test('a predecessor with a successor is never suggested again', () async {
    final e = await finished(status: 'reviewed');
    final next = await h.run('Newer owner work after the reviewed execution.');
    expect(types()['suggested'], '');
    expect(
      (types()['options'] as List).any(
        (x) => (x as Map)['predecessor'] == e.id,
      ),
      false,
    );
    expect(next.id, isNot(e.id));
  });
}
