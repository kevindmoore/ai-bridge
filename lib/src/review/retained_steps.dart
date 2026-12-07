import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../execution/execution.dart';
import '../monitor/monitor_classify.dart' show validationKind;
import '../monitor/monitor_outcomes.dart' show shellCwdAfter, validationOutcome;
import '../security/paths.dart';
import 'canonical.dart';
import 'lineage.dart' show isFinishedWork;
import 'retained_capture.dart';
import 'review_events.dart';

/// Checks recovered from validators whose complete output was redirected into a retained file.
///
/// A task often runs several validators in one shell command and sends each one's output to its own file with its
/// exit status appended (`cmd > FILE 2>&1; echo "exit=$?" >> FILE`, directly, in a subshell, or through a small
/// wrapper function). The tool result then holds only a clipped tail, so the Bridge could not judge the command and
/// recorded it as unknown. The retained files are the validators' own complete output: this module recognizes the
/// redirect shapes generically (no project, tool or command names), reads each file the Bridge itself, and derives one
/// check per validator through the same outcome classifier used for inline output.
///
/// Nothing here executes a command. A file counts only when it was written inside the execution by that invocation
/// (modified after the command began, not after the execution ended, and not later overwritten by another step) and
/// ends with its exit status. Anything else is an `unknown` step whose basis names the file and the repair.
class RetainedStep {
  RetainedStep(this.name, this.file, this.command, {this.exitFile, this.errFile, this.cwd = '', this.header = false});
  final String name, file, command;

  /// The wrapper wrote the command line it ran as the first line of [file] (`echo "\$ $*" > OUT` before
  /// `"$@" >> OUT 2>&1`, 2026-11-25). That line is the wrapper's own record of its arguments, not validator output.
  final bool header;

  /// The validator's stderr in its own file (`cmd > OUT 2> ERR; echo "exit=$?" > OUT.exit`); null when stderr went to
  /// [file] too. Its content is read after [file]'s, so the classifier sees the complete output.
  final String? errFile;

  /// A separate file holding only the validator's exit status (`cmd > OUT 2>&1; echo $? > OUT.exit`); null when the
  /// status is appended to [file] itself.
  final String? exitFile;

  /// The shell directory (absolute, or relative to where the command began) the validator ran in.
  final String cwd;
}

class _Fn {
  _Fn(this.param, this.path);
  final String param, path;
}

class _Scope {
  _Scope(this.env, this.cwd, this.fns, [this.readScript]);
  final Map<String, String> env;
  String cwd;
  final Map<String, _Fn> fns;
  final String? Function(String path)? readScript;
  _Scope copy() => _Scope({...env}, cwd, {...fns}, readScript);
}

/// Parsed steps and the statements that could not be accounted for.
class RetainedParse {
  final steps = <RetainedStep>[];
  final unaccounted = <String>[];
  bool get complete => unaccounted.isEmpty;
}

