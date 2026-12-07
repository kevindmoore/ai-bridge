import 'dart:convert';
import 'package:test/test.dart';
import 'support_review.dart';

/// Contract the Flutter client relies on: a project's executions are listed newest
/// first by created_at, with that timestamp present on every row.
void main() {
  test(
    'overview lists each project\'s executions newest first and every row carries created_at',
    () async {
      final h = await Harness.create();
      addTearDown(() async {
        await h.shutdown();
        h.dispose();
      });
      final ids = <String>[];
      for (var n = 0; n < 3; n++) {
        final e = await h.run('Ordering contract fixture $n MODE=edit');
        await h.completion(e);
        ids.add(e.id);
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      final project =
          (jsonDecode(jsonEncode(h.monitor.overview()))['projects'] as List)
              .cast<Map>()
              .singleWhere((p) => p['id'] == 'demo');
      final rows = (project['executions'] as List)
          .cast<Map>()
          .where((e) => ids.contains(e['id']))
          .toList();
      expect(
        rows.map((e) => e['id']).toList(),
        ids.reversed.toList(),
        reason: 'newest created execution first',
      );
      for (final e in rows) {
        expect(
          DateTime.tryParse('${e['created_at']}'),
          isNotNull,
          reason: 'created_at is present and parseable',
        );
      }
      final created = rows
          .map((e) => DateTime.parse('${e['created_at']}'))
          .toList();
      for (var i = 1; i < created.length; i++) {
        expect(
          created[i - 1].isBefore(created[i]),
          false,
          reason: 'non-increasing created_at',
        );
      }
    },
  );
}
