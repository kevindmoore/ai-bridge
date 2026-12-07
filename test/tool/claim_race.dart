import 'dart:io';

import 'package:ai_bridge/bridge.dart';

/// One claim attempt from its own process (OS locks exclude processes):
/// `claim_race.dart <state dir> <holder> <go file>`. Waits for the go file
/// so all racers claim at the same moment; prints the resulting holder and
/// generation.
Future<void> main(List<String> a) async {
  final go = File(a[2]);
  while (!go.existsSync()) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  final r = ReviewClaims(a[0]).claim(
    'exec_race',
    a[1],
    observer: a[1] == ReviewClaims.cloud
        ? ReviewClaims.scheduledTask
        : ReviewClaims.localAgent,
  );
  stdout.writeln('${r.granted} ${r.claim['holder']} ${r.claim['generation']}');
}
