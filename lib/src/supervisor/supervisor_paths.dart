import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// `<state dir>/supervisor/<project>/`: the supervisor's runtime folder.
String supervisorDir(String stateDir, String project) =>
    '$stateDir/supervisor/$project';

String channelSecretPath(String dir) => '$dir/channel.secret';
String receiptsPath(String dir) => '$dir/receipts.jsonl';

/// The channel secret, created (mode 0600, never world-readable at any
/// moment) when missing.
String ensureChannelSecret(String dir) {
  Directory(dir).createSync(recursive: true);
  final f = File(channelSecretPath(dir));
  if (f.existsSync()) {
    final s = f.readAsStringSync().trim();
    if (s.isNotEmpty) return s;
  }
  final rnd = Random.secure();
  final token = [
    for (var i = 0; i < 32; i++) rnd.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  f.createSync();
  Process.runSync('chmod', ['600', f.path]);
  f.writeAsStringSync('$token\n');
  return token;
}

String? readChannelSecret(String dir) {
  final f = File(channelSecretPath(dir));
  if (!f.existsSync()) return null;
  final s = f.readAsStringSync().trim();
  return s.isEmpty ? null : s;
}

/// Appends one receipt (`received` or `acknowledged`) for an event.
void recordReceipt(String dir, String kind, String eventId, {DateTime? at}) {
  try {
    Directory(dir).createSync(recursive: true);
    File(receiptsPath(dir)).writeAsStringSync(
      '${jsonEncode({'at': (at ?? DateTime.now().toUtc()).toIso8601String(), 'kind': kind, 'event_id': eventId})}\n',
      mode: FileMode.append,
    );
  } on FileSystemException {
    // A receipt that cannot be written never blocks the supervisor.
  }
}

/// The last received and acknowledged receipts, or nulls.
({Map<String, Object?>? received, Map<String, Object?>? acknowledged})
lastReceipts(String dir) {
  Map<String, Object?>? received, acknowledged;
  final f = File(receiptsPath(dir));
  if (f.existsSync()) {
    for (final line in f.readAsLinesSync()) {
      try {
        final m = (jsonDecode(line) as Map).cast<String, Object?>();
        if (m['kind'] == 'received') received = m;
        if (m['kind'] == 'acknowledged') acknowledged = m;
      } catch (_) {}
    }
  }
  return (received: received, acknowledged: acknowledged);
}
