import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// A combined `analyze; test` run whose only problem is an analyzer warning,
/// later corrected, is reconciled through the supported preview/apply path:
/// the failure stays in the history, the later check is recorded as having
/// superseded it, and a valid negative experiment stays acceptance_met=false.
/// The stream is synthetic; no execution or event identifier is special-cased.
void main() {
  late Harness h;
  late Execution e;
  late MonitorService monitor;
  late ReviewService review;
  late CompletionStore store;

  var t = 0;
  String ts() => DateTime.utc(
    2026,
    11,
    2,
    6,
  ).add(Duration(seconds: t++)).toIso8601String();
  Map<String, Object?> call(String id, String command) => {
    'type': 'assistant',
    'timestamp': ts(),
    'message': {
      'content': [
        {
          'type': 'tool_use',
          'id': id,
          'name': 'Bash',
          'input': {'command': command},
        },
      ],
    },
  };
  Map<String, Object?> result(String id, String text) => {
    'type': 'user',
    'timestamp': ts(),
    'message': {
      'content': [
        {
          'type': 'tool_result',
          'tool_use_id': id,
          'content': text,
          'is_error': false,
        },
      ],
    },
  };

  const mixed =
      "cat > test/area/new_test.dart <<'E'\n"
      "import 'package:flutter_test/flutter_test.dart';\n"
      "import '../../tool/unused.dart';\n"
      'void main() {}\n'
      'E\n'
      'dart analyze test/area tool/area; flutter test test/area';
  const warning =
      'Analyzing area, area...\n'
      "warning - test/area/new_test.dart:2:8 - Unused import: 'x'. Try removing "
      'the import directive. - unused_import\n'
      '1 issue found.\n00:01 +21: All tests passed!';
  const fixed =
      "sed -i '' '/unused.dart/d' test/area/new_test.dart && dart analyze "
      'test/area tool/area | tail -1; flutter test test/area test/other '
      '> /tmp/t.log 2>&1; echo "tests exit=\$?"; tail -1 /tmp/t.log';
  const fixedOutput =
      'No issues found!\ntests exit=0\n00:01 +95: All tests passed!';

  setUp(() async {
    t = 0;
    h = await Harness.create();
    e = await h.run('Mixed analyzer and test evidence MODE=docs_hold_fixture');
    await h.completion(e);
    File(e.stdoutPath).writeAsStringSync(
      '${[call('a', mixed), result('a', warning), call('b', fixed), result('b', fixedOutput)].map(jsonEncode).join('\n')}\n',
    );
    monitor = MonitorService(h.manager);
    review = ReviewService(monitor)..batches = h.batches;
    store = CompletionStore(h.manager, facts: review.completionFacts);
    review.completions = store;
    h.tools.review =
        ReviewTools(review, automation: h.automation, autonomy: h.autonomy)
          ..summaries = ProjectSummaries(
            h.manager,
            automation: h.automation,
            recordOf: store.read,
          );
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': false,
      'note':
          'Independent review: a valid negative experiment; the candidate did not improve answers.',
    });
  });
  tearDown(() async {
    monitor.dispose();
    store.dispose();
    await h.shutdown();
    h.dispose();
  });

  test(
    'the analyzer warning is classified as an analyzer finding, kept in history and linked to its correction',
    () async {
      final f = await review.facts(e);
      final old = f.checks.firstWhere((c) => c['failure_family'] == 'analyzer');
      expect(
        old['status'],
        'failed',
        reason: 'the original finding is never erased',
      );
      expect(old['failed'], 0);
      expect((old['tests'] as Map)['passed'], 21);
      final link = old['resolution'] as Map;
      expect(link['supersedes'], 'ev_${old['seq']}');
      expect(link['family'], 'analyzer');
      expect(link['event_id'], isNotNull);
      final items = f.errors.items;
      final item = items.singleWhere((x) => x.category == 'analyzer_error');
      expect(
        items.where((x) => x.category == 'test_failure'),
        isEmpty,
        reason: 'no failing test was ever reported',
      );
      expect(item.classification, 'corrected_and_verified');
      expect(item.title, startsWith('analyzer failed: dart analyze test/area'));
      expect(item.title, isNot(contains('flutter_test')));
      expect(item.resolution!['supersedes'], item.eventId);
    },
  );

  test(
    'a stale stored classification is reconciled by the audited path, nothing else changes',
    () async {
      // The record as an older classifier wrote it: the warning counted as an
      // unresolved failure with no link to the later check.
      final path = '${e.dir}/completion.json';
      final stored =
          jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
      final v = stored['verification'] as Map<String, dynamic>;
      v['unresolved_checks_failed'] = 1;
      v['check_resolutions'] = <Object?>[];
      (stored['errors'] as Map<String, dynamic>)['active_unresolved'] = 1;
      File(path).writeAsStringSync(jsonEncode(stored));
      final before = store.read(e)!;
      expect((before['verification'] as Map)['unresolved_checks_failed'], 1);

      Future<Map> reconcile({
        bool apply = false,
        String? preview,
        String id = 'mixed-reconciliation',
      }) async {
        final r = await h.tools.call(
          'reconcile_execution_evidence',
          {
            'execution_id': e.id,
            'apply': apply,
            'preview_identity': preview,
            'reconciliation_id': id,
            'reason':
                'Recompute the analyzer and test classification from the unchanged retained evidence.',
          },
          caller: const {'authenticated': true, 'oauth_client_id': 'local-cli'},
        );
        return jsonDecode(r.text.substring(r.text.indexOf('{'))) as Map;
      }

      final preview = await reconcile();
      expect(store.read(e), before, reason: 'a preview writes nothing');
      expect(
        (preview['changes'] as Map).keys,
        containsAll(['verification', 'errors']),
      );
      final applied = await reconcile(
        apply: true,
        preview: preview['preview_identity'] as String,
      );
      expect(applied['launch_state'], 'not_launched');
      final after = store.read(e)!;
      final audit = (after['evidence_reconciliations'] as List).single as Map;
      expect(audit['changes'], isNotEmpty);
      expect(
        (audit['changes'] as Map)['verification'],
        containsPair('before', isA<Map>()),
      );
      expect((after['verification'] as Map)['unresolved_checks_failed'], 0);
      expect(
        (after['verification'] as Map)['checks_failed'],
        1,
        reason: 'the original failure is still counted',
      );
      expect(
        ((after['verification'] as Map)['check_resolutions'] as List).single,
        containsPair('original_status', 'failed'),
      );
      expect((after['errors'] as Map)['active_unresolved'], 0);
      expect(
        after['review'],
        before['review'],
        reason: 'the review is untouched',
      );
      expect((after['review'] as Map)['acceptance_met'], false);
      expect(
        (await reconcile(
          apply: true,
          preview: preview['preview_identity'] as String,
        ))['unchanged'],
        true,
      );
    },
  );

  test(
    'a genuine unresolved analyzer failure is not cleared by reconciliation',
    () async {
      File(e.stdoutPath).writeAsStringSync(
        '${[call('a', mixed), result('a', warning)].map(jsonEncode).join('\n')}\n',
      );
      final f = await review.facts(e);
      expect(f.errors.counts()['active_unresolved'], 1);
      expect(
        (f.checks.singleWhere(
          (c) => c['failure_family'] == 'analyzer',
        )['resolution']),
        isNull,
      );
    },
  );
}
