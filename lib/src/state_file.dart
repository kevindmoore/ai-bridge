import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Reading and writing durable JSON state without turning damage into absence.
///
/// A state file is in exactly one of four conditions, and callers must not treat them alike:
/// * `missing`: there is no file. Nothing was ever recorded (or it was legitimately never created).
/// * `ok`: a JSON object, readable, of a supported version.
/// * `corrupt`: a file exists but is empty, truncated, not JSON, or not an object. A copy is preserved beside it
///   (`<file>.corrupt-<sha8>`, written once per distinct content) and the original is left in place.
/// * `unreadable`: the operating system refused the read right now. Nothing is quarantined; the next read may succeed.
/// * `unsupported_version`: the file declares a `schema_version` newer than this build understands. It is preserved
///   untouched and never rewritten by an older reader.
///
/// A fault is recomputed on every read (never cached), so a restored file recovers on its own. Writers call
/// [guardWrite] so a damaged record is never overwritten by a fresh one built from "absent".
class StateFault implements Exception {
  StateFault(this.path, this.kind, this.detail, {this.preservedAs});
  final String path;
  final String kind;
  final String detail;
  final String? preservedAs;

  Map<String, Object?> toJson() => {
    'kind': kind,
    'path': path,
    'detail': detail,
    'preserved_as': preservedAs,
  };

  @override
  String toString() => 'State record $path is $kind: $detail${preservedAs == null ? '' : ' (copy preserved at $preservedAs)'}. It was not replaced; restore a valid file to continue.';
}

class StateRead {
  StateRead.ok(this.map)
    : status = 'ok',
      fault = null;
  StateRead.missing()
    : status = 'missing',
      map = null,
      fault = null;
  StateRead.faulted(StateFault f)
    : status = f.kind,
      map = null,
      fault = f;
  final String status;
  final Map<String, Object?>? map;
  final StateFault? fault;
  bool get ok => status == 'ok';
  bool get missing => status == 'missing';
}

/// The marker a tolerant reader returns in place of a record it cannot trust. Every key other than `state_fault` is
/// absent, so code that tests for review/claim fields sees "nothing recorded" while code that must not proceed can
/// test [faultOf].
Map<String, Object?> faultMarker(StateFault f) => {'state_fault': f.toJson()};

Map<String, Object?>? faultOf(Map? record) => (record?['state_fault'] as Map?)?.cast<String, Object?>();

/// Parsed JSON files, kept while a file's modification time, change time and size are unchanged. The views read the
/// same records many times per build (the authorization record once per decision); parsing is the cost, so each file
/// is parsed once per change. A write (in this process or another) changes the stat and the next read parses again.
/// Readers receive a fresh deep copy, so a caller that edits what it read never alters what the next caller sees.
final _parsed = <String, ({FileStat stat, Object? value})>{};

bool _sameStat(FileStat a, FileStat b) =>
    a.modified == b.modified && a.changed == b.changed && a.size == b.size && a.type == b.type;

Object? _copyJson(Object? v) => v is Map
    ? <String, Object?>{for (final e in v.entries) e.key as String: _copyJson(e.value)}
    : v is List
    ? <Object?>[for (final x in v) _copyJson(x)]
    : v;

Object? _cachedJson(String path, FileStat stat) {
  final hit = _parsed[path];
  return hit != null && _sameStat(hit.stat, stat) ? _copyJson(hit.value) : null;
}

void _keepJson(String path, FileStat stat, Object? value) {
  if (stat.type != FileSystemEntityType.file) return;
  _parsed.remove(path);
  _parsed[path] = (stat: stat, value: _copyJson(value));
  if (_parsed.length > 512) _parsed.remove(_parsed.keys.first);
}

/// `jsonDecode(File(path).readAsStringSync())`, with the same exceptions, parsing [path] only after it changed.
Object? decodeJsonFile(String path) {
  final stat = FileStat.statSync(path);
  final hit = _cachedJson(path, stat);
  if (hit != null) return hit;
  final value = jsonDecode(File(path).readAsStringSync());
  _keepJson(path, stat, value);
  return value;
}

StateRead readStateJson(String path, {int? supportedVersion}) {
  final f = File(path);
  final String text;
  final stat = FileStat.statSync(path);
  final hit = _cachedJson(path, stat);
  if (hit is Map) {
    final v = hit['schema_version'];
    if (!(supportedVersion != null && v is int && v > supportedVersion)) return StateRead.ok(hit.cast<String, Object?>());
  }
  try {
    if (FileSystemEntity.typeSync(path, followLinks: false) == FileSystemEntityType.notFound) return StateRead.missing();
    text = f.readAsStringSync();
  } on FileSystemException catch (e) {
    if (!f.existsSync()) return StateRead.missing();
    return StateRead.faulted(StateFault(path, 'unreadable', e.osError?.message ?? e.message));
  } on FormatException catch (e) {
    return StateRead.faulted(StateFault(path, 'corrupt', 'not valid UTF-8 (${e.message})', preservedAs: _preserve(path)));
  }
  Object? j;
  try {
    if (text.trim().isEmpty) throw const FormatException('the file is empty');
    j = jsonDecode(text);
  } on FormatException catch (e) {
    return StateRead.faulted(StateFault(path, 'corrupt', 'not valid JSON: ${e.message}', preservedAs: _preserve(path)));
  }
  if (j is! Map) return StateRead.faulted(StateFault(path, 'corrupt', 'the top level is not an object', preservedAs: _preserve(path)));
  final v = j['schema_version'];
  if (supportedVersion != null && v is int && v > supportedVersion) {
    return StateRead.faulted(StateFault(path, 'unsupported_version', 'schema_version $v is newer than the supported $supportedVersion'));
  }
  _keepJson(path, stat, j);
  return StateRead.ok(j.cast<String, Object?>());
}

/// Copies the damaged file once per distinct content. The original stays where it is.
String? _preserve(String path) {
  try {
    final bytes = File(path).readAsBytesSync();
    final copy = '$path.corrupt-${sha256.convert(bytes).toString().substring(0, 8)}';
    if (!File(copy).existsSync()) File(copy).writeAsBytesSync(bytes);
    return copy;
  } on FileSystemException {
    return null;
  }
}

/// Throws when [path] holds a record this process cannot trust, so a writer never replaces damage with a record built
/// from "absent". A missing file is fine (first write).
void guardWrite(String path, {int? supportedVersion}) {
  final r = readStateJson(path, supportedVersion: supportedVersion);
  if (r.fault != null) throw r.fault!;
}

var _tmpCounter = 0;

/// Atomic replacement through a tmp name unique to this process and call, so concurrent writers never share (and
/// corrupt) one tmp file. Replacement alone does not serialize read-modify-write: callers hold a [StateLock] or are
/// the sole writer.
void writeAtomic(String path, String content) {
  final tmp = File('$path.tmp-$pid-${_tmpCounter++}');
  tmp.parent.createSync(recursive: true);
  tmp.writeAsStringSync(content, flush: true);
  try {
    tmp.renameSync(path);
  } on FileSystemException {
    if (tmp.existsSync()) tmp.deleteSync();
    rethrow;
  }
}
