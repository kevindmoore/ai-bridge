import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/state_file.dart';
import 'package:test/test.dart';

/// State files are parsed once per change (the Monitor's views read the same
/// records hundreds of times per build). A change on disk, from this process
/// or another, is read at once, and what one reader edits never reaches the
/// next reader.
void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('state_cache'));
  tearDown(() => dir.deleteSync(recursive: true));

  test('a rewrite is read at once; an edit by a reader is not kept', () {
    final path = '${dir.path}/record.json';
    File(path).writeAsStringSync(jsonEncode({
      'items': [
        {'id': 'a'},
      ],
    }));
    final first = decodeJsonFile(path) as Map;
    ((first['items'] as List).first as Map)['id'] = 'edited';
    (first['items'] as List).add({'id': 'added'});
    expect(decodeJsonFile(path), {
      'items': [
        {'id': 'a'},
      ],
    });
    final r = readStateJson(path);
    (r.map!['items'] as List).clear();
    expect((readStateJson(path).map!['items'] as List).length, 1);

    // As another process would: an atomic replacement with the same size.
    writeAtomic(path, jsonEncode({
      'items': [
        {'id': 'b'},
      ],
    }));
    expect(decodeJsonFile(path), {
      'items': [
        {'id': 'b'},
      ],
    });
    expect(((readStateJson(path).map!['items'] as List).first as Map)['id'], 'b');
  });

  test('faults are still recomputed on every read', () {
    final path = '${dir.path}/record.json';
    File(path).writeAsStringSync(jsonEncode({'schema_version': 1}));
    expect(readStateJson(path).ok, isTrue);
    File(path).writeAsStringSync('{"schema_ver');
    expect(readStateJson(path).status, 'corrupt');
    expect(() => decodeJsonFile(path), throwsFormatException);
    File(path).deleteSync();
    expect(readStateJson(path).missing, isTrue);
    expect(() => decodeJsonFile(path), throwsA(isA<FileSystemException>()));
    File(path).writeAsStringSync(jsonEncode({'schema_version': 3}));
    expect(readStateJson(path, supportedVersion: 2).status, 'unsupported_version');
  });
}
