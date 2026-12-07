import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/ui/common.dart';
import 'package:bridge_monitor/ui/dashboard.dart';

// pageBody scrolls under a PageStorageKey. A disclosure tile whose key is not itself a PageStorageKey
// reads the page's stored scroll offset (a double) as its expanded state (a bool) and throws.
// The failure appears only after the page offset was stored, so it is intermittent in use.
final mode = ValueNotifier<int>(1);
final shown = ValueNotifier<bool>(true);
Widget host() => MaterialApp(
  home: Scaffold(
    body: ValueListenableBuilder<bool>(
      valueListenable: shown,
      builder: (context, on, _) => on
          ? ValueListenableBuilder<int>(
              valueListenable: mode,
              builder: (context, count, _) => pageBody('dashboard', [
                for (var i = 0; i < 40; i++) paragraph('filler line $i'),
                ...workEvidence({
                  'execution': {'id': 'e'},
                  'engineering': {
                    'milestones': [
                      for (var n = 0; n < count; n++) milestone(n),
                    ],
                    'counts': {'verified': count},
                  },
                }),
              ]),
            )
          : const SizedBox(),
    ),
  ),
);
Json milestone(int n) => {
  'id': 'm$n',
  'title': 'Milestone $n',
  'state': 'verified',
  'detail': 'Evidence $n',
};

void main() {
  testWidgets(
    'milestone disclosures keep working after the page scroll offset is stored',
    (t) async {
      t.view.physicalSize = const Size(900, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      mode.value = 1;
      shown.value = true;
      await t.pumpWidget(host());
      await t.pumpAndSettle();
      await t.drag(find.byType(SingleChildScrollView), const Offset(0, -1500));
      await t.pumpAndSettle();
      shown.value = false;
      await t.pumpAndSettle();
      shown.value = true;
      await t.pumpAndSettle(); // the page is left and reopened: its offset is stored and restored
      mode.value = 3;
      await t.pumpAndSettle(); // new milestones appear on the reopened page
      expect(
        t.takeException(),
        isNull,
        reason: 'a disclosure must not read the scroll offset as its expanded state',
      );
      expect(
        find.textContaining('Milestone 2', skipOffstage: false),
        findsOneWidget,
      );
    },
  );
}
