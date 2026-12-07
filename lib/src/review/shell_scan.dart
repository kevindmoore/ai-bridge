/// A small, conservative reading of a shell command line: which commands it runs, which files it may write, which files
/// it reads. It exists so the Bridge can state facts about a retained command without executing or guessing at it.
///
/// It is deliberately not a shell. Anything it does not understand (backticks, `eval`, process-substitution output,
/// unterminated quoting) sets [ShellScan.opaque], and every caller treats an opaque command as unprovable.
class ShellWord {
  ShellWord(this.text, {required this.singleQuoted, required this.subs});
  final String text;

  /// The word contains a single-quoted segment, so it is a literal (typically a jq program), not a path.
  final bool singleQuoted;

  /// Bodies of `$(...)` substitutions found in the word.
  final List<String> subs;
}

class ShellRedirect {
  ShellRedirect(this.op, this.target);
  final String op;
  final ShellWord target;
}

class ShellCommand {
  ShellCommand(this.name, this.args, this.redirects, {required this.inSubstitution});
  final String name;
  final List<ShellWord> args;
  final List<ShellRedirect> redirects;
  final bool inSubstitution;
}

const readOnlyCommands = {
  'shasum', 'sha256sum', 'cut', 'jq', 'cat', 'head', 'tail', 'echo', 'printf', 'wc', 'sort', 'uniq', 'tr', 'grep', 'diff', 'comm', 'ls', 'true', 'test', '[',
};

/// Commands that change files; every non-flag operand is treated as a possible write target.
const mutatingCommands = {'tee', 'mv', 'cp', 'ln', 'install', 'rm', 'rmdir', 'touch', 'mkdir', 'truncate', 'dd', 'chmod', 'chown', 'unlink', 'rsync'};

class ShellScan {
  ShellScan._(this.vars, this.commands, this.functions, this.opaque);
  final Map<String, String> vars;
  final List<ShellCommand> commands;
  final Set<String> functions;
  final bool opaque;

  /// Commands that are neither read-only tools, known mutators nor functions defined in the command itself.
  List<String> get unknown => [
    for (final c in commands)
      if (!readOnlyCommands.contains(c.name) && !mutatingCommands.contains(c.name) && !functions.contains(c.name)) c.name,
  ];

  String resolve(String text) {
    var out = text;
    for (var pass = 0; pass < 4; pass++) {
      final next = out.replaceAllMapped(RegExp(r'\$(?:\{(\w+)\}|(\w+))'), (m) => vars[m.group(1) ?? m.group(2)] ?? m.group(0)!);
      if (next == out) break;
      out = next;
    }
    return out;
  }

  /// Resolved paths a command writes: output redirections and the operands of mutating commands. A target that still
  /// contains an unresolved variable or substitution is returned as-is so a caller can refuse it.
  List<String> writes() {
    final out = <String>[];
    for (final c in commands) {
      for (final r in c.redirects) {
        if (r.op.contains('<')) continue;
        final t = r.target.text;
        if (t == '/dev/null' || t == '/dev/stderr' || t == '/dev/stdout') continue;
        out.add(r.target.singleQuoted ? t : resolve(t));
      }
      if (mutatingCommands.contains(c.name) || (c.name == 'sed' || c.name == 'perl') && c.args.any((a) => a.text.startsWith('-i'))) {
        for (final a in c.args) {
          if (!a.text.startsWith('-')) out.add(resolve(a.text));
        }
      }
    }
    return out;
  }

  /// Resolved file operands the command reads (hash tools, cat, jq input files and calls of its own helper functions).
  List<String> reads() {
    final out = <String>[];
    for (final c in commands) {
      final reader = const {'shasum', 'sha256sum', 'cat', 'head', 'tail', 'wc', 'grep', 'diff', 'comm', 'sort', 'uniq', 'cut'}.contains(c.name) || functions.contains(c.name);
      if (c.name == 'jq') {
        var skipProgram = true;
        for (var i = 0; i < c.args.length; i++) {
          final a = c.args[i].text;
          if (a == '--arg' || a == '--argjson' || a == '--slurpfile' || a == '--rawfile') {
            i += 2;
            continue;
          }
          if (a.startsWith('-')) continue;
          if (skipProgram) {
            skipProgram = false;
            continue;
          }
          out.add(resolve(a));
        }
      } else if (reader) {
        for (final a in c.args) {
          if (a.singleQuoted || a.text.startsWith('-') || RegExp(r'^\$\d').hasMatch(a.text) || a.text.isEmpty) continue;
          if (a.text == '256' && c.name == 'shasum') continue;
          out.add(resolve(a.text));
        }
      }
    }
    return out;
  }