/// Top-level statements: split on newline, `;`, `&&`, `||` and a lone `&`, outside quotes, parentheses, braces and
/// here-documents. A pipeline stays one statement.
List<String> shellStatements(String script) {
  final out = <String>[];
  final buf = StringBuffer();
  var depth = 0;
  String? quote;
  void flush() {
    final s = buf.toString().trim();
    if (s.isNotEmpty) out.add(s);
    buf.clear();
  }

  for (var i = 0; i < script.length; i++) {
    final c = script[i];
    if (quote != null) {
      buf.write(c);
      if (c == r'\' && quote == '"' && i + 1 < script.length) {
        buf.write(script[++i]);
      } else if (c == quote) {
        quote = null;
      }
      continue;
    }
    if (c == r'\' && i + 1 < script.length) {
      buf.write(c);
      buf.write(script[++i]);
      continue;
    }
    if (c == '"' || c == "'") {
      quote = c;
      buf.write(c);
      continue;
    }
    if (c == '#' && depth == 0 && (buf.isEmpty || buf.toString().endsWith(' ') || buf.toString().endsWith('\n'))) {
      while (i + 1 < script.length && script[i + 1] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '(' || c == '{') depth++;
    if (c == ')' || c == '}') depth--;
    if (depth == 0 && script.startsWith('<<', i) && !script.startsWith('<<<', i)) {
      final marker = RegExp(r'''^<<-?\s*(["']?)([A-Za-z_][A-Za-z0-9_]*)\1''').firstMatch(script.substring(i));
      if (marker != null) {
        buf.write(marker.group(0));
        i += marker.group(0)!.length;
        final rest = script.indexOf('\n', i);
        if (rest < 0) {
          i = script.length;
          break;
        }
        buf.write(script.substring(i, rest));
        final terminator = RegExp('^\\s*${RegExp.escape(marker.group(2)!)}\\s*\$', multiLine: true);
        final body = terminator.firstMatch(script.substring(rest + 1));
        i = body == null ? script.length : rest + 1 + body.end - 1;
        flush();
        continue;
      }
    }
    if (depth == 0 && (c == '\n' || c == ';')) {
      flush();
      continue;
    }
    if (depth == 0 && c == '&' && i + 1 < script.length && script[i + 1] == '&') {
      flush();
      i++;
      continue;
    }
    if (depth == 0 && c == '|' && i + 1 < script.length && script[i + 1] == '|') {
      flush();
      i++;
      continue;
    }
    if (depth == 0 && c == '&' && !(i > 0 && (script[i - 1] == '>' || script[i - 1] == '<'))) {
      flush();
      continue;
    }
    buf.write(c);
  }
  flush();
  return out;
}

String _normalize(String cwd, String relative) {
  final absolute = cwd.startsWith('/') || relative.startsWith('/');
  final parts = <String>[];
  for (final p in (relative.startsWith('/') ? relative : '$cwd/$relative').split('/')) {
    if (p.isEmpty || p == '.') continue;
    if (p == '..') {
      if (parts.isEmpty) throw StateError('path leaves the project');
      parts.removeLast();
    } else {
      parts.add(p);
    }
  }
  return '${absolute ? '/' : ''}${parts.join('/')}';
}

String _expand(String value, Map<String, String> env) {
  if (value.contains(r'$(') || value.contains('`')) throw StateError('command substitution is not interpreted');
  // `${=NAME}` is zsh's word-splitting expansion of NAME (2026-11-25): the same words as `$NAME` in sh.
  return value.replaceAllMapped(RegExp(r'\$(?:\{=?([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))'), (m) {
    final v = env[m.group(1) ?? m.group(2)];
    if (v == null) throw StateError('unknown shell variable');
    return v;
  });
}

String _unquote(String v) => v.length >= 2 && (v.startsWith('"') && v.endsWith('"') || v.startsWith("'") && v.endsWith("'")) ? v.substring(1, v.length - 1) : v;

/// The label a task writes before a validator's exit status (`exit=0`, `EXIT_STATUS=0`, `exit_code 1`, `rc=0`). The label is
/// only a name: what counts is the status the shell echoed straight after the redirected validator, never a claim in prose.
const exitStatusLabel = r'(?:exit(?:[ _-]?(?:status|code))?|rc)';

/// The status line a finished retained validator output ends with; group 1 is the exit code.
final exitStatusLine = RegExp(r'(?:^|\n)' + exitStatusLabel + r'[ =](\d+)\s*$', caseSensitive: false);

final _exitEcho = RegExp(r'^echo\s+"' + exitStatusLabel + r'[ =]\$\?"\s*>>\s*(\S+)$', caseSensitive: false);
final _ignorable = RegExp(r'^(mkdir\s|wait$|wait\s|echo\s|tail\s|head\s|cat\s|true$|:$|set\s|ls\s|wc\s|sleep\s)');

/// The exit status echoed into its own file straight after the redirected validator: `echo $? > F`, or with a label
/// (`echo "exit=$?" > F`). The status file holds that one value.
final _exitSibling = RegExp(r'^echo\s+"?(?:' + exitStatusLabel + r'[ =])?\$\?"?\s*>\s*(\S+)$', caseSensitive: false);

/// A subshell whose own output is discarded or sent to the background (`( ... ) > /dev/null 2>&1 &`): its statements
/// are read as if written directly; the outer redirect only silences what they did not redirect themselves.
final _silencedSubshell = RegExp(r'^\((.*)\)\s*(?:(?:>|&>)\s*/dev/null(?:\s+2>&1)?)?$', dotAll: true);

/// A wrapper SCRIPT FILE a run wrote once and then called per check, `run.sh <label> <command...>` (2026-11-24): it keeps
/// the label (`label=$1; shift`), may change to an absolute directory, runs the rest of its arguments exactly once with the
/// complete output in one file (`"$@" > OUT 2>&1`) and writes that invocation's own exit status straight after it into a
/// second file (`echo $? > EXIT`, or `status=$?` then `echo "$status" > EXIT`). Anything else that runs a command, writes
/// a file, or uses the arguments again makes it not a wrapper (null): the Bridge reads only what the script provably recorded.
///
/// 2026-11-25: the run may first write its own command line as the output file's first line (`echo "\$ $*" > OUT`) and
/// then append the complete output (`"$@" >> OUT 2>&1`); [header] is then true and that first line is not validator
/// output. Its own folder may be named `$(dirname "$0")` as well as `$(cd "$(dirname "$0")" && pwd)`.
class WrapperScript {
  WrapperScript(this.param, this.out, this.exit, this.env, this.cwd, {this.header = false});
  final String param, out, exit;
  final Map<String, String> env;
  final String? cwd;
  final bool header;
}

final _wrapperParam = RegExp(r'^([A-Za-z_]\w*)="?\$\{?1\}?"?$');
final _wrapperOwnDir = RegExp(r'^([A-Za-z_]\w*)="?\$\((?:cd\s+"?\$\(dirname\s+"?\$0"?\)"?\s*&&\s*pwd|dirname\s+"?\$0"?)\)"?$');
final _wrapperRun = RegExp(r'^"\$@"\s*>\s*(\S+)\s+2>&1$');
final _wrapperHeader = RegExp(r'^echo\s+"\\\$\s+\$[*@]"\s*>\s*(\S+)$');
final _wrapperAppend = RegExp(r'^"\$@"\s*>>\s*(\S+)\s+2>&1$');
final _wrapperSaved = RegExp(r'^([A-Za-z_]\w*)=\$\?$');

WrapperScript? parseWrapperScript(String content, {required String scriptDir}) {
  final env = <String, String>{};
  String? param, out, exit, cwd, header;
  final st = shellStatements(content);
  try {
    for (var i = 0; i < st.length; i++) {
      final s = st[i].trim();
      final p = _wrapperParam.firstMatch(s);
      if (p != null) {
        if (param != null || out != null) return null;
        param = p[1];
        continue;
      }
      if (s == 'shift' || s == 'shift 1') continue;
      final own = _wrapperOwnDir.firstMatch(s);
      if (own != null && out == null) {
        env[own[1]!] = scriptDir;
        continue;
      }
      final assign = RegExp(r'^([A-Za-z_]\w*)=(\S*)$').firstMatch(s);
      if (assign != null && out == null && !assign[2]!.contains(r'$?')) {
        env[assign[1]!] = _expand(_unquote(assign[2]!), env);
        continue;
      }
      final cd = RegExp(r'^cd\s+(\S+)$').firstMatch(s);
      if (cd != null && out == null) {
        final target = _expand(_unquote(cd[1]!), env);
        if (!target.startsWith('/')) return null;
        cwd = _normalize('/', target);
        continue;
      }
      final head = _wrapperHeader.firstMatch(s);
      if (head != null) {
        if (header != null || out != null || param == null) return null;
        header = _unquote(head[1]!);
        continue;
      }
      final appended = _wrapperAppend.firstMatch(s);
      final run = _wrapperRun.firstMatch(s) ?? appended;
      if (run != null) {
        if (out != null || param == null || i + 1 >= st.length) return null;
        // Appending is a wrapper only right after its own header line into the same file; overwriting may not follow one.
        if ((appended != null) != (header != null) || (header != null && _unquote(run[1]!) != header)) return null;
        out = _unquote(run[1]!);
        final next = st[i + 1].trim();
        final direct = _exitSibling.firstMatch(next);
        if (direct != null) {
          exit = _unquote(direct[1]!);
          i++;
          continue;
        }
        final saved = _wrapperSaved.firstMatch(next);
        if (saved == null || i + 2 >= st.length) return null;
        final echo = RegExp(r'^echo\s+"?\$\{?' + RegExp.escape(saved[1]!) + r'\}?"?\s*>\s*(\S+)$').firstMatch(st[i + 2].trim());
        if (echo == null) return null;
        exit = _unquote(echo[1]!);
        i += 2;
        continue;
      }
      if (s.contains(r'$@') || s.contains(r'$*')) return null;
      if (!s.contains('>') && (_ignorable.hasMatch(s) || RegExp(r'^exit(?:\s+\S+)?$').hasMatch(s))) continue;
      return null;
    }
  } on StateError {
    return null;
  }
  if (param == null || out == null || exit == null || out == exit) return null;
  return WrapperScript(param, out, exit, env, cwd, header: header != null);
}

/// The shell variables a Bridge execution always has: its own scratch folder as TMPDIR/TMP/TEMP.
Map<String, String> retainedScratchEnv(Execution e) => {'TMPDIR': e.scratchDir, 'TMP': e.scratchDir, 'TEMP': e.scratchDir};

/// Parses the retained-output redirect shapes in [command]. [root] only anchors path normalization. [env] holds the
/// variables the run is known to have (see [retainedScratchEnv]).
RetainedParse parseRetainedSteps(String command, {String startCwd = '', Map<String, String> env = const {}, String? Function(String path)? readScript}) {
  final result = RetainedParse();
  _run(shellStatements(command), _Scope({...env}, startCwd, {}, readScript), result);
  return result;
}

void _run(List<String> statements, _Scope scope, RetainedParse out) {
  for (var i = 0; i < statements.length; i++) {
    final s = statements[i].trim();
    if (s.isEmpty) continue;
    try {
      if (s.startsWith('(') && s.endsWith(')')) {
        _run(shellStatements(s.substring(1, s.length - 1)), scope.copy(), out);
        continue;
      }
      final silenced = s.startsWith('(') ? _silencedSubshell.firstMatch(s) : null;
      if (silenced != null) {
        _run(shellStatements(silenced.group(1)!), scope.copy(), out);
        continue;
      }
      final fn = RegExp(r'^([A-Za-z_]\w*)\(\)\s*\{(.*)\}$', dotAll: true).firstMatch(s);
      if (fn != null) {
        final body = shellStatements(fn.group(2)!);
        String? param, path;
        // A local that names the output file (`f=$V/${n}_$T.txt`) is substituted where the redirect uses it.
        final locals = <String, String>{};
        for (var j = 0; j < body.length; j++) {
          final p = RegExp(r'^([A-Za-z_]\w*)=\$1$').firstMatch(body[j]);
          if (p != null) {
            param = p.group(1);
            continue;
          }
          final local = RegExp(r'^([A-Za-z_]\w*)=(\S+)$').firstMatch(body[j]);
          if (local != null && !local.group(2)!.contains(r'$(') && !local.group(2)!.contains('`')) locals[local.group(1)!] = _unquote(local.group(2)!);
          final r = RegExp(r'^"\$@"\s*>\s*(\S+)\s+2>&1$').firstMatch(body[j]);
          if (r != null && j + 1 < body.length) {
            final e = _exitEcho.firstMatch(body[j + 1]);
            if (e != null && e.group(1) == r.group(1)) {
              final target = r.group(1)!;
              final named = RegExp(r'^\$\{?([A-Za-z_]\w*)\}?$').firstMatch(target)?.group(1);
              path = named != null && locals.containsKey(named) ? locals[named] : target;
            }
          }
        }
        if (param != null && path != null) {
          scope.fns[fn.group(1)!] = _Fn(param, path);
        } else {
          out.unaccounted.add(_clip(s));
        }
        continue;
      }
      // A timestamp suffix (`T=$(date +%H%M%S)`) is unknown to the Bridge; the file it names is found by its name pattern and the
      // time the invocation ran (see [retainedStepChecks]).
      final stamp = RegExp(r'^([A-Za-z_]\w*)=\$\(date\s+\+[^)]*\)$').firstMatch(s);
      if (stamp != null) {
        scope.env[stamp.group(1)!] = '*';
        continue;
      }
      final assign = RegExp(r'^([A-Za-z_]\w*)=(\S*)$').firstMatch(s);
      if (assign != null) {
        scope.env[assign.group(1)!] = _expand(_unquote(assign.group(2)!), scope.env);
        continue;
      }
      // 2026-11-25: the forms a run used to name its own folder and its file list. `R=$(dirname $TMPDIR)` is the parent of a
      // known directory (the only command substitution interpreted); `F="a b c"` is a literal list (expanded inside double
      // quotes, never a command substitution); `export A=1 B=two` assigns plain values. Anything else stays unaccounted.
      final dirname = RegExp(r'^([A-Za-z_]\w*)="?\$\(dirname\s+("?\$\{?[A-Za-z_]\w*\}?"?|[^\s$`()]+)\)"?$').firstMatch(s);
      if (dirname != null) {
        final of = _expand(_unquote(dirname.group(2)!), scope.env).replaceFirst(RegExp(r'/+$'), '');
        scope.env[dirname.group(1)!] = of.contains('/') ? (of.lastIndexOf('/') == 0 ? '/' : of.substring(0, of.lastIndexOf('/'))) : '.';
        continue;
      }
      final quoted = RegExp(r'''^([A-Za-z_]\w*)=("[^"`\\]*"|'[^']*')$''').firstMatch(s);
      if (quoted != null) {
        final v = quoted.group(2)!;
        scope.env[quoted.group(1)!] = v.startsWith("'") ? _unquote(v) : _expand(_unquote(v), scope.env);
        continue;
      }
      final exported = RegExp(r'^export\s+(.+)$').firstMatch(s);
      if (exported != null) {
        final words = exported.group(1)!.trim().split(RegExp(r'\s+'));
        final pairs = [for (final w in words) RegExp(r'^([A-Za-z_]\w*)=([^\s"$`()]*)$').firstMatch(w)];
        if (pairs.every((p) => p != null)) {
          for (final p in pairs) {
            scope.env[p!.group(1)!] = _unquote(p.group(2)!);
          }
          continue;
        }
      }
      final cd = RegExp(r'^cd\s+(\S+)$').firstMatch(s);
      if (cd != null) {
        final target = _expand(_unquote(cd.group(1)!), scope.env);
        scope.cwd = target.startsWith('/') ? target : _normalize(scope.cwd, target);
        continue;
      }
      final words = s.split(RegExp(r'\s+'));
      final wrapper = scope.fns[words.first];
      if (wrapper != null && words.length >= 3) {
        final name = words[1];
        final env = {...scope.env, wrapper.param: name};
        final file = _expand(wrapper.path, env);
        out.steps.add(RetainedStep(name, _resolve(scope.cwd, file), _withEnv(words.skip(2).join(' '), scope.env), cwd: scope.cwd));
        continue;
      }
      // A call of a wrapper script file this run wrote (see [parseWrapperScript]): `<script> <label> <command...>`.
      final readScript = scope.readScript;
      if (readScript != null && words.length >= 3 && words.first.contains('/') && !s.contains('>') && !s.contains('|')) {
        final path = _resolve(scope.cwd, _expand(_unquote(words.first), scope.env));
        final content = readScript(path);
        final script = content == null ? null : parseWrapperScript(content, scriptDir: path.contains('/') ? path.substring(0, path.lastIndexOf('/')) : '.');
        if (script != null) {
          final label = _unquote(words[1]);
          if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(label)) throw StateError('the wrapper label is not a plain name');
          final names = {...script.env, script.param: label};
          final at = script.cwd ?? scope.cwd;
          out.steps.add(RetainedStep(
            label,
            _resolve(at, _expand(script.out, names)),
            _withEnv(words.skip(2).join(' '), scope.env),
            exitFile: _resolve(at, _expand(script.exit, names)),
            cwd: at,
            header: script.header,
          ));
          continue;
        }
      }
      final redirect = RegExp(r'^(.*?)\s*>\s*(\S+)\s+2>&1$').firstMatch(s);
      // The exit status in its own file: `echo $? > OUT.exit` straight after the redirected validator. The status file must
      // be a different file than the output; the Bridge reads both and accepts only a bare integer.
      final sibling = redirect != null && i + 1 < statements.length ? _exitSibling.firstMatch(statements[i + 1].trim()) : null;
      if (redirect != null && sibling != null && sibling.group(1) != redirect.group(2)) {
        final file = _resolve(scope.cwd, _expand(_unquote(redirect.group(2)!), scope.env));
        final exitFile = _resolve(scope.cwd, _expand(_unquote(sibling.group(1)!), scope.env));
        out.steps.add(RetainedStep(file.split('/').last.replaceAll(RegExp(r'\.[A-Za-z]+$'), ''), file, _withEnv(redirect.group(1)!.trim(), scope.env), exitFile: exitFile, cwd: scope.cwd));
        i++;
        continue;
      }
      // stdout and stderr in two files, the status in a third: `cmd > OUT 2> ERR; echo "exit=$?" > OUT.exit`.
      final split = redirect == null ? RegExp(r'^(.*?)\s*>\s*(\S+)\s+2>\s*(\S+)$').firstMatch(s) : null;
      final splitSibling = split != null && i + 1 < statements.length ? _exitSibling.firstMatch(statements[i + 1].trim()) : null;
      if (split != null && splitSibling != null && {split.group(2), split.group(3), splitSibling.group(1)}.length == 3) {
        String at(String v) => _resolve(scope.cwd, _expand(_unquote(v), scope.env));
        final file = at(split.group(2)!);
        out.steps.add(RetainedStep(file.split('/').last.replaceAll(RegExp(r'\.[A-Za-z]+$'), ''), file, _withEnv(split.group(1)!.trim(), scope.env), exitFile: at(splitSibling.group(1)!), errFile: at(split.group(3)!), cwd: scope.cwd));
        i++;
        continue;
      }
      if (redirect != null && i + 1 < statements.length) {
        final e = _exitEcho.firstMatch(statements[i + 1].trim());
        if (e != null && e.group(1) == redirect.group(2)) {
          final file = _resolve(scope.cwd, _expand(_unquote(redirect.group(2)!), scope.env));
          final inner = redirect.group(1)!.trim();
          out.steps.add(RetainedStep(file.split('/').last.replaceAll(RegExp(r'\.[A-Za-z]+$'), ''), file, _withEnv(inner, scope.env), cwd: scope.cwd));
          i++;
          continue;
        }
      }
      if (_ignorable.hasMatch(s)) continue;
      out.unaccounted.add(_clip(s));
    } on StateError catch (error) {
      out.unaccounted.add('${_clip(s)} (${error.message})');
    }
  }
}

