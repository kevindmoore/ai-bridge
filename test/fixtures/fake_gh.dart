#!/usr/bin/env dart
// Stand-in for `gh api` used by the completion-event tests.
//
// Usage: fake_gh.dart <state.json> api [-X METHOD] [--paginate] PATH [-f k=v ...]
//
// The state file holds the fake repository (refs, files, pulls, comments),
// a call log, and failure injection: "fail_next" makes that many calls fail
// with HTTP 502 (transient); "fail_perm" makes calls fail with HTTP 404.
import 'dart:convert';
import 'dart:io';

late final File stateFile;
late final Map<String, dynamic> st;

void save() => stateFile.writeAsStringSync(jsonEncode(st));

Never fail(int code, String msg) {
  save();
  stderr.writeln('gh: $msg (HTTP $code)');
  exit(1);
}

void main(List<String> argv) {
  stateFile = File(argv[0]);
  st = (jsonDecode(stateFile.readAsStringSync()) as Map).cast<String, dynamic>();
  var args = argv.sublist(1);
  if (args.first != 'api') fail(400, 'only "gh api" is faked');
  args = args.sublist(1);

  var method = 'GET';
  final fields = <String, String>{};
  String? path;
  for (var i = 0; i < args.length;) {
    final a = args[i];
    if (a == '-X') {
      method = args[i + 1];
      i += 2;
    } else if (a == '--paginate') {
      i += 1;
    } else if (a == '-f') {
      final kv = args[i + 1];
      final eq = kv.indexOf('=');
      fields[kv.substring(0, eq)] = kv.substring(eq + 1);
      i += 2;
    } else {
      path = a;
      i += 1;
    }
  }

  ((st['calls'] ??= <dynamic>[]) as List).add([method, path]);
  if (((st['fail_next'] ?? 0) as int) > 0) {
    st['fail_next'] = (st['fail_next'] as int) - 1;
    fail(502, 'Bad Gateway');
  }
  if (st['fail_perm'] == true) fail(404, 'Not Found');

  final u = Uri.parse(path!);
  final parts = u.path.split('/');
  final q = u.queryParameters;
  final repo = st['repo'] as String;
  if (parts.length < 3 || parts.sublist(0, 3).join('/') != 'repos/$repo') fail(404, 'Not Found');
  final rest = parts.sublist(3);
  final refs = st['refs'] as Map;
  final files = st['files'] as Map;
  final pulls = st['pulls'] as List;
  final comments = st['comments'] as List;
  bool startsWith(List<String> prefix) =>
      rest.length >= prefix.length && Iterable.generate(prefix.length).every((i) => rest[i] == prefix[i]);
  bool equals(List<String> other) => rest.length == other.length && startsWith(other);

  Object? out;
  if (rest.isEmpty && method == 'GET') {
    out = {
      'private': st['private'] ?? true,
      'permissions': {'push': st['push'] ?? true},
      'default_branch': 'main',
    };
  } else if (startsWith(['git', 'ref'])) {
    final branch = rest.length > 3 ? rest.sublist(3).join('/') : '';
    if (!refs.containsKey(branch)) fail(404, 'Not Found');
    out = {
      'object': {'sha': refs[branch]},
    };
  } else if (equals(['git', 'refs']) && method == 'POST') {
    final branch = fields['ref']!.replaceAll('refs/heads/', '');
    if (refs.containsKey(branch)) fail(422, 'Reference already exists');
    refs[branch] = fields['sha'];
    out = {'ref': fields['ref']};
  } else if (startsWith(['contents'])) {
    final fpath = rest.sublist(1).join('/');
    if (method == 'GET') {
      final key = '${q['ref'] ?? 'main'}:$fpath';
      if (!files.containsKey(key)) fail(404, 'Not Found');
      out = {'path': fpath};
    } else {
      final key = '${fields['branch']}:$fpath';
      if (files.containsKey(key)) fail(422, '"sha" wasn\'t supplied');
      files[key] = fields['content'];
      out = {
        'content': {'path': fpath},
      };
    }
  } else if (equals(['pulls']) && method == 'GET') {
    final head = (q['head'] ?? '').split(':').last;
    out = pulls.where((p) => (p as Map)['head']['ref'] == head).toList();
  } else if (equals(['pulls']) && method == 'POST') {
    final n = pulls.length + 1;
    final pr = {
      'number': n,
      'html_url': 'https://github.com/$repo/pull/$n',
      'head': {'ref': fields['head']},
      'title': fields['title'],
      'body': fields['body'],
      'state': 'open',
    };
    pulls.add(pr);
    out = pr;
  } else if (startsWith(['pulls']) && rest.length == 2) {
    final number = int.parse(rest[1]);
    final pr = pulls.cast<Map>().where((p) => p['number'] == number).firstOrNull;
    if (pr == null) fail(404, 'Not Found');
    if (method == 'PATCH') pr['state'] = fields['state'];
    out = pr;
  } else if (startsWith(['issues']) && rest.length == 3 && rest[2] == 'comments') {
    final n = int.parse(rest[1]);
    if (method == 'GET') {
      out = comments.where((c) => (c as Map)['issue'] == n).toList();
    } else {
      final c = {
        'issue': n,
        'body': fields['body'],
        'html_url': 'https://github.com/$repo/pull/$n#c${comments.length + 1}',
      };
      comments.add(c);
      out = c;
    }
  } else {
    fail(404, 'Not Found');
  }

  save();
  stdout.writeln(jsonEncode(out));
}
