import 'dart:math';

import 'log.dart';
import 'security/redact.dart';

final _random = Random.secure();

/// A short correlation identifier for one internal failure. It is not a secret: it is shown to the caller and
/// written next to the full exception in the server log, so the two can be matched.
String newReference([String prefix = 'err']) {
  final time = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
  final salt = _random.nextInt(1 << 20).toRadixString(36).padLeft(4, '0');
  return '$prefix-$time-$salt';
}

/// What a caller may see of an internal failure: the exception type and a clipped, redacted first line of its
/// message with absolute paths, long opaque tokens and e-mail addresses removed. Never a stack trace.
String sanitizeError(Object error, {int max = 160}) {
  var line = '$error'.split('\n').first.trim();
  line = redact(line);
  line = line.replaceAll(RegExp(r'(?:/[A-Za-z0-9._~@+-]+){2,}'), '[path]');
  line = line.replaceAll(RegExp(r'\b[A-Za-z0-9+/_=-]{32,}\b'), '[token]');
  line = line.replaceAll(RegExp(r'[\w.+-]+@[\w-]+(?:\.[\w-]+)+'), '[email]');
  if (line.length > max) line = '${line.substring(0, max)}…';
  return '${error.runtimeType}${line.isEmpty ? '' : ': $line'}';
}

/// Logs an internal failure in full (message and stack trace) under a fresh reference and returns that reference.
String logInternalFailure(String where, Object error, StackTrace stack) {
  final reference = newReference();
  log('Internal failure [$reference] in $where: $error\n$stack');
  return reference;
}

/// Logs a correctable validation failure (a package or argument the Bridge refused) in full under a `val-` reference.
String logValidationFailure(String where, Object error, StackTrace stack) {
  final reference = newReference('val');
  log('Validation failure [$reference] in $where: $error\n$stack');
  return reference;
}
