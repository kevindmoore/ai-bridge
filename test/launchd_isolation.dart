import 'dart:io';

import 'package:ai_bridge/bridge.dart';

/// The label prefix of the installed services; test fixtures must never use it.
const installedLabelPrefix = 'com.ai-bridge';

final _testPrefix = RegExp(r'^com\.ai-bridge\.(test|ntest|rtest)\d+$');

bool _inside(String path, String root) => path.startsWith(root.endsWith('/') ? root : '$root/');

/// The environment of every child process a service fixture starts: the same private HOME the parent
/// [Launchd] uses, so a child resolves `~/Library/LaunchAgents` (selected plist or the alternate that
/// install removes) inside the temporary root, never the real one.
Map<String, String> isolatedServiceEnv(Directory tmp, Map<String, String> extra) {
  final home = '${tmp.path}/home';
  Directory(home).createSync(recursive: true);
  return {...Platform.environment, ...extra, 'HOME': home}..remove('BRIDGE_SERVICE');
}

/// Throws when a fixture could resolve either plist location, the state directory or a label outside
/// [tmp], or collide with an installed service label. Pure: it only inspects paths.
void assertServiceIsolation({
  required String tmp,
  required Launchd launchd,
  required Map<String, String> childEnv,
  String? realHome,
}) {
  void bad(String why) => throw StateError('service fixture is not isolated: $why');
  if (!_inside(launchd.home, tmp)) bad('parent home ${launchd.home}');
  if (childEnv['HOME'] != launchd.home) bad('child HOME ${childEnv['HOME']} differs from parent home ${launchd.home}');
  if (!_inside(launchd.stateDir, tmp)) bad('state dir ${launchd.stateDir}');
  final prefix = launchd.settings.labelPrefix;
  if (prefix == installedLabelPrefix || !_testPrefix.hasMatch(prefix)) bad('label prefix $prefix');
  final real = realHome ?? Platform.environment['HOME'] ?? '';
  for (final s in serviceNames) {
    final label = launchd.label(s);
    // Both locations: the selected plist and the alternate one that install removes.
    for (final p in [
      '${launchd.home}/Library/LaunchAgents/$label.plist',
      '${launchd.stateDir}/launchd/$label.plist',
      launchd.plistPath(s),
    ]) {
      if (!_inside(p, tmp)) bad('plist $p');
    }
    if (real.isNotEmpty && File('$real/Library/LaunchAgents/$label.plist').existsSync()) {
      bad('label $label already installed in the real LaunchAgents');
    }
    if (launchd.environment(s)['HOME'] != launchd.home) bad('service environment HOME for $s');
  }
}
