import 'dart:async';

import 'package:flutter/material.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';

import 'support.dart' as fixture;

void main() {
  Future<(MonitorController, fixture.FakeApi)> setup(
    WidgetTester t, {
    bool owner = true,
    bool active = false,
  }) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    final api = fixture.FakeApi()
      ..current = {
        ...fixture.overview(remote: true, active: active),
        'authentication': {
          'state': owner ? 'authenticated_owner' : 'authenticated_viewer',
          'role': owner ? 'owner' : 'viewer',
        },
        'capabilities': {
          'task_creation': owner,
          'automation_controls': owner,
          'execution_stop': owner,
        },
      };
    final c = MonitorController(api, fixture.FakeEvents());
    await c.start();
    await c.refresh();
    await t.pumpWidget(BridgeApp(controller: c, start: false));
    await t.pumpAndSettle();
    return (c, api);
  }

  testWidgets(
    'phone owner starts the reviewed assignment once using the existing one-paste form',
    (t) async {
      final (_, api) = await setup(t);
      expect(
        t
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Start Task'),
            )
            .onPressed,
        isNotNull,
      );
      await t.tap(find.text('Start Task'));
      await t.pumpAndSettle();
      await t.enterText(
        find.byType(TextField),
        '# Objective\nVerify the exact isolated phone task.\n# Acceptance Criteria\nThe focused fixture checks pass and all evidence is retained.',
      );
      await t.ensureVisible(find.text('Review assignment'));
      await t.tap(find.text('Review assignment'));
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Confirm and launch'));
      await t.tap(find.text('Confirm and launch'));
      await t.pumpAndSettle();
      expect(api.posted, hasLength(1));
      expect(api.posted.single.path, 'projects/demo/tasks');
      expect(api.posted.single.body['confirm_workspace'], '/fixture/demo');
      expect(api.posted.single.action, 'launch');
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'phone owner can pause and stop the exact execution while Start Task respects active work',
    (t) async {
      final (c, api) = await setup(t, active: true);
      expect(
        t
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Start Task'),
            )
            .onPressed,
        isNull,
      );
      await t.tap(find.text('Pause Automation'));
      await t.pumpAndSettle();
      await t.tap(find.text('Confirm pause'));
      await t.pumpAndSettle();
      expect(api.posted.single.path, 'projects/demo/automation');
      expect(api.posted.single.body['action'], 'pause');
      await t.ensureVisible(find.text('Stop Execution'));
      await t.pumpAndSettle();
      await t.tap(find.text('Stop Execution'));
      await t.pumpAndSettle();
      await t.tap(find.widgetWithText(FilledButton, 'Stop Execution'));
      await t.pumpAndSettle();
      expect(api.posted.last.path, 'executions/running/stop');
      expect(api.posted.last.body['project'], 'demo');
      expect(api.posted.last.body['confirm'], 'running');
      c.connected.value = false;
      await t.pump();
      expect(
        t
            .widget<TextButton>(
              find.widgetWithText(TextButton, 'Pause Automation'),
            )
            .onPressed,
        isNull,
      );
      expect(
        t
            .widget<TextButton>(
              find.widgetWithText(TextButton, 'Stop Execution'),
            )
            .onPressed,
        isNull,
      );
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'current automation response replaces stale overview controls after pause',
    (t) async {
      final (c, api) = await setup(t);
      api.handlers['projects/demo/automation'] = () async => {
        ...fixture.automation('demo'),
        'state': 'paused',
      };
      await c.refresh();
      await t.pumpAndSettle();
      expect(find.text('Resume Automation'), findsOneWidget);
      expect(find.text('Pause Automation'), findsNothing);
      expect(api.posted, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'remote viewers retain disabled lifecycle controls even with raw launch flags',
    (t) async {
      final (_, api) = await setup(t, owner: false);
      expect(
        t
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, 'Start Task'),
            )
            .onPressed,
        isNull,
      );
      expect(
        t
            .widget<TextButton>(
              find.widgetWithText(TextButton, 'Pause Automation'),
            )
            .onPressed,
        isNull,
      );
      expect(
        t
            .widget<TextButton>(
              find.widgetWithText(TextButton, 'Stop Automation'),
            )
            .onPressed,
        isNull,
      );
      expect(api.posted, isEmpty);
      await t.pumpWidget(const SizedBox());
    },
  );
  test(
    'an old stream snapshot racing an owner action cannot leave stale controls',
    () async {
      final api = fixture.FakeApi(), events = fixture.FakeEvents();
      final c = MonitorController(api, events);
      await c.start();
      await c.refresh();
      final stale = fixture.overview(), fresh = fixture.overview();
      ((fresh['projects'] as List).first['automation'] as Map)['state'] =
          'paused';
      final delayed = Completer<Json>();
      var reads = 0;
      api.handlers['overview'] = () {
        reads++;
        return reads == 1 ? delayed.future : Future.value(fresh);
      };
      final action = c.mutate('projects/demo/automation', {
        'action': 'pause',
        'confirm': 'demo',
      }, 'automation');
      await fixture.flush();
      events.send('bridge-events', 'overview', stale);
      delayed.complete(fresh);
      await action;
      expect(reads, 2);
      expect(c.project!.automation, 'paused');
      expect(c.busy.peek(), false);
      expect(api.posted, hasLength(1));
      await c.dispose();
    },
  );
}
