import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../security/secrets.dart';

const _maxEntries = 200;

/// Recent MCP activity, sanitized: event kind, tool name, outcome, timing
/// and (for `run_claude_task`) the execution id it created. Never tool
/// arguments, prompts, headers or tokens. Kept bounded and persisted in the
/// bridge state directory so the history survives bridge restarts.
class McpActivityLog {
  McpActivityLog(this.path) {
    _load();
  }

  final String? path;
  final List<Map<String, Object?>> _entries = [];
  final StreamController<Map<String, Object?>> _out =
      StreamController.broadcast();
  Timer? _flush;

  Stream<Map<String, Object?>> get updates => _out.stream;
  List<Map<String, Object?>> recent([int n = 50]) => _entries.length <= n
      ? List.of(_entries)
      : _entries.sublist(_entries.length - n);

  /// The most recent entry matching [test], including earlier bridge runs.
  Map<String, Object?>? last(bool Function(Map<String, Object?>) test) {
    for (final e in _entries.reversed) {
      if (test(e)) return e;
    }
    return null;
  }

  /// Durable audit of authenticated MCP traffic (initialize, tools/list,
  /// tool calls) with the caller evidence, next to the bounded recent list:
  /// `logs/mcp_calls.jsonl`, rotated by size (resource bound only).
  void _audit(Map<String, Object?> entry) {
    final p = path;
    if (p == null) return;
    try {
      final f = File('${File(p).parent.path}/logs/mcp_calls.jsonl')
        ..parent.createSync(recursive: true);
      if (f.existsSync() && f.lengthSync() > 5 << 20) {
        final old = File('${f.path}.1');
        if (old.existsSync()) old.deleteSync();
        f.renameSync(old.path);
      }
      f.writeAsStringSync('${jsonEncode(entry)}\n', mode: FileMode.append);
    } catch (_) {
      // Auditing never breaks MCP handling.
    }
  }

  /// Which tools a remote client (ChatGPT) last fetched. ChatGPT keeps that
  /// list until its connector is refreshed, so a tool added later is
  /// missing there although this bridge serves it (see [toolDiscovery]).
  void _discovered(Map<String, Object?> entry, List names) {
    final p = path;
    final caller = entry['caller'];
    if (p == null || caller is! Map || caller['via'] == 'local') return;
    if (caller['oauth_client'] == 'local-cli') return;
    try {
      writePrivateFile(
        toolDiscoveryPath(p),
        jsonEncode({
          'at': entry['at'],
          'oauth_client': caller['oauth_client'],
          'count': names.length,
          'names': names,
          'signature': ?entry['signature'],
        }),
      );
    } catch (_) {}
  }

  void _load() {
    final p = path;
    if (p == null || !File(p).existsSync()) return;
    try {
      final list = jsonDecode(File(p).readAsStringSync()) as List;
      _entries.addAll(list.whereType<Map>().map(Map<String, Object?>.from));
    } catch (_) {
      // A damaged history file is not worth failing the bridge over.
    }
  }

  /// [kind]: bridge_start, probe (no token), rejected (expired/unknown
  /// token), initialize, tool.
  void record(String kind, [Map<String, Object?> data = const {}]) {
    final now = DateTime.now().toUtc();
    final last = _entries.isEmpty ? null : _entries.last;
    // Collapse bursts of identical probes/rejections into one counted row.
    if (last != null &&
        (kind == 'probe' || kind == 'rejected') &&
        last['kind'] == kind &&
        last['reason'] == data['reason'] &&
        now.difference(DateTime.parse(last['at'] as String)).inMinutes < 10) {
      last['count'] = ((last['count'] as int?) ?? 1) + 1;
      last['at'] = now.toIso8601String();
      _out.add(last);
      _scheduleSave();
      return;
    }
    final entry = {'at': now.toIso8601String(), 'kind': kind, ...data};
    final names = entry.remove('names');
    final signature = entry.remove('signature');
    if (kind == 'tools_list' && signature != null) entry['signature'] = signature;
    if (kind == 'tools_list' && names is List) _discovered(entry, names);
    entry.remove('signature');
    if (data['caller'] != null) _audit(entry);
    _entries.add(entry);
    if (_entries.length > _maxEntries) _entries.removeAt(0);
    _out.add(entry);
    _scheduleSave();
  }

  void _scheduleSave() {
    if (path == null) return;
    _flush ??= Timer(const Duration(seconds: 2), () {
      _flush = null;
      save();
    });
  }

  void save() {
    final p = path;
    if (p == null) return;
    writePrivateFile(p, jsonEncode(_entries));
  }

  void dispose() {
    _flush?.cancel();
    save();
    _out.close();
  }
}

/// A signature of what a tools/list shows a client: each tool's name,
/// description and input schema. ChatGPT keeps the list it fetched until its
/// connector is refreshed, so a changed description or schema is as invisible
/// there as a new tool; comparing names alone cannot show that.
String toolListSignature(List<Map<String, Object?>> definitions) {
  final sorted = [...definitions]
    ..sort((a, b) => '${a['name']}'.compareTo('${b['name']}'));
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final d in sorted) [d['name'], d['description'], d['inputSchema']],
          ]),
        ),
      )
      .toString()
      .substring(0, 16);
}

/// Where this bridge records the signature of the tool list it serves now.
String servedToolSignaturePath(String activityPath) =>
    '${File(activityPath).parent.path}/mcp_tool_signature.json';

/// Where the last remote tools/list is recorded, next to [activityPath].
String toolDiscoveryPath(String activityPath) =>
    '${File(activityPath).parent.path}/mcp_tool_discovery.json';

/// The tools [served] by this bridge that the remote client's last
/// tools/list did not include, with when it fetched it; null when no
/// remote list is recorded.
({String at, int count, List<String> missing, bool changed})? toolDiscovery(
  String activityPath,
  Iterable<String> served,
) {
  final f = File(toolDiscoveryPath(activityPath));
  if (!f.existsSync()) return null;
  try {
    final j = jsonDecode(f.readAsStringSync()) as Map;
    final seen = {for (final n in (j['names'] as List)) '$n'};
    String? current;
    try {
      current = (jsonDecode(File(servedToolSignaturePath(activityPath)).readAsStringSync()) as Map)['signature'] as String?;
    } catch (_) {}
    return (
      // Only a recorded fetch signature that differs from what is served now
      // shows changed descriptions; an older record without one is unknown.
      changed: current != null && j['signature'] != null && j['signature'] != current,
      at: '${j['at']}',
      count: seen.length,
      missing: [
        for (final n in served)
          if (!seen.contains(n)) n,
      ],
    );
  } catch (_) {
    return null;
  }
}
