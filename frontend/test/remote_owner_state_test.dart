import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/presentation.dart';

void main() {
  test('orphan architecture hold never masquerades as an actionable owner approval', () {
    final a = Automation({
      'project': 'demo',
      'continuation': {
        'blocked_by': 'owner_judgment',
        'blocked_because': 'The review recorded architecture concerns.',
        'pending_owner_decisions': [],
        'planned': {'needs_user_confirmation': false},
      },
    });
    expect(assignmentNeedsOwnerAction(a), false);
    expect(blockerMessage(a), contains('nothing for you to approve'));
  });
  test('actual owner decisions remain distinct from proposal consent', () {
    final a = Automation({
      'continuation': {
        'blocked_by': 'owner_judgment',
        'pending_owner_decisions': [
          {'id': 'actual-decision'},
        ],
      },
    });
    expect(blockerMessage(a), contains('must be resolved'));
    expect(assignmentNeedsOwnerAction(a), false);
  });
  test('a client viewer or missing capability response never grants remote approval controls', () {
    for (final raw in [
      {'read_only': true},
      {'read_only': true, 'owner': true},
      {
        'read_only': true,
        'authentication': {'state': 'authenticated_viewer', 'role': 'viewer'},
      },
    ]) {
      final o = Overview(raw);
      expect(o.canApprove, false);
      expect(o.canDecide, false);
    }
  });
}
