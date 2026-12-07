import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/owner_actions.dart';
import 'package:bridge_monitor/ui/start_task.dart';

import 'support.dart' as fixture;

/// The slow "Approve and start" (2026-11-15): while the owner's action is
/// with the Bridge the page sends no reads that would compete with it, and
/// re-reads once it is answered; an approval whose launch is still being
/// started is reported as starting; only the start-task view asks for the
/// repository check.
void main() {
  test('reads wait while an action is posting, then the page re-reads',
      () async {
    final api = fixture.FakeApi(),
        c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    final held = Completer<Json>();
    api.onPost = (_, _, _) => held.future;
    final action = c.mutate(
      'approvals/demo/controls',
      {'action': 'approve_proposal'},
      'decision',
      localOnly: false,
    );
    await Future<void>.delayed(Duration.zero);
    api.gets.clear();
    final waiting = [c.refresh(), c.refresh(), c.refresh()];
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(api.gets, isEmpty, reason: 'no reads while the action is posting');

    held.complete({'launch_state': 'starting'});
    final result = await action;
    await Future.wait(waiting);
    expect(result['launch_state'], 'starting');
    expect(api.gets, contains('overview'));
    expect(api.gets, contains('projects/demo/automation'));
    expect(
      api.gets.where((p) => p == 'projects/demo/automation'),
      hasLength(1),
      reason: 'one re-read, not one per deferred request',
    );
    c.dispose();
  });

  test('a refused action still re-reads afterwards', () async {
    final api = fixture.FakeApi(),
        c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    api.onPost = (_, _, _) async => throw Exception('refused');
    api.gets.clear();
    await expectLater(
      c.mutate(
        'approvals/demo/controls',
        {'action': 'approve_proposal'},
        'decision',
        localOnly: false,
      ),
      throwsA(anything),
    );
    await c.refresh();
    expect(api.gets, contains('projects/demo/automation'));
    c.dispose();
  });

  test('an approval still being started reads as starting, not as blocked',
      () {
    final text = journeyResult({
      'completed_steps': ['protected_operation_permission', 'assignment_approval'],
      'remaining_step': 'launch',
      'launch_state': 'starting',
      'launch_note':
          'Approval saved. The Bridge is checking the launch gates and starting the assignment; this page updates when it runs.',
    })!;
    expect(text, contains('assignment approval saved'));
    expect(text, contains('starting the assignment'));
    expect(text, isNot(contains('has not launched')));
  });

  testWidgets('only the start-task view asks for the repository check', (
    tester,
  ) async {
    final api = fixture.FakeApi(),
        c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    expect(
      api.gets.where((p) => p.contains('repository=check')),
      isEmpty,
      reason: 'the periodic reads leave the git check out',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StartTaskPage(c: c, project: c.project!),
      ),
    );
    await tester.pumpAndSettle();
    expect(api.gets, contains('projects/demo/automation?repository=check'));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });
}
