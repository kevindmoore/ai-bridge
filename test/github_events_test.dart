import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Completion events on an isolated demo project, published through a fake
/// GitHub (`gh api` stand-in): created only after evidence is finalized,
/// sanitized, idempotent across retries and restarts, and fetched by
/// ChatGPT through get_completion_event.
void main() {
  late Harness h;
  late String ghState;

  Map<String, Object?> gh() =>
      (jsonDecode(File(ghState).readAsStringSync()) as Map)
          .cast<String, Object?>();
  void setGh(Map<String, Object?> changes) =>
      File(ghState).writeAsStringSync(jsonEncode({...gh(), ...changes}));
  List pulls() => gh()['pulls'] as List;

  GithubSettings settings({String mode = 'pr_opened', int? pr}) {
    final wrapper = File('${h.tp.root.path}/gh')
      ..writeAsStringSync(
        '#!/bin/bash\nexec dart ${Directory.current.path}/test/fixtures/fake_gh.dart $ghState "\$@"\n',
      );
    Process.runSync('chmod', ['+x', wrapper.path]);
    return GithubSettings(
      repo: 'acme/bridge-events',
      mode: mode,
      prNumber: pr,
      gh: wrapper.path,
    );
  }

  Future<void> withGithub({String mode = 'pr_opened', int? pr}) async {
    await h.shutdown();
    h.github = settings(mode: mode, pr: pr);
    await h.boot();
  }

  Future<Map<String, Object?>> event(Execution e) async {
    for (var i = 0; i < 200; i++) {
      final ev = h.events.read(eventIdFor(e.id));
      if (ev != null && ev['state'] != 'pending') return ev;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    return h.events.read(eventIdFor(e.id)) ?? {};
  }

  Future<Execution> run(String prompt) async {
    final e = await h.run(prompt);
    await h.completion(e);
    return e;
  }

  setUp(() async {
    h = await Harness.create();
    ghState = '${h.tp.root.path}/gh_state.json';
    File(ghState).writeAsStringSync(
      jsonEncode({
        'repo': 'acme/bridge-events',
        'refs': {'main': 'base000'},
        'files': {},
        'pulls': [],
        'comments': [],
      }),
    );
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  test(
    'disabled by default: events exist locally, nothing leaves the Mac',
    () async {
      expect(GithubSettings.fromJson(null), isNull);
      expect(
        GithubSettings.fromJson({'repo': 'acme/x'}),
        isNull,
        reason: 'enabled must be true',
      );
      final e = await run('Local only. MODE=edit please do it.');
      final ev = await event(e);
      expect(ev['state'], 'published');
      expect((ev['published'] as Map)['channel'], contains('local'));
      expect(gh()['calls'], isNull);
    },
  );

  test('published once, after finalization, with a sanitized payload', () async {
    await withGithub();
    final e = await run(
      'Secret-ish text sk-ant-abcdefghijklmnopqrstuvwx in the prompt. MODE=edit',
    );
    final ev = await event(e);
    expect(ev['state'], 'published');
    expect(pulls(), hasLength(1));
    final pr = pulls().single as Map;
    expect(pr['title'], contains(e.id));
    expect(pr['body'], contains('evt-${e.id}'));
    final file =
        (gh()['files']
                as Map)['bridge-events/evt-${e.id}:events/evt-${e.id}.json']
            as String;
    final payload = jsonDecode(utf8.decode(base64.decode(file))) as Map;
    expect(payload['execution_id'], e.id);
    expect(payload['outcome'], 'completed');
    expect((payload['evidence'] as Map)['finalized'], true);
    expect((payload['evidence'] as Map)['changed_files'], 3);
    // No secrets, prompt text, file names or local paths leave the Mac.
    final all = '${jsonEncode(payload)}${pr['title']}${pr['body']}';
    for (final banned in [
      'sk-ant',
      'MODE=edit',
      'lib.txt',
      'new_file.txt',
      '/Users/',
      '/private/',
      h.tp.projectDir,
    ]) {
      expect(all, isNot(contains(banned)), reason: banned);
    }
  });

  test('an excluded project (self-test) never reaches GitHub', () async {
    await h.shutdown();
    final base = settings();
    h.github = GithubSettings(
      repo: base.repo,
      gh: base.gh,
      excludeProjects: {'demo'},
    );
    await h.boot();
    final e = await run('Self-test completion. MODE=edit please.');
    final ev = await event(e);
    expect(ev['channel'], 'none');
    expect(ev['state'], 'published');
    expect(pulls(), isEmpty);
    expect(
      GithubSettings.fromJson({
        'enabled': true,
        'repo': 'a/b',
        'exclude_projects': ['bridge-selftest'],
      })!.excludeProjects,
      {'bridge-selftest'},
    );
  });

  test('transient failures are retried without duplicates', () async {
    await withGithub();
    setGh({'fail_next': 3});
    final e = await run('Retry me. MODE=edit please do it.');
    final ev = await event(e);
    expect(ev['state'], 'published', reason: '${ev['last_error']}');
    expect(ev['attempts'], greaterThan(1));
    expect(pulls(), hasLength(1));
  });

  test('a crash after publishing never duplicates the pull request', () async {
    await withGithub();
    final e = await run('Crash simulation. MODE=edit please.');
    await event(e);
    // As if the bridge died before recording the publication.
    final id = eventIdFor(e.id);
    final f = File('${h.config.stateDir}/completion_events/$id.json');
    final ev = jsonDecode(f.readAsStringSync()) as Map;
    f.writeAsStringSync(
      jsonEncode({...ev, 'state': 'pending', 'published': null}),
    );
    await h.restart();
    final again = await event(e);
    expect(again['state'], 'published');
    expect((again['published'] as Map)['reused'], true);
    expect(pulls(), hasLength(1));
  });

  test('permanent failures stop retrying; a manual retry publishes', () async {
    await withGithub();
    setGh({'fail_perm': true});
    final e = await run('Permanent failure. MODE=edit please.');
    final ev = await event(e);
    expect(ev['state'], 'failed');
    expect(ev['attempts'], 1);
    setGh({'fail_perm': false});
    final retried = await h.events.retry(eventIdFor(e.id));
    expect(retried!['state'], 'published');
    expect(pulls(), hasLength(1));
    // The execution itself is untouched by delivery problems.
    expect(h.manager.get(e.id)!.state, ExecutionState.completed);
  });

  test('pending events survive a restart and are delivered', () async {
    await withGithub();
    setGh({'fail_next': 1000});
    final e = await run('Pending across restart. MODE=edit please.');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(h.events.read(eventIdFor(e.id))!['state'], 'pending');
    await h.shutdown();
    setGh({'fail_next': 0});
    await h.boot();
    final ev = await event(e);
    expect(ev['state'], 'published');
    expect(pulls(), hasLength(1));
  });

  test('comment and commit modes are idempotent too', () async {
    setGh({
      'pulls': [
        {
          'number': 7,
          'html_url': 'https://github.com/acme/bridge-events/pull/7',
          'head': {'ref': 'events'},
          'state': 'open',
        },
      ],
      'refs': {'main': 'base000', 'events': 'base000'},
    });
    await withGithub(mode: 'pr_comment', pr: 7);
    final a = await run('Comment mode. MODE=edit please.');
    await event(a);
    await h.events.retry(eventIdFor(a.id)); // no-op: not failed
    expect((gh()['comments'] as List), hasLength(1));
    await withGithub(mode: 'pr_commit', pr: 7);
    final b = await run('Commit mode. MODE=edit please now.');
    await event(b);
    expect(
      (gh()['files'] as Map).keys,
      contains('events:events/evt-${b.id}.json'),
    );
    expect(pulls(), hasLength(1), reason: 'no extra pull requests');
  });

  test(
    'get_completion_event returns the handoff contract and flags duplicates',
    () async {
      await withGithub();
      final e = await run('Contract check. MODE=edit please.');
      await event(e);
      final first = await h.tool('get_completion_event', {
        'event_id': 'evt-${e.id}',
      });
      final ev = first['event'] as Map;
      expect(ev['duplicate'], false);
      expect(ev['delivery_state'], 'acknowledged');
      expect((first['execution'] as Map)['exit_code'], 0);
      expect(
        (first['changed_files'] as List).map((f) => (f as Map)['path']),
        contains('lib.txt'),
      );
      expect((first['tests_executed'] as List).single['status'], 'passed');
      expect((first['status_md'] as Map)['changed_by_task'], true);
      expect((first['human_intervention'] as Map)['required'], false);
      expect((first['next'] as Map)['action'], 'review');
      expect(h.events.read('evt-${e.id}')!['state'], 'acknowledged');
      // A second trigger for the same completion is recognisable.
      final second = await h.tool('get_completion_event', {
        'event_id': 'evt-${e.id}',
      });
      expect((second['event'] as Map)['duplicate'], true);
      // And the follow-up launch is still deduplicated by the bridge. A direct (full-field) successor needs standing
      // autonomous authority and an accepted review; under manual authority it would need an approved proposal.
      h.autonomy.enable('demo', by: 'test');
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      final next = await h.call('run_claude_task', {
        'assignment': 'Next cycle from the event. MODE=edit',
        'follows_execution_id': e.id,
      });
      await expectLater(
        h.call('run_claude_task', {
          'assignment': 'Next cycle from a duplicate event.',
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
      );
      await h.manager.waitFor(
        next.structured['execution_id'] as String,
        const Duration(seconds: 30),
      );
    },
  );

  test(
    'a failed run goes to correction; a cancelled one needs the user',
    () async {
      await withGithub();
      final e = await run('This one fails. MODE=fail please.');
      await event(e);
      final r = await h.tool('get_completion_event', {'execution_id': e.id});
      final hi = r['human_intervention'] as Map;
      expect(hi['required'], false, reason: '${hi['reasons']}');
      expect(
        ((await h.completion(e))['recovery'] as Map)['classification'],
        'process_failure',
      );
      expect(
        (pulls().single as Map)['body'],
        contains('Needs the user: false'),
      );

      final s = h.manager.start('demo', 'Stopped by the user. MODE=sleep');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await h.manager.stop(s.id);
      await h.manager.waitFor(s.id, const Duration(seconds: 30));
      final c = h.manager.get(s.id)!;
      await event(c);
      final rc = await h.tool('get_completion_event', {'execution_id': c.id});
      expect(
        (rc['human_intervention'] as Map)['reasons'],
        contains('the execution was cancelled'),
      );
    },
  );

  test('safety: dedicated private repository only', () async {
    // The project's own remote is refused.
    h.tp.git(['remote', 'add', 'origin', 'git@github.com:acme/acme_app.git']);
    expect(
      await repoConflict(h.config, 'acme/acme_app'),
      contains('dedicated'),
    );
    expect(await repoConflict(h.config, 'acme/bridge-events'), isNull);
    // Public repositories and missing push access are reported.
    await withGithub();
    expect((await GithubClient(h.github!).check())['ok'], true);
    setGh({'private': false});
    expect((await GithubClient(h.github!).check())['ok'], false);
    expect(
      () => GithubSettings.fromJson({'enabled': true, 'repo': 'not a repo'}),
      throwsArgumentError,
    );
    expect(
      () => GithubSettings.fromJson({
        'enabled': true,
        'repo': 'a/b',
        'mode': 'pr_comment',
      }),
      throwsArgumentError,
    );
  });
}
