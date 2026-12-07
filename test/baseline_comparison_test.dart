import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/monitor/monitor_test_artifacts.dart'
    show reportIdentities;
import 'package:ai_bridge/src/review/baseline_comparison.dart';
import 'package:test/test.dart';

/// Baseline error-text comparison is EXACT and nothing else. Variation between baseline runs never proves a value harmless, and no
/// value is normalized: a changed expected/actual hash, timestamp, execution id, path or assertion value is a mismatch.
void main() {
  String hash(String c) => c * 64;
  String text({
    String expected = '',
    String actual = '',
    String when = '2026-11-14T10:00:00Z',
    String id = 'exec_20261114_100000_aaaaaa',
  }) =>
      'Expected: ${expected.isEmpty ? hash('f') : expected}\n  Actual: ${actual.isEmpty ? hash('a') : actual}\n  at $when id $id';

  bool matches(String current, List<String> baselines) =>
      failureTextMatchesBaseline(current, baselines);

  test('an identical text matches, alone or among several baseline texts', () {
    expect(matches(text(), [text()]), isTrue);
    expect(matches(text(), [text(actual: hash('b')), text()]), isTrue);
  });

  test(
    'COUNTEREXAMPLE: fixed Expected hash, baseline Actual hashes a and b, current Actual hash c is a mismatch',
    () {
      final baselines = [text(actual: hash('a')), text(actual: hash('b'))];
      final current = text(actual: hash('c'));
      expect(
        matches(current, baselines),
        isFalse,
        reason:
            'variation across baselines must not make a different Actual harmless',
      );
      expect(
        failureTextMismatchReason(current, baselines),
        contains('only an identical text matches'),
      );
    },
  );

  test(
    'a varying Expected hash across baselines does not forgive a different current Expected hash',
    () {
      final baselines = [text(expected: hash('a')), text(expected: hash('b'))];
      expect(matches(text(expected: hash('c')), baselines), isFalse);
    },
  );

  test(
    'varying Expected/Actual timestamps across baselines do not forgive a different current timestamp',
    () {
      final baselines = [
        text(when: '2026-11-14T10:00:00Z'),
        text(when: '2026-11-14T11:00:00Z'),
      ];
      expect(matches(text(when: '2026-11-15T09:00:00Z'), baselines), isFalse);
      String stamped(String e, String a) => 'Expected: $e\n  Actual: $a';
      final pair = [
        stamped('2026-11-14T10:00:00Z', '2026-11-14T10:00:00Z'),
        stamped('2026-11-14T10:00:00Z', '2026-11-14T11:00:00Z'),
      ];
      expect(
        matches(stamped('2026-11-14T10:00:00Z', '2026-11-20T00:00:00Z'), pair),
        isFalse,
      );
      expect(
        matches(stamped('2026-11-21T10:00:00Z', '2026-11-14T10:00:00Z'), pair),
        isFalse,
      );
    },
  );

  test(
    'varying execution ids across baselines do not forgive a different current execution id',
    () {
      final baselines = [
        text(id: 'exec_20261114_100000_aaaaaa'),
        text(id: 'exec_20261114_110000_bbbbbb'),
      ];
      expect(
        matches(text(id: 'exec_20261115_090000_cccccc'), baselines),
        isFalse,
      );
      String ids(String e, String a) => 'Expected: $e\n  Actual: $a';
      final pair = [
        ids('exec_20261114_100000_aaaaaa', 'exec_20261114_100000_aaaaaa'),
        ids('exec_20261114_100000_aaaaaa', 'exec_20261114_110000_bbbbbb'),
      ];
      expect(
        matches(
          ids('exec_20261114_100000_aaaaaa', 'exec_20261115_090000_cccccc'),
          pair,
        ),
        isFalse,
      );
    },
  );

  test(
    'a single baseline, a path suffix, a temporary directory token and an assertion value are all exact too',
    () {
      final one =
          "Expected: 5\n  workspace '/private/var/folders/aa/T/bridge-test-One/project'";
      expect(matches(one, [one]), isTrue);
      expect(
        matches(one.replaceFirst('bridge-test-One', 'bridge-test-Two'), [one]),
        isFalse,
      );
      expect(matches(one.replaceFirst('/project', '/other'), [one]), isFalse);
      expect(
        matches(one.replaceFirst('Expected: 5', 'Expected: 6'), [one]),
        isFalse,
      );
      expect(matches('$one\n  extra', [one]), isFalse);
    },
  );

  test('no baseline text means no match', () {
    expect(matches(text(), const []), isFalse);
    expect(
      failureTextMismatchReason(text(), const []),
      contains('no retained baseline text'),
    );
  });

  test(
    'through the real report reader: complete texts are compared exactly; runs that differ only in a timestamp do not match',
    () {
      final dir = Directory.systemTemp.createTempSync('m104-baseline-');
      addTearDown(() => dir.deleteSync(recursive: true));
      File report(String name, String error) =>
          File('${dir.path}/$name')..writeAsStringSync(
            [
              {
                'type': 'suite',
                'suite': {'id': 0, 'path': 'test/a_test.dart'},
              },
              {
                'type': 'testStart',
                'test': {'id': 1, 'name': 't1', 'suiteID': 0},
              },
              {'type': 'error', 'testID': 1, 'error': error},
              {
                'type': 'testDone',
                'testID': 1,
                'result': 'failure',
                'hidden': false,
                'skipped': false,
              },
              {'type': 'done', 'success': false},
            ].map(jsonEncode).join('\n'),
          );
      final one = reportIdentities(
        report('one.json', text(when: '2026-11-14T10:00:00Z')),
      );
      final two = reportIdentities(
        report('two.json', text(when: '2026-11-14T11:00:00Z')),
      );
      final same = reportIdentities(
        report('same.json', text(when: '2026-11-14T10:00:00Z')),
      );
      const key = 'test/a_test.dart: t1';
      expect(same.failures[key], one.failures[key]);
      expect(matches(same.texts[key]!, [one.texts[key]!]), isTrue);
      expect(matches(two.texts[key]!, [one.texts[key]!]), isFalse);
      expect(
        matches(text(when: '2026-11-15T10:00:00Z'), [
          one.texts[key]!,
          two.texts[key]!,
        ]),
        isFalse,
      );
    },
  );
}
