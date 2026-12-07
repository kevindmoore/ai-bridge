import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/state/assignment_draft.dart';

void main() {
  test('one paste extracts structured objective and all acceptance text', () {
    final x = AssignmentDraft.extract(
      '# Task\n## Objective\nCorrect the integrity check.\n## Workstream E — Acceptance and rollback\n- Authenticated source records only.\n- Regression tests pass.\n\nRollback if evidence changes.',
    );
    expect(x.objective, 'Correct the integrity check.');
    expect(x.criteria, contains('Rollback'));
    expect(x.reasons, isEmpty);
  });
  test(
    'fenced fake headings and conflicting requirements do not weaken criteria',
    () {
      final x = AssignmentDraft.extract(
        '```markdown\n## Objective\nFake objective\n```\n## Objective\nReal objective\n## Acceptance criteria\n- Original gate\n## Acceptance criteria\n- Different gate',
      );
      expect(x.objective, 'Real objective');
      expect(x.criteria, isEmpty);
      expect(x.reasons['criteria'], contains('Conflicting'));
    },
  );
  test('final checklist is selected only if earlier gates are demonstrably retained', () {
    final x = AssignmentDraft.extract(
      '## Objective\nDeliver verified behavior\n## Workstream A — Acceptance criteria\n- Original gate\n## Final acceptance criteria\n- Original gate\n- New gate',
    );
    expect(x.criteria, '- Original gate\n- New gate');
  });
  test('missing and undecided information stays missing', () {
    final x = AssignmentDraft.extract(
      '# Assignment\n## Objective\nTBD\n## Success criteria\nTo be determined',
    );
    expect(x.objective, isEmpty);
    expect(x.criteria, isEmpty);
  });
}