  static ShellScan of(String command) {
    final vars = <String, String>{};
    final commands = <ShellCommand>[];
    final functions = <String>{};
    var opaque = false;

    void scan(String text, bool inSub) {
      final lex = _Lexer(text);
      final segments = lex.run();
      if (lex.opaque) opaque = true;
      for (final seg in segments) {
        final words = <ShellWord>[...seg.words];
        final redirects = [...seg.redirects];
        for (final w in [...words, for (final r in redirects) r.target]) {
          for (final s in w.subs) {
            scan(s, true);
          }
        }
        // Leading assignments, grouping tokens and function definitions.
        while (words.isNotEmpty) {
          final w = words.first;
          final assign = RegExp(r'^([A-Za-z_]\w*)=(.*)$', dotAll: true).firstMatch(w.text);
          if (assign != null && !w.singleQuoted) {
            vars[assign.group(1)!] = assign.group(2)!;
            words.removeAt(0);
          } else if (const {'{', '}', '(', ')', '!', 'then', 'do', 'done', 'fi', 'else'}.contains(w.text)) {
            words.removeAt(0);
          } else if (RegExp(r'^\w+\(\)$').hasMatch(w.text)) {
            functions.add(w.text.substring(0, w.text.length - 2));
            words.removeAt(0);
          } else {
            break;
          }
        }
        if (words.isEmpty) {
          if (redirects.isNotEmpty) commands.add(ShellCommand(':', const [], redirects, inSubstitution: inSub));
          continue;
        }
        final name = words.first.text;
        if (const {'eval', 'source', '.', 'exec'}.contains(name)) opaque = true;
        commands.add(ShellCommand(name, words.skip(1).toList(), redirects, inSubstitution: inSub));
      }
    }

    scan(command, false);
    return ShellScan._(vars, commands, functions, opaque);
  }
}

class _Segment {
  final words = <ShellWord>[];
  final redirects = <ShellRedirect>[];
}

class _Lexer {
  _Lexer(this.s);
  final String s;
  bool opaque = false;
  var i = 0;

  List<_Segment> run() {
    final segments = <_Segment>[];
    var seg = _Segment();
    String? pendingRedirect;
    final heredocs = <String>[];

    void endSeg() {
      segments.add(seg);
      seg = _Segment();
    }

    void addWord(ShellWord w) {
      if (pendingRedirect != null) {
        seg.redirects.add(ShellRedirect(pendingRedirect!, w));
        pendingRedirect = null;
      } else {
        seg.words.add(w);
      }
    }

    while (i < s.length) {
      final c = s[i];
      if (c == ' ' || c == '\t') {
        i++;
        continue;
      }
      if (c == r'\' && i + 1 < s.length && s[i + 1] == '\n') {
        i += 2; // line continuation: whitespace, never an empty word
        continue;
      }
      if (c == '\n') {
        i++;
        endSeg();
        if (heredocs.isNotEmpty) {
          for (final delim in heredocs) {
            _skipHeredoc(delim);
          }
          heredocs.clear();
        }
        continue;
      }
      if (c == '#') {
        while (i < s.length && s[i] != '\n') {
          i++;
        }
        continue;
      }
      if (c == ';' || c == '|' || (c == '&' && !_isRedirectAmp())) {
        i++;
        if ((c == '|' || c == '&') && i < s.length && s[i] == c) i++;
        endSeg();
        continue;
      }
      // Redirection: optional fd digits, then > >> >| >& &> < << <<<
      final redirect = _redirectAt();
      if (redirect != null) {
        i += redirect.length;
        if (redirect.contains('<<') && !redirect.contains('<<<')) {
          pendingRedirect = null;
          final delim = _readHeredocDelimiter();
          if (delim != null) heredocs.add(delim);
          continue;
        }
        if (redirect.endsWith('&') && i < s.length && RegExp(r'[0-9-]').hasMatch(s[i])) {
          // File-descriptor duplication (2>&1, >&-): not a file write.
          while (i < s.length && RegExp(r'[0-9-]').hasMatch(s[i])) {
            i++;
          }
          continue;
        }
        pendingRedirect = redirect;
        continue;
      }
      final w = _word();
      if (w != null) addWord(w);
    }
    if (pendingRedirect != null) opaque = true;
    endSeg();
    return segments;
  }

  bool _isRedirectAmp() => i + 1 < s.length && s[i + 1] == '>';