String _resolve(String cwd, String file) {
  if (file.startsWith('/')) return file;
  return _normalize(cwd, file);
}

String _clip(String s) => s.length > 120 ? '${s.substring(0, 120)}…' : s;

/// Plain relative project path only.
String? _relativeTo(String root, String file) {
  if (file.startsWith('/')) {
    final prefix = root.endsWith('/') ? root : '$root/';
    if (!file.startsWith(prefix)) return null;
    return file.substring(prefix.length);
  }
  return file;
}

final _stepCache = <String, ({String stamp, List<Map<String, Object?>> checks, Map<int, List<String>> unaccounted, List<String> files})>{};

/// One check per retained validator output of a finished execution, in event order, plus for each Bash event the
/// statements the Bridge could not account for. Failed steps carry a `resolution` when a later step with the same
/// command passed; every other failure stays outstanding for ordinary resolution or an audited explanation.
({List<Map<String, Object?>> checks, Map<int, List<String>> unaccounted}) retainedStepChecks(Execution e, String root) {
  if (isActive(e.state) || !isFinishedWork(e) || e.finishedAt == null) return (checks: const [], unaccounted: const {});
  String stampOf(List<String> files) {
    final parts = <Object?>[e.id, e.finishedAt!.toIso8601String()];
    // Snapshots the Bridge took are inputs too: a changed or added one must not be hidden by the cache.
    final snapshots = [for (final v in capturedVersions(e)) '${e.dir}/${v['snapshot']}', '${capturedOutputsDir(e)}/index.json'];
    for (final path in [e.stdoutPath, ...files, ...snapshots]) {
      try {
        final s = File(path).statSync();
        parts.add([path, s.size, s.modified.microsecondsSinceEpoch]);
      } catch (_) {
        parts.add([path, 'missing']);
      }
    }
    return canonicalSha256(parts);
  }

  List<Map<String, Object?>> copy(List<Map<String, Object?>> v) => (jsonDecode(jsonEncode(v)) as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
  final cached = _stepCache[e.id];
  if (cached != null && stampOf(cached.files) == cached.stamp) return (checks: copy(cached.checks), unaccounted: cached.unaccounted);

  final commands = <String, String>{};
  var lineIndex = 0;
  for (final line in File(e.stdoutPath).readAsLinesSync()) {
    lineIndex++;
    try {
      final raw = jsonDecode(line);
      if (raw is Map && raw['event'] == 'step_update') {
        final step = raw['step_update'];
        if (step is Map && step['step_type'] == 'tool') {
          final info = step['tool_info'] is Map ? step['tool_info'] as Map : const {};
          final params = info['parameters'] is Map ? info['parameters'] as Map : const {};
          final cmd = params['CommandLine'] ?? params['command'];
          if (cmd is String) {
            final idx = step['step_index'] is int ? step['step_index'] as int : lineIndex;
            commands['agy_step_$idx'] = cmd;
          }
        }
        continue;
      }
      for (final item in ((raw['message'] as Map?)?['content'] as List? ?? const []).whereType<Map>()) {
        if (item['type'] == 'tool_use' && item['name'] == 'Bash' && (item['input'] as Map?)?['command'] is String) {
          commands['${item['id']}'] = (item['input'] as Map)['command'] as String;
        }
      }
    } catch (_) {}
  }
  final ix = ReviewEventIndex(e, root, const [])..catchUp();
  // A retained file is read inside the project, or inside this execution's own folder (its scratch TMPDIR included; the
  // scratch folder is deleted when the run ends, so its files are read from the Bridge's own snapshots).
  // The key is the normalized path (2026-11-26): `$TMPDIR/../m245/build.log` names a file inside this execution's own
  // folder, and `..` is resolved here rather than handed to the strict reader. A path that leaves the project and the
  // execution's folder has no key, so its step is recorded as unread instead of failing every view of the execution.
  String? keyOf(String file) {
    final String normalized;
    try {
      normalized = _normalize(file.startsWith('/') ? '/' : '', file);
    } on StateError {
      return null;
    }
    return _relativeTo(root, normalized) ?? (_insideDir(e.dir, normalized) ? normalized : null);
  }

  String pathOf(String key) => key.startsWith('/') ? resolveInside(e.dir, key.substring(e.dir.length + 1)) : resolveInside(root, key);
  final env = retainedScratchEnv(e);
  final files = <String>{};
  final unaccounted = <int, List<String>>{};
  final parsed = <(ReviewEvent, RetainedParse)>[];
  final writers = <String, List<DateTime>>{};
  for (final event in ix.events) {
    final command = commands[event.toolUseId];
    final at = DateTime.tryParse('${event.ts}');
    if (event.tool != 'Bash' || command == null || at == null) continue;
    final callsScript = RegExp(r'^\s*\S*/\S+\s+[A-Za-z0-9_.-]+\s+\S', multiLine: true).hasMatch(command);
    if (!command.contains('>') && !callsScript) continue;
    // A wrapper script is read only inside this execution's own folder or the project, never through a link, and only
    // when it was last written before this invocation began: its content now is the content that ran.
    String? readScript(String path) {
      final file = path.startsWith('/') ? path : '${root.replaceFirst(RegExp(r'/+$'), '')}/$path';
      if (!_insideDir(e.dir, file) && !_insideDir(root, file)) return null;
      try {
        if (FileSystemEntity.isLinkSync(file) || !File(file).existsSync()) return null;
        if (!File(file).lastModifiedSync().isBefore(at)) return null;
        return File(file).readAsStringSync();
      } on FileSystemException {
        return null;
      }
    }

    final parse = parseRetainedSteps(command, env: env, readScript: readScript);
    if (parse.steps.isEmpty) continue;
    parsed.add((event, parse));
    for (final step in parse.steps) {
      final target = keyOf(step.file) ?? step.file;
      if (!target.contains('*')) (writers[target] ??= []).add(at);
      for (final other in [step.exitFile, step.errFile]) {
        final key = other == null ? null : keyOf(other);
        if (key != null) (writers[key] ??= []).add(at);
      }
    }
  }

  final out = <Map<String, Object?>>[];
  for (final (event, parse) in parsed) {
    final began = DateTime.parse(event.ts!);
    if (!parse.complete) unaccounted[event.seq] = parse.unaccounted;
    var index = 0;
    for (final step in parse.steps) {
      index++;
      var relative = keyOf(step.file);
      final kindName = validationKind(step.command);
      final kind = kindName == 'test' ? 'test' : kindName == 'build' ? 'build' : 'validate';
      final check = <String, Object?>{
        'seq': event.seq,
        'result_seq': event.resultSeq,
        'step': step.name,
        'step_index': index,
        'derived_from': event.id,
        'kind': kind,
        'command': step.command,
        'ts': event.ts,
        'status': 'unknown',
        'exit_code': null,
        'provenance': 'Complete validator output read from the retained file ${relative ?? step.file} by the Bridge; the tool result held only a clipped fragment',
        'retained_file': relative ?? step.file,
      };
      out.add(check);
      if (relative != null && relative.contains('*')) {
        final found = _timestampedFile(root, relative, began, event.durMs);
        if (found.file == null) {
          check['basis'] = found.why;
          continue;
        }
        relative = found.file;
        check
          ..['retained_file'] = relative
          ..['resolved_from_pattern'] = step.file;
      }
      if (relative == null) {
        check['basis'] = 'The step\'s output path is outside what the Bridge reads (the project and this execution\'s own folder).';
        continue;
      }
      try {
        final path = pathOf(relative);
        files.add(path);
        final file = File(path);
        List<int>? snapshotBytes;
        DateTime? snapshotModified;
        // Removed with the run's scratch folder: only the Bridge's own snapshot of this invocation's version stands in.
        var fromScratchSnapshot = false;
        if (!file.existsSync() && relative.startsWith('/')) {
          final saved = snapshotBetween(e, relative, began.subtract(const Duration(seconds: 2)), null);
          if (saved == null) {
            check['basis'] = 'The retained file $relative is gone with the run\'s scratch folder and the Bridge took no snapshot of it.';
            continue;
          }
          snapshotBytes = File('${saved['path']}').readAsBytesSync();
          snapshotModified = DateTime.parse('${saved['mtime']}');
          check['recovered_from_snapshot'] = saved['snapshot'];
          fromScratchSnapshot = true;
        }
        final modified = snapshotModified ?? file.lastModifiedSync();
        final later = [for (final w in writers[relative] ?? const <DateTime>[]) if (w.isAfter(began)) w].fold<DateTime?>(null, (a, b) => a == null || b.isBefore(a) ? b : a);
        final writerCount = (writers[relative] ?? const <DateTime>[]).length;
        if (writerCount > 1) check['collision'] = {'file': relative, 'invocations': writerCount, 'note': 'More than one invocation inside the execution redirected its output to this file.'};
        // A later step of the same command writing the same file shares this step's timestamp, so the event-time
        // comparison above cannot see it; the final content then belongs to that later step.
        final sameEventLater = parse.steps.skip(index).any((x) => keyOf(x.file) == relative);
        if (!fromScratchSnapshot && (later != null && !modified.isBefore(later) || sameEventLater) && !modified.isBefore(began.subtract(const Duration(seconds: 2)))) {
          check['overwritten_at'] = modified.toUtc().toIso8601String();
          // Only a copy the Bridge itself took while the execution ran can stand in for the lost file. A same-event
          // overwrite is bounded by the surviving file's own modification time: a copy of that final version is not
          // this step's output.
          final saved = snapshotBetween(e, relative, began.subtract(const Duration(seconds: 2)), sameEventLater ? modified : later);
          if (saved == null) {
            check['output_unavailable'] = true;
            check['basis'] = 'The retained file $relative was overwritten by a later invocation inside the execution, so this invocation\'s own output no longer exists. It stays unknown in the raw history; the Bridge took no snapshot of it.';
            continue;
          }
          snapshotBytes = File('${saved['path']}').readAsBytesSync();
          snapshotModified = DateTime.parse('${saved['mtime']}');
          check['recovered_from_snapshot'] = saved['snapshot'];
        }
        if (snapshotBytes == null && (modified.isBefore(began.subtract(const Duration(seconds: 2))) || modified.isAfter(e.finishedAt!))) {
          check['basis'] = 'The retained file $relative was not written by this invocation inside the execution (modified ${modified.toUtc().toIso8601String()}). Re-run the validator in a form that retains its output and call reconcile_execution_evidence.';
          continue;
        }
        final bytes = snapshotBytes ?? file.readAsBytesSync();
        var content = utf8.decode(bytes, allowMalformed: true);
        // The wrapper's own first line (`$ <its arguments>`) is its record of the command it ran, not validator output.
        var stepCommand = step.command;
        if (step.header && content.startsWith(r'$ ')) {
          final end = content.indexOf('\n');
          final recorded = (end < 0 ? content.substring(2) : content.substring(2, end)).trim();
          content = end < 0 ? '' : content.substring(end + 1);
          check['recorded_command'] = recorded;
          // A call whose arguments the Bridge could not expand ($VAR left in place) is judged by what the wrapper recorded.
          if (stepCommand.contains(r'$') && recorded.isNotEmpty) stepCommand = recorded;
        }
        final int code;
        final String text;
        if (step.exitFile != null) {
          // The status lives in its own file. It must be inside the project, written by this invocation inside the execution,
          // and hold only an integer; anything else proves nothing about whether the validator finished.
          final exitRel = keyOf(step.exitFile!);
          if (exitRel == null) {
            check['basis'] = 'The exit-status file is outside the project and the execution\'s own folder, which the Bridge does not read.';
            continue;
          }
          final exitRead = _readKey(e, exitRel, pathOf(exitRel), began);
          files.add(pathOf(exitRel));
          if (exitRead == null) {
            check['basis'] = 'The exit-status file $exitRel is missing, so the validator may not have finished.';
            continue;
          }
          final exitModified = exitRead.modified;
          // The status file belongs to this invocation only when no LATER invocation (or later step of this command) wrote it
          // too (2026-11-25: the last of several runs of the same wrapper label owns its `<label>.exit`, as it owns `<label>.out`).
          final laterExitWriter = (writers[exitRel] ?? const <DateTime>[]).any((w) => w.isAfter(began)) ||
              parse.steps.skip(index).any((x) => x.exitFile != null && keyOf(x.exitFile!) == exitRel);
          if ((snapshotBytes != null && !fromScratchSnapshot) || exitModified.isBefore(began.subtract(const Duration(seconds: 2))) || exitModified.isAfter(e.finishedAt!) || laterExitWriter) {
            check['basis'] = 'The exit-status file $exitRel was not written once by this invocation inside the execution, so the validator\'s own status cannot be verified. Re-run the validator and call reconcile_execution_evidence.';
            continue;
          }
          final parsed = exitStatusValue(exitRead.text);
          if (parsed == null) {
            check['basis'] = 'The exit-status file $exitRel does not hold a single exit status, so the validator may not have finished.';
            continue;
          }
          code = parsed;
          var full = content;
          if (step.errFile != null) {
            // The validator's stderr went to its own file: it is part of the complete output, and must exist.
            final errRel = keyOf(step.errFile!);
            final errRead = errRel == null ? null : _readKey(e, errRel, pathOf(errRel), began);
            if (errRead == null || (writers[errRel]?.length ?? 0) > 1) {
              check['basis'] = 'The validator\'s separate error-output file is missing or was written more than once, so its complete output is not retained.';
              continue;
            }
            files.add(pathOf(errRel!));
            full = '$content\n${errRead.text}';
            check['retained_err_file'] = errRel;
          }
          text = full;
          check['retained_exit_file'] = exitRel;
        } else {
          final exit = exitStatusLine.firstMatch(content);
          if (exit == null) {
            check['basis'] = 'The retained file $relative has no exit-status line, so the validator may not have finished. Re-run it and call reconcile_execution_evidence.';
            continue;
          }
          code = int.parse(exit.group(1)!);
          text = content.substring(0, exit.start);
        }
        final stepCwd = step.cwd.isEmpty ? '.' : shellCwdAfter('cd ${step.cwd}', '.', projectRoot: root);
        final outcome = validationOutcome(kindName ?? 'validate', stepCommand, text, isError: code != 0, startCwd: stepCwd, projectRoot: root);
        // Exit 0 is not a pass by itself: in a pipeline the echoed status belongs to its last stage, and an output that
        // neither shows a pass nor a failure proves nothing. Only an explicit pass counts; failures are never hidden.
        // The wrong tool for the project (`dart test` in a Flutter package) ran no test: a command error with the working
        // equivalent, never a failed check of the work.
        final wrong = outcome.wrongCommand;
        final status = wrong != null ? 'command_error' : code != 0 || outcome.status == 'failed' ? 'failed' : outcome.status == 'passed' ? 'passed' : 'unknown';
        check
          ..['exit_code'] = code
          ..['status'] = status
          ..['retained_sha256'] = sha256.convert(bytes).toString()
          ..['retained_modified_at'] = (snapshotModified ?? modified).toUtc().toIso8601String()
          ..addAll({'wrong_command': ?wrong})
          ..['basis'] = wrong != null
              ? 'The command exited $code. ${wrong['reason']} Working equivalent: ${wrong['equivalent']}'
              : code == 0 && outcome.status == 'passed'
              ? 'The validator exited 0 and its retained output agrees (${outcome.basis}).'
              : code == 0 && outcome.status == 'failed'
              ? 'The validator exited 0 but its own output reports a failure (${outcome.basis}).'
              : code == 0
              ? 'The retained exit status is 0 but the output does not show a pass (${outcome.basis}); the Bridge does not treat exit 0 as proof, because in a pipeline the echoed status belongs to its last stage. Re-run the validator without a pipeline and call reconcile_execution_evidence.'
              : 'The validator exited $code; its retained output is its own statement that it did not succeed.'
          ..addAll({
            'passed': outcome.passed,
            'failed': outcome.failed,
            'issues': outcome.issues,
            // What the validator covered, so a later verified pass can be matched to an earlier failure by scope.
            'scope': outcome.scope,
            // A clean analyzer line beside a non-zero status contradicts itself; neither is trusted over the other.
            'analyzer': code != 0 && outcome.analyzer?['status'] == 'passed' ? null : outcome.analyzer,
          }..removeWhere((_, v) => v == null));
      } on FileSystemException catch (error) {
        check['basis'] = 'The retained file $relative is missing or unreadable (${error.message}). Re-run the validator in a form that retains its output and call reconcile_execution_evidence.';
      } on ArgumentError {
        check['basis'] = 'The retained path escapes the project and is never read.';
      } on PathDeniedException catch (error) {
        // The strict reader refused it (a link that leaves the project, a credentials file): recorded, never read.
        check['basis'] = 'The step\'s output path is outside what the Bridge reads ($error).';
      }
    }
  }

  // A failed step is resolved only by a later step of the same command that passed.
  String commandKey(Map<String, Object?> c) => '${c['kind']}|${'${c['command']}'.replaceAll(RegExp(r'\s+'), ' ').trim()}';
  for (var i = 0; i < out.length; i++) {
    final c = out[i];
    final lost = c['status'] == 'unknown' && c['overwritten_at'] != null;
    if (c['status'] != 'failed' && !lost) continue;
    for (var j = i + 1; j < out.length; j++) {
      final p = out[j];
      if (p['status'] == 'passed' && commandKey(p) == commandKey(c)) {
        c['resolution'] = {
          'event_id': p['derived_from'],
          'step': p['step'],
          'classification': 'corrected_and_verified',
          'basis': lost ? 'This invocation\'s output was overwritten; a later invocation wrote the same retained file ${p['retained_file']} and the Bridge read it as passed.' : 'A later run of the identical command passed; its complete retained output ${p['retained_file']} was read by the Bridge.',
          'family': c['kind'],
          'supersedes': c['derived_from'],
        };
        break;
      }
    }
  }
  final list = files.toList();
  _stepCache[e.id] = (stamp: stampOf(list), checks: copy(out), unaccounted: unaccounted, files: list);
  return (checks: out, unaccounted: unaccounted);
}

/// Whether [file] (absolute) lies strictly inside [dir], by its normalized path.
bool _insideDir(String dir, String file) {
  if (!file.startsWith('/')) return false;
  try {
    final normalized = _normalize('/', file);
    final base = dir.endsWith('/') ? dir.substring(0, dir.length - 1) : dir;
    return normalized.startsWith('$base/');
  } on StateError {
    return false;
  }
}

/// The exit status a status file holds: a bare integer, or one labelled line (`exit=0`, `rc 1`); null for anything else.
int? exitStatusValue(String text) {
  final t = text.trim();
  return int.tryParse(t) ?? (RegExp(r'^' + exitStatusLabel + r'[ =](-?\d+)$', caseSensitive: false).firstMatch(t) == null ? null : int.parse(RegExp(r'(-?\d+)$').firstMatch(t)![1]!));
}

/// The content and modification time of retained file [key]: the file itself, or, when it is gone with the run's scratch
/// folder, the Bridge's own snapshot of the version written after [began]. Null when neither exists.
({String text, DateTime modified})? _readKey(Execution e, String key, String path, DateTime began) {
  final f = File(path);
  if (f.existsSync()) return (text: utf8.decode(f.readAsBytesSync(), allowMalformed: true), modified: f.lastModifiedSync());
  if (!key.startsWith('/')) return null;
  final saved = snapshotBetween(e, key, began.subtract(const Duration(seconds: 2)), null);
  if (saved == null) return null;
  return (text: utf8.decode(File('${saved['path']}').readAsBytesSync(), allowMalformed: true), modified: DateTime.parse('${saved['mtime']}'));
}

/// The one file a `name_*.ext` pattern (a timestamp suffix the Bridge cannot know) names for an invocation: a file in that
/// directory with the pattern's name, written between the moment the invocation began and the moment it ended. Zero or
/// several candidates prove nothing, so the step stays unknown and says why.
({String? file, String why}) _timestampedFile(String root, String pattern, DateTime began, int? durationMs) {
  final slash = pattern.lastIndexOf('/');
  final dir = slash < 0 ? '.' : pattern.substring(0, slash);
  final name = pattern.substring(slash + 1);
  if (dir.contains('*') || '*'.allMatches(name).length != 1) return (file: null, why: 'The retained path has a timestamp pattern the Bridge does not resolve ($pattern).');
  final match = RegExp('^${RegExp.escape(name).replaceFirst(r'\*', '[A-Za-z0-9_-]+')}\$');
  final from = began.subtract(const Duration(seconds: 2)), until = began.add(Duration(milliseconds: (durationMs ?? 0) + 2000));
  try {
    final directory = Directory(resolveInside(root, dir == '.' ? '.' : dir));
    final hits = <String>[
      for (final entity in directory.listSync(followLinks: false))
        if (entity is File && match.hasMatch(entity.uri.pathSegments.last) && !entity.lastModifiedSync().isBefore(from) && !entity.lastModifiedSync().isAfter(until)) entity.uri.pathSegments.last,
    ];
    if (hits.length == 1) return (file: dir == '.' ? hits.single : '$dir/${hits.single}', why: '');
    return (file: null, why: hits.isEmpty ? 'No file matching $pattern was written while this invocation ran, so its output is not retained.' : 'Several files match $pattern within this invocation (${hits.length}); the Bridge cannot tell which one it wrote.');
  } on FileSystemException {
    return (file: null, why: 'The directory of $pattern is missing or unreadable.');
  } on ArgumentError {
    return (file: null, why: 'The retained path escapes the project and is never read.');
  }
}

/// [command] with the shell variables the invocation had in scope substituted, so the validator's arguments name what actually ran.
/// A reference that cannot be resolved without guessing (unset, command substitution) leaves the command exactly as written.
String _withEnv(String command, Map<String, String> env) {
  try {
    return _expand(command, env);
  } on StateError {
    return command;
  }
}
