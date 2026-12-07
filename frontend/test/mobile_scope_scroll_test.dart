import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';

import 'support.dart' as fixture;

void main() {
  testWidgets(
    'phone swipes over read-only development instructions continue scrolling the page',
    (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final api = fixture.FakeApi()..current = fixture.overview(remote: true),
          events = fixture.FakeEvents();
      api.handlers['approvals'] = () async {
        final d = fixture.owner();
        final owner = (d['owner_controls'] as List).first as Map;
        owner['autonomy'] = {
          'enabled': true,
          'development_effort': {
            'objective': List.generate(
              12,
              (i) =>
                  'Development instruction $i: preserve the exact evidence and independently review each engineering milestone.',
            ).join('\n'),
            'scope': 'Routine code, tests and bounded validation only; protected operations excluded.',
            'root_execution_id': 'e1',
          },
        };
        return d;
      };
      final c = MonitorController(api, events);
      await c.start();
      await t.pump();
      await c.refresh();
      await t.pumpWidget(BridgeApp(controller: c, start: false));
      await t.pumpAndSettle();
      await t.tap(find.text('Settings'));
      await t.pumpAndSettle();
      final field = find.byKey(const Key('development-instructions'));
      await t.ensureVisible(field);
      await t.pumpAndSettle();
      final outer = find
          .ancestor(of: field, matching: find.byType(Scrollable))
          .first;
      final position = t.state<ScrollableState>(outer).position;
      final before = position.pixels;
      for (var i = 0; i < 10; i++) {
        await t.dragFrom(const Offset(190, 430), const Offset(0, -220));
        await t.pumpAndSettle();
      }
      expect(
        position.pixels,
        greaterThan(before + 100),
        reason: 'Instructions must not trap all vertical swipes inside an uneditable nested text scroller.',
      );
      expect(api.posted, isEmpty);
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
}