  String? _redirectAt() {
    var j = i;
    while (j < s.length && RegExp(r'[0-9]').hasMatch(s[j])) {
      j++;
    }
    final digits = s.substring(i, j);
    if (j >= s.length) return null;
    if (digits.isNotEmpty && s[j] != '>' && s[j] != '<') return null;
    if (s[j] == '&' && j + 1 < s.length && s[j + 1] == '>') return s.substring(i, j + 2);
    if (s[j] == '>') {
      var k = j + 1;
      if (k < s.length && (s[k] == '>' || s[k] == '|' || s[k] == '&')) k++;
      return s.substring(i, k);
    }
    if (s[j] == '<') {
      if (j + 1 < s.length && s[j + 1] == '(') return null; // process substitution, read as a word
      var k = j + 1;
      while (k < s.length && s[k] == '<' && k < j + 3) {
        k++;
      }
      if (k < s.length && s[k] == '-' && k - j == 2) k++;
      return s.substring(i, k);
    }
    return null;
  }

  String? _readHeredocDelimiter() {
    while (i < s.length && (s[i] == ' ' || s[i] == '\t')) {
      i++;
    }
    if (i < s.length && s[i] == '-') i++;
    while (i < s.length && (s[i] == ' ' || s[i] == '\t')) {
      i++;
    }
    final w = _word();
    return w?.text;
  }

  void _skipHeredoc(String delim) {
    while (i < s.length) {
      final end = s.indexOf('\n', i);
      final line = end == -1 ? s.substring(i) : s.substring(i, end);
      i = end == -1 ? s.length : end + 1;
      if (line.trim() == delim) return;
    }
  }

  ShellWord? _word() {
    final b = StringBuffer();
    final subs = <String>[];
    var single = false;
    var any = false;
    while (i < s.length) {
      final c = s[i];
      if (c == ' ' || c == '\t' || c == '\n' || c == ';' || c == '|' || c == '&') break;
      if (c == '>' || (c == '<' && !(i + 1 < s.length && s[i + 1] == '('))) break;
      any = true;
      if (c == "'") {
        final end = s.indexOf("'", i + 1);
        if (end == -1) {
          opaque = true;
          i = s.length;
          break;
        }
        single = true;
        b.write(s.substring(i + 1, end));
        i = end + 1;
      } else if (c == '"') {
        i++;
        while (i < s.length && s[i] != '"') {
          if (s[i] == r'\' && i + 1 < s.length) {
            b.write(s[i + 1]);
            i += 2;
          } else if (s[i] == r'$' && i + 1 < s.length && s[i + 1] == '(') {
            final body = _balanced();
            subs.add(body);
            b.write(r'$(sub)');
          } else if (s[i] == '`') {
            opaque = true;
            i++;
          } else {
            b.write(s[i]);
            i++;
          }
        }
        if (i >= s.length) opaque = true;
        i++;
      } else if (c == r'\') {
        if (i + 1 < s.length && s[i + 1] != '\n') b.write(s[i + 1]);
        i += 2;
      } else if (c == r'$' && i + 1 < s.length && s[i + 1] == '(') {
        final body = _balanced();
        subs.add(body);
        b.write(r'$(sub)');
      } else if (c == '<' && i + 1 < s.length && s[i + 1] == '(') {
        i++;
        final body = _balanced();
        subs.add(body);
        b.write('<(sub)');
      } else if (c == '`') {
        opaque = true;
        i++;
      } else {
        b.write(c);
        i++;
      }
    }
    if (!any) {
      if (i < s.length) i++; // never stall on a stray character
      return null;
    }
    return ShellWord(b.toString(), singleQuoted: single, subs: subs);
  }

  /// At `$(`: returns the balanced body and advances past the closing parenthesis.
  String _balanced() {
    i += 2;
    final start = i;
    var depth = 1;
    while (i < s.length) {
      final c = s[i];
      if (c == "'") {
        final end = s.indexOf("'", i + 1);
        i = end == -1 ? s.length : end + 1;
        continue;
      }
      if (c == '"') {
        i++;
        while (i < s.length && s[i] != '"') {
          i += s[i] == r'\' ? 2 : 1;
        }
        i++;
        continue;
      }
      if (c == r'\') {
        i += 2;
        continue;
      }
      if (c == '(') depth++;
      if (c == ')') {
        depth--;
        if (depth == 0) {
          final body = s.substring(start, i);
          i++;
          return body;
        }
      }
      i++;
    }
    opaque = true;
    return s.substring(start);
  }
}
