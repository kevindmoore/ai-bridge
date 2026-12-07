import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Files whose change can affect any test; a change to one of them means
/// the impact cannot be narrowed (run the full suite).
const globalTestInputs = [
  'pubspec.yaml',
  'pubspec.lock',
  'analysis_options.yaml',
  'dart_test.yaml',
  'build.yaml',
  'l10n.yaml',
  'test/flutter_test_config.dart',
];

final _directive = RegExp(
  r'''^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);
final _conditional = RegExp(r'''\bif\s*\([^)]*\)\s*['"]([^'"]+)['"]''');
final _stringLiteral = RegExp(r'''['"]([A-Za-z0-9_.][A-Za-z0-9_./-]*)['"]''');

/// File and directory access whose path is not a plain literal (e.g.
/// `File('$dir/x')`, `File(path.join(...))`): such inputs are unknown.
final _dynamicIo = RegExp(
  r'''\b(?:File|Directory|Link)\s*\(\s*(?!['"][^'"$]*['"]\s*\))''',
);

/// Static view of a Dart/Flutter project's tests: the import closure of
/// each test, the data paths it names literally, and content fingerprints.
/// Used to choose which tests a change can affect and whether an earlier
/// verified result is still valid for byte-identical inputs.
class TestImpact {
  TestImpact(this.root, {this.extraInputs = const []})
    : packageName = _packageName(root),
      usesFlutter = _usesFlutter(root);

  final String root;
  final String? packageName;
  final bool usesFlutter;

  /// Project-relative files or directories every test depends on
  /// (configured, e.g. shared acceptance data).
  final List<String> extraInputs;

  final Map<String, Set<String>> _deps = {};
  final Map<String, Set<String>> _data = {};
  final Map<String, bool> _dynamic = {};
  final Map<String, String> _hashes = {};
  final Map<String, Set<String>> _closures = {};
  final Map<String, bool> _exists = {};
  late final Set<String> _topLevel = {
    for (final e in Directory(root).listSync(followLinks: false))
      e.path.substring(root.length + 1),
  };

  /// Whether a literal names an existing project path (only literals under
  /// an existing top-level entry are checked on disk).
  bool _isProjectPath(String rel) {
    if (!_topLevel.contains(rel.split('/').first)) return false;
    return _exists.putIfAbsent(
      rel,
      () =>
          FileSystemEntity.typeSync('$root/$rel') !=
          FileSystemEntityType.notFound,
    );
  }

  static String? _packageName(String root) {
    final f = File('$root/pubspec.yaml');
    if (!f.existsSync()) return null;
    return RegExp(
      r'^name:\s*(\S+)',
      multiLine: true,
    ).firstMatch(f.readAsStringSync())?[1];
  }

  static bool _usesFlutter(String root) {
    final f = File('$root/pubspec.yaml');
    return f.existsSync() &&
        RegExp(r'sdk:\s*flutter').hasMatch(f.readAsStringSync());
  }

  /// All `*_test.dart` files under test/ (project-relative, sorted).
  List<String> testFiles() {
    final dir = Directory('$root/test');
    if (!dir.existsSync()) return const [];
    return [
      for (final f in dir.listSync(recursive: true, followLinks: false))
        if (f is File && f.path.endsWith('_test.dart'))
          f.path.substring(root.length + 1),
    ]..sort();
  }

  String _read(String rel) {
    try {
      return File('$root/$rel').readAsStringSync();
    } catch (_) {
      return '';
    }
  }

  /// Local Dart files [rel] imports, exports or includes as parts.
  Set<String> _directDeps(String rel) => _deps.putIfAbsent(rel, () {
    final text = _read(rel);
    final dir = rel.contains('/') ? rel.substring(0, rel.lastIndexOf('/')) : '';
    final out = <String>{};
    final uris = [
      ..._directive.allMatches(text).map((m) => m[1]!),
      ..._conditional.allMatches(text).map((m) => m[1]!),
    ];
    for (final uri in uris) {
      String? path;
      if (uri.startsWith('package:$packageName/')) {
        path = 'lib/${uri.substring('package:$packageName/'.length)}';
      } else if (!uri.contains(':')) {
        path = _normalize(dir.isEmpty ? uri : '$dir/$uri');
      }
      if (path != null && File('$root/$path').existsSync()) out.add(path);
    }
    _dynamic[rel] = _dynamicIo.hasMatch(text);
    final literals = {
      for (final m in _stringLiteral.allMatches(text))
        if (m[1]!.contains('/') && _isProjectPath(_normalize(m[1]!)))
          _normalize(m[1]!)
        // A bare top-level directory name (`Directory('lib')`, a scan of
        // the sources): the whole directory is an input.
        else if (_topLevel.contains(m[1]) &&
            FileSystemEntity.isDirectorySync('$root/${m[1]}'))
          m[1]!,
    };
    // A Dart script a test runs by path (e.g. `dart run tool/x.dart`) is a
    // dependency like an import; other named paths are data.
    for (final l in literals) {
      if (l.endsWith('.dart') && File('$root/$l').existsSync()) out.add(l);
    }
    _data[rel] = {
      for (final l in literals)
        if (!l.endsWith('.dart')) l,
    };
    return out;
  });

  /// [rel] plus every local Dart file it reaches through imports.
  Set<String> closure(String rel) => _closures.putIfAbsent(rel, () {
    final seen = <String>{};
    final queue = [rel];
    while (queue.isNotEmpty) {
      final f = queue.removeLast();
      if (!seen.add(f)) continue;
      queue.addAll(_directDeps(f));
    }
    if (File('$root/test/flutter_test_config.dart').existsSync()) {
      seen.add('test/flutter_test_config.dart');
    }
    return seen;
  });

  /// Data files or directories the test's closure names literally.
  Set<String> dataInputs(String rel) => {
    for (final f in closure(rel)) ...?_data[f],
    ...extraInputs,
  };

  /// True when the closure opens files through computed paths and no
  /// shared test inputs are declared, so its inputs cannot be known and an
  /// earlier result must never be reused. With declared inputs, computed
  /// paths are assumed to stay inside them (the project owner's statement).
  bool hasDynamicInputs(String rel) =>
      extraInputs.isEmpty && closure(rel).any((f) => _dynamic[f] ?? false);

  /// Fingerprint of everything [rel] is known to depend on: its Dart
  /// closure, literal data paths, global config files and the toolchain.
  String inputsHash(String rel) {
    final parts = <String>[];
    final files = {...closure(rel), ...globalTestInputs};
    for (final f in files.toList()..sort()) {
      parts.add('$f:${_fileHash(f)}');
    }
    for (final d in dataInputs(rel).toList()..sort()) {
      parts.add('data:$d:${_pathHash(d)}');
    }
    parts.add('toolchain:${toolchainFingerprint()}');
    return sha256.convert(utf8.encode(parts.join('\n'))).toString();
  }

  /// Content hash; files over 20 MB are identified by size and
  /// modification time instead.
  String _fileHash(String rel) => _hashes.putIfAbsent(rel, () {
    final f = File('$root/$rel');
    if (!f.existsSync()) return 'absent';
    final stat = f.statSync();
    if (stat.size > 20 * 1024 * 1024) {
      return 'stat:${stat.size}:${stat.modified.millisecondsSinceEpoch}';
    }
    return sha256.convert(f.readAsBytesSync()).toString();
  });

  /// A file's hash, or for a directory a content fingerprint of every file
  /// under it (files over 20 MB fall back to size and modification time via
  /// [_fileHash]).
  String _pathHash(String rel) {
    final type = FileSystemEntity.typeSync('$root/$rel');
    if (type != FileSystemEntityType.directory) return _fileHash(rel);
    return _hashes.putIfAbsent('dir:$rel', () {
      final entries = <String>[];
      for (final f in Directory(
        '$root/$rel',
      ).listSync(recursive: true, followLinks: false)) {
        if (f is! File) continue;
        final childRel = f.path.substring(root.length + 1);
        entries.add('$childRel:${_fileHash(childRel)}');
      }
      entries.sort();
      return sha256.convert(utf8.encode(entries.join('\n'))).toString();
    });
  }

  String? _toolchain;

  /// The Flutter (or Dart) SDK in use: its resolved location and version.
  String toolchainFingerprint() => _toolchain ??= () {
    final exe = usesFlutter ? 'flutter' : 'dart';
    final which = Process.runSync('/usr/bin/which', [exe]);
    if (which.exitCode != 0) return 'unknown';
    final real = File(
      (which.stdout as String).trim(),
    ).resolveSymbolicLinksSync();
    final sdk = File(real).parent.parent.path;
    final version = [
      '$sdk/bin/cache/flutter.version.json',
      '$sdk/version',
    ].map(File.new).where((f) => f.existsSync()).firstOrNull;
    return '$real:${version == null ? '' : sha256.convert(version.readAsBytesSync())}';
  }();

  /// Tests a set of changed files can affect. `unknown` lists changes whose
  /// impact cannot be traced (config, assets, data no test names), which
  /// call for the full suite.
  ({Set<String> tests, List<String> unknown}) affected(List<String> changed) {
    final tests = testFiles();
    final hit = <String>{};
    final unknown = <String>[];
    for (final c in changed) {
      if (globalTestInputs.contains(c)) {
        unknown.add(c);
        continue;
      }
      if (c.endsWith('_test.dart') && c.startsWith('test/')) {
        hit.add(c);
        continue;
      }
      var traced = false;
      for (final t in tests) {
        // Imported (Dart) or read as data, including directory scans.
        final reaches =
            (c.endsWith('.dart') && closure(t).contains(c)) ||
            dataInputs(t).any((d) => c == d || c.startsWith('$d/'));
        if (reaches) {
          hit.add(t);
          traced = true;
        }
      }
      // A Dart file no test imports cannot break a test; anything else that
      // is not traced (assets, data read through computed paths) might.
      if (!traced && !(c.endsWith('.dart') || _isDocumentation(c))) {
        unknown.add(c);
      }
    }
    return (tests: hit, unknown: unknown);
  }

  static bool _isDocumentation(String path) =>
      RegExp(r'\.(md|txt|rst)$', caseSensitive: false).hasMatch(path) &&
      !path.startsWith('test/');
}

String _normalize(String path) {
  final out = <String>[];
  for (final part in path.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (out.isNotEmpty) out.removeLast();
    } else {
      out.add(part);
    }
  }
  return out.join('/');
}
