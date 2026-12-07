import 'dart:io';
import '../monitor/monitor_outcomes.dart' show normalizeTestPath;

/// Test files a command of the execution deleted (`rm`, `git rm`) or moved out of the project (`mv`) that no longer exist in it.
///
/// A later run of the directory that used to hold such a file passes without ever executing it, so it proves nothing about the
/// file's failures. Used to keep those failures from being resolved by that vacuous coverage.
Set<String> removedTestFiles(Iterable<String> commands, String root) {
  final removed = <String>{};
  for (final command in commands) {
    for (final m in RegExp(r'(?:^|[;&|\n]|\s)(?:git\s+)?(mv|rm)\b([^;&|\n]*)').allMatches(command)) {
      final words = [
        for (final w in m.group(2)!.trim().split(RegExp(r'\s+')))
          if (w.isNotEmpty && !w.startsWith('-')) w.replaceAll(RegExp('[\'"]'), ''),
      ];
      // `mv a b` names a as removed and b as the destination; `rm a b` removes both. A move that stays inside the project is a
      // rename: the tests still run from their new place, so the old path is not a vanished probe.
      final prefix = root.endsWith('/') ? root : '$root/';
      bool inProject(String w) => !w.startsWith('/') || w.startsWith(prefix);
      final moved = m.group(1) == 'mv' && words.length > 1;
      if (moved && inProject(words.last)) continue;
      final gone = moved ? words.sublist(0, words.length - 1) : words;
      for (final w in gone.where((w) => w.endsWith('_test.dart'))) {
        final relative = w.startsWith('/') ? (w.startsWith(prefix) ? w.substring(prefix.length) : null) : w;
        if (relative != null && !File('$root/$relative').existsSync()) removed.add(normalizeTestPath(relative));
      }
    }
  }
  return removed;
}
