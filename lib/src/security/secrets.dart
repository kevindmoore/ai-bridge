import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

final _rng = Random.secure();

/// URL-safe random token with [bytes] bytes of entropy.
String randomToken([int bytes = 32]) => base64Url
    .encode(List<int>.generate(bytes, (_) => _rng.nextInt(256)))
    .replaceAll('=', '');

String sha256Hex(String s) => sha256.convert(utf8.encode(s)).toString();

/// Constant-time comparison for secrets of equal encoding.
bool constantTimeEquals(String a, String b) {
  final x = utf8.encode(a), y = utf8.encode(b);
  var diff = x.length ^ y.length;
  for (var i = 0; i < min(x.length, y.length); i++) {
    diff |= x[i] ^ y[i];
  }
  return diff == 0;
}

/// PBKDF2-HMAC-SHA256 (RFC 8018), used to store the owner passphrase.
Uint8List pbkdf2(
  String password,
  List<int> salt,
  int iterations, [
  int length = 32,
]) {
  final hmac = Hmac(sha256, utf8.encode(password));
  final out = BytesBuilder();
  var block = 1;
  while (out.length < length) {
    final first = hmac.convert([
      ...salt,
      block >> 24,
      block >> 16 & 255,
      block >> 8 & 255,
      block & 255,
    ]).bytes;
    final acc = Uint8List.fromList(first);
    var u = first;
    for (var i = 1; i < iterations; i++) {
      u = hmac.convert(u).bytes;
      for (var j = 0; j < acc.length; j++) {
        acc[j] ^= u[j];
      }
    }
    out.add(acc);
    block++;
  }
  return Uint8List.fromList(out.takeBytes().sublist(0, length));
}

/// Writes [content] readable only by the current user.
void writePrivateFile(String path, String content) {
  final file = File(path);
  file.parent.createSync(recursive: true);
  final tmp = File('$path.tmp');
  tmp.writeAsStringSync('');
  Process.runSync('chmod', ['600', tmp.path]);
  tmp.writeAsStringSync(content);
  tmp.renameSync(path);
}

/// Owner passphrase typed on the OAuth consent page to approve a client.
class OwnerPassphrase {
  OwnerPassphrase(this.path);
  final String path;

  static const iterations = 210000;

  bool get isSet => File(path).existsSync();

  void set(String passphrase) {
    final salt = List<int>.generate(16, (_) => _rng.nextInt(256));
    final hash = pbkdf2(passphrase, salt, iterations);
    writePrivateFile(
      path,
      jsonEncode({
        'algorithm': 'pbkdf2-sha256',
        'iterations': iterations,
        'salt': base64.encode(salt),
        'hash': base64.encode(hash),
      }),
    );
  }

  bool verify(String passphrase) {
    if (!isSet) return false;
    final j = jsonDecode(File(path).readAsStringSync()) as Map;
    final hash = pbkdf2(
      passphrase,
      base64.decode(j['salt'] as String),
      j['iterations'] as int,
    );
    return constantTimeEquals(base64.encode(hash), j['hash'] as String);
  }
}
