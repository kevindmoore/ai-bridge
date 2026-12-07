import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Flutter's PageStorage identifies saved state ONLY by the PageStorageKeys on a widget and its ancestors, never by type. An
/// ExpansionTile (which reads `as bool?`) and a Scrollable inside it (which saves a numeric offset) therefore share one
/// identifier; on dart2js a stored offset of 0.0 is an `int`, so the tile fails with "type 'int' is not a subtype of type
/// 'bool?'". This is the mechanism; the fix is to keep each tile's content in its own storage bucket.
Widget app(Widget Function(Widget content) wrap, {required bool visible}) => MaterialApp(
  home: Scaffold(
    body: visible
        ? ListView(children: [
            ExpansionTile(
              key: const PageStorageKey('row'),
              title: const Text('Row'),
              initiallyExpanded: true,
              children: [
                wrap(SizedBox(height: 80, child: ListView(children: [for (var i = 0; i < 30; i++) Text('line $i')]))),
              ],
            ),
          ])
        : const SizedBox(),
  ),
);

void main() {
  testWidgets('without isolation a scrollable inside a keyed tile writes its offset where the tile reads its expansion', (tester) async {
    await tester.pumpWidget(app((c) => c, visible: true));
    await tester.drag(find.text('line 3'), const Offset(0, -40));
    await tester.pumpAndSettle();
    await tester.pumpWidget(app((c) => c, visible: false)); // leaves the page: the scroll offset is saved
    await tester.pumpWidget(app((c) => c, visible: true)); // returns: the tile reads what the scrollable wrote
    final error = tester.takeException();
    expect(error, isNotNull, reason: 'the collision must be reproducible for the isolation to mean anything');
    expect('$error', contains('is not a subtype of type'));
    expect('$error', contains('bool?'));
  });

  testWidgets('with the content in its own storage bucket the same sequence is safe', (tester) async {
    Widget isolated(Widget c) => PageStorage(bucket: PageStorageBucket(), child: c);
    await tester.pumpWidget(app(isolated, visible: true));
    await tester.drag(find.text('line 3'), const Offset(0, -40));
    await tester.pumpAndSettle();
    await tester.pumpWidget(app(isolated, visible: false));
    await tester.pumpWidget(app(isolated, visible: true));
    expect(tester.takeException(), isNull);
    expect(find.text('Row'), findsOneWidget);
  });
}
