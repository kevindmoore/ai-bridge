import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

/// A decision's version must cover what is offered. The reviewer can amend
/// the review a decision is presented from without touching the stored
/// record's history; an action offered before the amendment must be stale.
void main() {
  const options = <Map>[
    {'id': 'A', 'label': 'Run the exploratory diagnostic'},
    {'id': 'B', 'label': 'Defer the diagnostic'},
  ];
  List<Map> actions(List<Map> o, {String label = 'Choose A'}) => [
    for (final x in o)
      {
        'outcome': 'choose',
        'option': x['id'],
        'label': label,
        'confirmation': 'Record ${x['id']}',
      },
    {'outcome': 'defer', 'label': 'Decide later', 'confirmation': 'Defer'},
  ];
  String v(String stored, String title, List<Map> o, List<Map> a) =>
      OwnerDecisionCenter.offerVersion(stored, title, o, a);

  test('same offer, same version', () {
    expect(
      v('s', 'T', options, actions(options)),
      v('s', 'T', options, actions(options)),
    );
  });

  test(
    'amended options, labels, confirmations or title change the version',
    () {
      final base = v('s', 'T', options, actions(options));
      const numeric = <Map>[
        {'id': '1', 'label': 'Run the exploratory diagnostic'},
        {'id': '2', 'label': 'Defer the diagnostic'},
      ];
      expect(v('s', 'T', numeric, actions(numeric)), isNot(base));
      expect(
        v('s', 'T', options, actions(options, label: 'Run it')),
        isNot(base),
      );
      expect(v('s', 'Another title', options, actions(options)), isNot(base));
      expect(v('t', 'T', options, actions(options)), isNot(base));
      final other = actions(options)..[0]['confirmation'] = 'Record A, amended';
      expect(v('s', 'T', options, other), isNot(base));
    },
  );
}
