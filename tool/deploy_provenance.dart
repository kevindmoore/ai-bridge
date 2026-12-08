// Deployment layout rules for the Bridge (see AGENTS.md "Single source checkout").
//
//   dart run tool/deploy_provenance.dart check-canonical
//   dart run tool/deploy_provenance.dart record <name> <artifact path> <server|monitor>
//   dart run tool/deploy_provenance.dart publish-handoff [--dry-run] [--dest <path>]
//
// Never starts or restarts a service and never touches durable Bridge state.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

const canonicalMarker = '.bridge-canonical-checkout';

/// Source paths each artifact class is built from (hashed into its provenance).
const sourceScopes = <String, List<String>>{
  'server': ['bin', 'lib', 'pubspec.yaml', 'pubspec.lock'],
  'monitor': ['frontend/assets', 'frontend/lib', 'frontend/pubspec.yaml', 'frontend/pubspec.lock', 'frontend/web', 'tool/build_monitor.dart'],
};

String sha256OfFile(File f) => sha256.convert(f.readAsBytesSync()).toString();

/// Null when [root] may build, else the refusal text. The optional marker file names the canonical checkout's own
/// physical path; without a marker any checkout may build, with one only the checkout it names.
String? canonicalProblem(String root) {
  final physical = Directory(root).resolveSymbolicLinksSync();
  final marker = File('$physical/$canonicalMarker');
  if (!marker.existsSync()) return null;
  final named = marker.readAsStringSync().trim();
  if (named != physical) {
    return 'Refusing to build: $physical is not the canonical Bridge source checkout ($canonicalMarker names $named).';
  }
  return null;
}

ProcessResult _git(String root, List<String> args) => Process.runSync('git', args, workingDirectory: root);

/// sha256 over the sorted (path, content hash) of every tracked or untracked, non-ignored file in [scope].
String sourceTreeHash(String root, List<String> scope) {
  final out = _git(root, ['ls-files', '-z', '-c', '-o', '--exclude-standard', '--', ...scope]).stdout as String;
  final files = out.split('\u0000').where((p) => p.isNotEmpty).toSet().toList()..sort();
  final h = StringBuffer();
  for (final p in files) {
    final f = File('$root/$p');
    if (f.existsSync()) h.writeln('$p ${sha256OfFile(f)}');
  }
  return sha256.convert(utf8.encode(h.toString())).toString();
}

Map<String, Object?> sourceInfo(String root, String scopeName) {
  final scope = sourceScopes[scopeName]!;
  final head = '${_git(root, ['rev-parse', 'HEAD']).stdout}'.trim();
  final branch = '${_git(root, ['rev-parse', '--abbrev-ref', 'HEAD']).stdout}'.trim();
  final dirty = '${_git(root, ['status', '--porcelain', '--', ...scope]).stdout}'.trim().isNotEmpty;
  return {
    'git_head': head,
    'branch': branch,
    'uncommitted_changes_in_scope': dirty,
    // Identifies the exact bytes built from when the working tree is not a commit.
    'source_tree_sha256': sourceTreeHash(root, scope),
    'scope': scope,
  };
}

/// Records (merging) the artifact's hash and the source revision that produced it in `build/artifacts.json`.
Map<String, Object?> recordArtifact(String root, String name, String artifactPath, String scopeName) {
  final problem = canonicalProblem(root);
  if (problem != null) throw StateError(problem);
  final file = File(artifactPath);
  if (!file.existsSync()) throw StateError('No artifact at $artifactPath.');
  final ledger = File('$root/build/artifacts.json');
  final current = ledger.existsSync() ? (jsonDecode(ledger.readAsStringSync()) as Map).cast<String, Object?>() : <String, Object?>{};
  final artifacts = ((current['artifacts'] as Map?) ?? {}).cast<String, Object?>();
  artifacts[name] = {
    'path': file.absolute.path,
    'sha256': sha256OfFile(file),
    'recorded_at': DateTime.now().toUtc().toIso8601String(),
    'source': sourceInfo(root, scopeName),
  };
  ledger.parent.createSync(recursive: true);
  File('${ledger.path}.tmp')
    ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert({'schema_version': 1, 'canonical_source': Directory(root).resolveSymbolicLinksSync(), 'artifacts': artifacts}))
    ..renameSync(ledger.path);
  return (artifacts[name] as Map).cast<String, Object?>();
}

