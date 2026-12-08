import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

/// The owner passphrase hash: new records use 600,000 PBKDF2 iterations; a
/// record from before (210,000) keeps working, verified with its own count,
/// and is re-hashed at the next successful check without ending remote
/// dashboard sessions.
void main() {
  late Directory dir;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('owner-passphrase-');
    path = '${dir.path}/owner_passphrase.json';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Map<String, Object?> record() =>
      (jsonDecode(File(path).readAsStringSync()) as Map)
          .cast<String, Object?>();

  test('a new passphrase is stored with 600,000 iterations', () {
    final p = OwnerPassphrase(path)..set('new passphrase');
    expect(OwnerPassphrase.iterations, 600000);
    expect(record()['iterations'], 600000);
    expect(record()['algorithm'], 'pbkdf2-sha256');
    expect(p.verify('new passphrase'), isTrue);
    expect(p.verify('wrong'), isFalse);
  });

  test('a 210,000-iteration record verifies with its stored count and is '
      'upgraded at the next successful check; a wrong passphrase changes '
      'nothing', () {
    // Exactly what the previous release wrote.
    final salt = List<int>.generate(16, (i) => i * 7);
    final legacy = jsonEncode({
      'algorithm': 'pbkdf2-sha256',
      'iterations': 210000,
      'salt': base64.encode(salt),
      'hash': base64.encode(pbkdf2('old passphrase', salt, 210000)),
    });
    File(path).writeAsStringSync(legacy);
    final p = OwnerPassphrase(path);
    final before = p.fingerprint;
    expect(before, sha256Hex(legacy), reason: 'the previous session binding');

    expect(p.verify('wrong'), isFalse);
    expect(File(path).readAsStringSync(), legacy);

    expect(p.verify('old passphrase'), isTrue);
    final upgraded = record();
    expect(upgraded['iterations'], 600000);
    expect(upgraded['salt'], isNot(base64.encode(salt)));
    expect(upgraded['hash'], isNot(jsonDecode(legacy)['hash']));
    // Remote dashboard sessions made before the upgrade stay valid.
    expect(p.fingerprint, before);

    expect(p.verify('old passphrase'), isTrue);
    expect(p.verify('wrong'), isFalse);
    expect(record()['iterations'], 600000);
    expect(p.fingerprint, before);
  });

  test('changing the passphrase still ends remote dashboard sessions', () {
    final p = OwnerPassphrase(path)..set('first');
    final first = p.fingerprint;
    p.set('second');
    expect(p.fingerprint, isNot(first));
    expect(p.verify('first'), isFalse);
    expect(p.verify('second'), isTrue);
  });
}
