import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../state_lock.dart';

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
  final tmp = File('$path.$pid.${randomToken(6)}.tmp');
  tmp.writeAsStringSync('');
  Process.runSync('chmod', ['600', tmp.path]);
  tmp.writeAsStringSync(content);
  tmp.renameSync(path);
}

/// Owner passphrase typed on the OAuth consent page to approve a client.
///
/// Stored as a PBKDF2-HMAC-SHA256 hash with its salt and iteration count. A
/// record made with fewer than [iterations] (210,000 before) still verifies
/// with its own count and is re-hashed with [iterations] at the next
/// successful check.
class OwnerPassphrase {
  OwnerPassphrase(this.path);
  final String path;

  /// OWASP's current recommendation for PBKDF2-HMAC-SHA256.
  static const iterations = 600000;

  bool get isSet => File(path).existsSync();

  String get _lockPath => '$path.lock';

  void set(String passphrase) {
    final encoded = _encode(passphrase);
    StateLock.run(_lockPath, () => writePrivateFile(path, encoded));
  }

  /// Encodes a fresh salt and hash. [binding] carries an existing
  /// [fingerprint] over (a re-hash of the same passphrase); without it the
  /// fingerprint changes, which ends every remote dashboard session.
  String _encode(String passphrase, {String? binding}) {
    final salt = List<int>.generate(16, (_) => _rng.nextInt(256));
    final hash = pbkdf2(passphrase, salt, iterations);
    return jsonEncode({
      'algorithm': 'pbkdf2-sha256',
      'iterations': iterations,
      'salt': base64.encode(salt),
      'hash': base64.encode(hash),
      'session_binding': ?binding,
    });
  }

  bool verify(String passphrase) {
    if (!isSet) return false;
    final raw = File(path).readAsStringSync();
    final j = jsonDecode(raw) as Map;
    final stored = j['iterations'] as int;
    final hash = pbkdf2(passphrase, base64.decode(j['salt'] as String), stored);
    if (!constantTimeEquals(base64.encode(hash), j['hash'] as String)) {
      return false;
    }
    if (stored < iterations) {
      try {
        final upgraded = _encode(passphrase, binding: _fingerprintOf(raw, j));
        // Only commit if the on-disk record was not concurrently replaced (e.g., set-passphrase).
        StateLock.run(_lockPath, () {
          final current = File(path);
          if (current.existsSync() && current.readAsStringSync() == raw) {
            writePrivateFile(path, upgraded);
          }
        });
      } on FileSystemException {
        // Verified all the same; the upgrade is retried at the next check.
      }
    }
    return true;
  }

  /// Identifies the current passphrase, not its hash format: remote
  /// dashboard sessions are bound to it. [set] changes it; the iteration
  /// upgrade in [verify] keeps it. Null when no passphrase is set.
  String? get fingerprint {
    final f = File(path);
    if (!f.existsSync()) return null;
    final raw = f.readAsStringSync();
    Object? j;
    try {
      j = jsonDecode(raw);
    } on FormatException {
      j = null;
    }
    return _fingerprintOf(raw, j is Map ? j : const {});
  }

  static String _fingerprintOf(String raw, Map j) =>
      (j['session_binding'] as String?) ?? sha256Hex(raw);
}