/// The program path the handoff agent's launchd job runs (the only runtime path outside the Codex checkout).
String? handoffRuntimePath({String? plist}) {
  final path = plist ?? '${Platform.environment['HOME']}/Library/LaunchAgents/com.ai-bridge.handoff-agent.plist';
  final f = File(path);
  if (!f.existsSync()) return null;
  final r = Process.runSync('plutil', ['-extract', 'ProgramArguments.1', 'raw', '-o', '-', path]);
  return r.exitCode == 0 ? '${r.stdout}'.trim() : null;
}

/// Copies the built handoff executable (and its provenance) to the runtime path; nothing else. Atomic rename, so a
/// running agent keeps its old image until it is restarted by the owner. Source is never copied.
List<String> publishHandoff(String root, {required String dest, bool dryRun = false}) {
  final problem = canonicalProblem(root);
  if (problem != null) throw StateError(problem);
  final physicalRoot = Directory(root).resolveSymbolicLinksSync();
  final src = File('$physicalRoot/build/chatgpt_handoff');
  if (!src.existsSync()) throw StateError('Build the handoff executable first: ${src.path} is missing.');
  if (!dest.endsWith('/build/chatgpt_handoff')) {
    throw StateError('Refusing to publish: $dest is not a build/chatgpt_handoff runtime path.');
  }
  if (File(dest).absolute.path == src.absolute.path) throw StateError('The destination is the canonical build itself.');
  final ledger = File('$physicalRoot/build/artifacts.json');
  Map? recorded;
  if (ledger.existsSync()) {
    final artifacts = (jsonDecode(ledger.readAsStringSync()) as Map)['artifacts'];
    final entry = artifacts is Map ? artifacts['chatgpt_handoff'] : null;
    recorded = entry is Map ? entry : null;
  }
  if (recorded == null || recorded['sha256'] != sha256OfFile(src)) {
    throw StateError('The built handoff executable has no matching provenance record; record it with `dart run tool/deploy_provenance.dart record chatgpt_handoff build/chatgpt_handoff server`.');
  }
  final steps = ['copy ${src.path} -> $dest', 'write $dest.provenance.json'];
  if (dryRun) return ['dry run (nothing written):', ...steps];
  final target = File(dest);
  if (!target.parent.existsSync()) throw StateError('${target.parent.path} does not exist.');
  src.copySync('$dest.tmp');
  Process.runSync('chmod', ['755', '$dest.tmp']);
  File('$dest.tmp').renameSync(dest);
  File('$dest.provenance.json').writeAsStringSync(const JsonEncoder.withIndent('  ').convert({'artifact': 'chatgpt_handoff', 'canonical_source': physicalRoot, ...recorded.cast<String, Object?>()}));
  return steps;
}

Future<int> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent.path;
  try {
    switch (args.isEmpty ? '' : args.first) {
      case 'check-canonical':
        final p = canonicalProblem(root);
        if (p != null) {
          stderr.writeln(p);
          return 1;
        }
        stdout.writeln('canonical source checkout: ${Directory(root).resolveSymbolicLinksSync()}');
        return 0;
      case 'record':
        if (args.length != 4 || !sourceScopes.containsKey(args[3])) {
          stderr.writeln('usage: record <name> <artifact path> <server|monitor>');
          return 64;
        }
        final r = recordArtifact(root, args[1], args[2], args[3]);
        stdout.writeln('${args[1]} sha256 ${r['sha256']} source ${(r['source'] as Map)['git_head']} tree ${(r['source'] as Map)['source_tree_sha256']}');
        return 0;
      case 'publish-handoff':
        final dryRun = args.contains('--dry-run');
        final i = args.indexOf('--dest');
        final dest = i >= 0 && i + 1 < args.length ? args[i + 1] : handoffRuntimePath();
        if (dest == null) {
          stderr.writeln('No handoff runtime path found (pass --dest <.../build/chatgpt_handoff>).');
          return 64;
        }
        publishHandoff(root, dest: dest, dryRun: dryRun).forEach(stdout.writeln);
        return 0;
      default:
        stderr.writeln('usage: deploy_provenance.dart check-canonical | record <name> <path> <server|monitor> | publish-handoff [--dry-run] [--dest <path>]');
        return 64;
    }
  } on StateError catch (e) {
    stderr.writeln(e.message);
    return 1;
  }
}
