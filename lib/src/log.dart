import 'dart:io';

import 'security/redact.dart';

/// Optional file sink in addition to stderr; set by the server at startup.
IOSink? logSink;

/// Writes a timestamped, redacted line to stderr (and the log file).
void log(String message) {
  final line = '${DateTime.now().toIso8601String()} ${redact(message)}';
  stderr.writeln(line);
  logSink?.writeln(line);
}
