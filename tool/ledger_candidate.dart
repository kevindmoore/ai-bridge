// Prepares (never installs) a candidate provenance ledger: the current ledger with ONLY the named entries replaced by
// the provenance retained with their original bytes. Dry run by default; refuses to write the installed ledger.
//
//   dart run tool/ledger_candidate.dart --current <ledger> --retained <ledger> --retained-dir <dir> \
//       --out <candidate path> [--names bridge_test,chatgpt_handoff]
import 'dart:convert';
import 'dart:io';

import 'deploy_provenance.dart' show sha256OfFile;

const helperNames = ['bridge_test', 'chatgpt_handoff'];
const _requiredSourceKeys = ['git_head', 'source_tree_sha256', 'uncommitted_changes_in_scope', 'scope'];

Map<String, Object?> _asMap(Object? v, String what) {
  if (v is! Map) throw StateError('$what is not a JSON object.');
  return v.cast<String, Object?>();
}

/// The ledger text format `recordArtifact` writes.
String encodeLedger(Map<String, Object?> ledger) => const JsonEncoder.withIndent('  ').convert(ledger);

/// [current] with only [names] replaced by their entries from [retained]. Every retained entry must bind to the exact bytes
/// of its artifact in [retainedDir] and to the path the current ledger already uses for that name; anything incomplete or
/// mismatched is rejected. Entries are copied verbatim (original build provenance); restoration metadata never goes in them.
Map<String, Object?> candidateLedger({
  required Map<String, Object?> current,
  required Map<String, Object?> retained,
  required Directory retainedDir,
  List<String> names = helperNames,
}) {
  for (final key in ['schema_version', 'canonical_source']) {
    if (current[key] != retained[key]) throw StateError('Ledgers disagree on $key: ${current[key]} vs ${retained[key]}.');
  }
  final artifacts = _asMap(current['artifacts'], 'current artifacts');
  final originals = _asMap(retained['artifacts'], 'retained artifacts');
  final result = {...artifacts};
  for (final name in names) {
    final now = artifacts[name] == null ? throw StateError('Current ledger has no $name entry.') : _asMap(artifacts[name], name);
    final original = originals[name] == null ? throw StateError('Retained ledger has no $name entry.') : _asMap(originals[name], 'retained $name');
    for (final k in ['path', 'sha256', 'recorded_at']) {
      if (original[k] is! String || (original[k] as String).isEmpty) throw StateError('Retained $name provenance lacks $k.');
    }
    final source = original['source'] == null ? throw StateError('Retained $name provenance lacks source.') : _asMap(original['source'], 'retained $name source');
    for (final k in _requiredSourceKeys) {
      if (source[k] == null) throw StateError('Retained $name provenance lacks source.$k.');
    }
    if (original['path'] != now['path']) throw StateError('Retained $name path ${original['path']} is not the installed path ${now['path']}.');
    final file = File('${retainedDir.path}/$name');
    if (!file.existsSync()) throw StateError('No retained artifact at ${file.path}.');
    if (sha256OfFile(file) != original['sha256']) {
      throw StateError('Retained $name bytes ${sha256OfFile(file)} do not match its provenance ${original['sha256']}.');
    }
    result[name] = original;
  }
  return {...current, 'artifacts': result};
}

Future<void> main(List<String> args) async => exitCode = await _run(args);

Future<int> _run(List<String> args) async {
  String? arg(String f) => args.contains(f) && args.indexOf(f) + 1 < args.length ? args[args.indexOf(f) + 1] : null;
  final currentPath = arg('--current');
  final retainedPath = arg('--retained');
  final dir = arg('--retained-dir');
  final out = arg('--out');
  if (currentPath == null || retainedPath == null || dir == null || out == null) {
    stderr.writeln('usage: ledger_candidate.dart --current <ledger> --retained <ledger> --retained-dir <dir> --out <candidate> [--names a,b]');
    return 64;
  }
  String real(String path) => File(path).existsSync() ? File(path).resolveSymbolicLinksSync() : File(path).absolute.path;
  if (real(out) == real(currentPath)) {
    stderr.writeln('Refusing to write the installed ledger; --out must be a different file.');
    return 1;
  }
  try {
    final currentText = File(currentPath).readAsStringSync();
    final current = _asMap(jsonDecode(currentText), 'current ledger');
    final retained = _asMap(jsonDecode(File(retainedPath).readAsStringSync()), 'retained ledger');
    final names = arg('--names')?.split(',') ?? helperNames;
    final candidate = candidateLedger(current: current, retained: retained, retainedDir: Directory(dir), names: names);
    final text = encodeLedger(candidate);
    File(out).writeAsStringSync(text); // no trailing newline, like recordArtifact
    stdout.writeln('format round-trip of current ledger byte-identical: ${encodeLedger(current) == currentText.trimRight()}');
    stdout.writeln('replaced: ${names.join(', ')}');
    stdout.writeln('candidate written to $out (the installed ledger was not touched)');
    return 0;
  } on StateError catch (e) {
    stderr.writeln(e.message);
    return 1;
  }
}
