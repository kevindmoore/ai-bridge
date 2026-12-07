// Header, activity card, counters and side panels. Every renderer patches
// existing nodes (text, classes, keyed children) instead of rebuilding, so
// routine updates cause no flashing, scroll jumps or collapsed details.
'use strict';

const UI = (() => {
  const { el, text, cls, hide, pill, keyed, slot } = D;
  const $ = (id) => document.getElementById(id);
  const ACTIVE = ['queued', 'running', 'finalizing'];
  const PROBLEM_LABELS = {
    verified_failure: 'Verified test/check failures',
    command_error: 'Shell command failures',
    tool_error: 'Tool errors',
    permission_denial: 'Permission denials',
    subagent_error: 'Subagent failures',
    claude_error: 'Claude Code errors',
  };

  function ago(iso) {
    if (!iso) return null;
    const s = Math.max(0, Math.round((Date.now() - new Date(iso)) / 1000));
    return s < 60 ? `${s}s ago` : s < 3600 ? `${Math.floor(s / 60)}m ago` : `${Math.floor(s / 3600)}h ago`;
  }

  function header(s, overview) {
    const e = s.execution;
    text($('h-project'), e.project_name);
    text($('h-exec'), e.id);
    text($('h-state'), e.lifecycle);
    cls($('h-state'), `state ${R.statusClass(e.lifecycle)}`);
    text($('h-started'), R.fmtDateTime(e.started_at || e.created_at));
    text($('h-finished'), e.finished_at ? R.fmtDateTime(e.finished_at)
      : e.process_ended_at ? `process ended ${R.fmtTime(e.process_ended_at)}` : '—');
    text($('h-limit'), `${e.max_duration_minutes} min`);
    text($('h-model'), s.metrics.model || 'unavailable');
    authField(e.auth, s.metrics.api_key_source);
    text($('h-session'), e.resumed_session ? 'continued' : e.resume_fallback ? 'new (resume failed)' : 'new');
    const p = s.process;
    if (p.alive === true) pill($('h-process'), `running (pid ${p.pid})`, 'running');
    else if (p.alive === false) pill($('h-process'), 'not running', 'failed');
    else if (e.lifecycle === 'finalizing') pill($('h-process'), `exited${e.exit_code != null ? ` (${e.exit_code})` : ''}; finalizing`, 'finalizing');
    else pill($('h-process'), e.exit_code != null ? `exited (code ${e.exit_code})` : 'not running');
    const t = (s.bridge || {}).tunnel;
    if (!t) pill($('h-tunnel'), 'not configured');
    else pill($('h-tunnel'), t.running ? 'process running' : 'process down', t.running ? 'completed' : 'failed');
    tick(s);
  }

  /// Verified billing route: the pre-launch subscription check and the
  /// auth source Claude Code itself reported at start.
  function authField(auth, initSource) {
    const api = initSource && initSource !== 'none';
    if (api) pill($('h-auth'), `API key (${initSource}) — not subscription`, 'failed');
    else if (auth && auth.ok) pill($('h-auth'), `claude.ai subscription (${auth.subscription}) · verified`, 'completed');
    else if (auth && !auth.ok) pill($('h-auth'), `blocked: ${auth.reason}`, 'failed');
    else if (initSource === 'none') pill($('h-auth'), 'subscription login (not pre-verified)', 'warn');
    else pill($('h-auth'), 'unknown');
  }

  /// Time-relative fields, refreshed once per second (text only).
  function tick(s) {
    if (!s) return;
    const e = s.execution;
    if (e.started_at) {
      const endIso = e.process_ended_at || e.finished_at;
      const ms = (endIso ? new Date(endIso) : new Date()) - new Date(e.started_at);
      text($('h-elapsed'), R.fmtDur(ms) + (e.lifecycle === 'finalizing' ? ' (finalizing)' : ''));
    }
    const last = s.stream && s.stream.last_write;
    text($('h-last-event'), last ? `${R.fmtTime(last)} (${ago(last)})` : '—');
    const o = window.__monitor && window.__monitor.S.overview;
    const waiting = !!(o && (o.awaiting_review || []).some((x) => x.project_id === e.project_id));
    const mcp = MonitorStatus.mcpAuth((s.bridge || {}).auth, waiting, ago);
    pill($('h-mcp'), mcp.label, { ok: 'completed', warn: 'finalizing', err: 'failed' }[mcp.tone] || null);
    text($('h-mcp-note'), mcp.note);
    text($('a-meta'), activityMeta(s));
  }

  function activityMeta(s) {
    const a = s.activity || {};
    const meta = [];
    if (a.agent) meta.push(`in subagent: ${a.agent}`);
    if (a.since) {
      const ms = Date.now() - new Date(a.since);
      meta.push(a.kind === 'tool' ? `started ${R.fmtTime(a.since)}, running ${R.fmtDur(ms)}` : `since ${R.fmtTime(a.since)}`);
    }
    if (a.long_running) meta.push('long-running command');
    if (a.also_running) meta.push(`${a.also_running} other tool call(s) running`);
    return meta.join(' · ');
  }

  function activity(s) {
    const a = s.activity || {};
    const lc = s.execution.lifecycle;
    cls($('activity'), 'card activity'
      + (lc === 'completed' ? ' done' : '')
      + (['failed', 'interrupted'].includes(lc) || a.kind === 'warning' ? ' failed' : '')
      + (lc === 'cancelled' ? ' neutral' : '')
      + (a.kind === 'quiet' || a.kind === 'finalizing' ? ' attention' : ''));
    text($('a-title'), a.title || 'No activity recorded yet');
    text($('a-category'), a.category || '');
    // Commands, paths and diagnostics stay available, folded by default.
    text($('a-target'), a.target || '');
    hide($('a-tech'), !a.target);
    text($('a-phase'), a.phase ? `· ${a.phase}` : '');
    text($('a-note'), a.note || '');
    text($('a-meta'), activityMeta(s));
  }

  function counters(s, files) {
    const m = s.metrics;
    const fa = files && files.available;
    const why = files && !files.available ? files.reason : 'File snapshot not loaded yet';
    const pc = m.problem_counts || {};
    const items = [
      ['Tool calls', m.tool_calls, false, `${m.subagent_tool_calls} from subagents`],
      ['Shell commands', m.shell_commands],
      ['Files created', fa ? files.created : null, false, why],
      ['Files modified', fa ? files.modified : null, false, why],
      ['Files deleted', fa ? files.deleted : null, false, why],
      ['Checks passed (verified)', m.checks_passed],
      ['Checks failed (verified)', m.checks_failed, true],
      ['Checks unknown', m.checks_unknown + m.checks_command_error, false,
        `${m.checks_unknown} without evidence, ${m.checks_command_error} with a failed wrapper command`],
      ['Shell command failures', pc.command_error, true],
      ['Tool errors', pc.tool_error, true],
      ['Permission denials', pc.permission_denial, true],
      ['Subagents', m.subagents_started, false, `${m.subagents_running} running`],
    ].map(([label, value, bad, hint]) => ({ label, value, bad, hint }));
    keyed($('counters'), items, (i) => i.label, (i) => {
      const c = el('div', 'counter');
      c.append(el('div', 'n'), el('div', 'k', i.label));
      updateCounter(c, i);
      return c;
    }, updateCounter);
  }

  function updateCounter(c, i) {
    const unknown = i.value === null || i.value === undefined;
    const n = c.firstElementChild;
    text(n, unknown ? 'unavailable' : i.value);
    cls(n, unknown ? 'n na' : 'n');
    cls(c, `counter${!unknown && i.bad && i.value > 0 ? ' bad' : ''}`);
    c.title = i.hint || '';
  }

  function files(f, onDiff, onRefresh, target) {
    const tab = target || $('tab-files');
    const head = slot(tab, 'head', 'div', 'note');
    if (!f.available) {
      text(head, f.reason);
      slot(tab, 'list', 'table', 'list').replaceChildren();
      return;
    }
    text(head, f.live
      ? `Live snapshot as of ${R.fmtTime(f.as_of)} (working tree vs. the snapshot taken at launch).`
      : 'Final task-scoped changes (launch snapshot vs. completion snapshot).');
    if (!head.nextElementSibling || !head.nextElementSibling.matches('button.link')) {
      const b = el('button', 'link', 'Refresh');
      b.addEventListener('click', onRefresh);
      head.after(b);
    }
    const table = slot(tab, 'list', 'table', 'list');
    keyed(table, f.files, (x) => x.path, (file) => {
      const tr = el('tr', 'clickable');
      const kind = el('td');
      kind.append(R.pill(file.change, file.change === 'deleted' ? 'failed' : file.change === 'created' ? 'completed' : 'running'));
      tr.append(el('td', 'mono', file.path), kind,
        el('td', 'num add', file.added == null ? 'bin' : `+${file.added}`),
        el('td', 'num del', file.deleted == null ? '' : `-${file.deleted}`));
      tr.addEventListener('click', () => onDiff(file.path, tr));
      return tr;
    });
    hide(slot(tab, 'empty', 'div', 'note'), f.files.length > 0);
    text(slot(tab, 'empty', 'div', 'note'), 'No files changed by this task yet.');
  }

  function checkItem(t) {
    const bad = ['failed', 'command_error'].includes(t.status);
    const it = el('div', `item${bad ? ' err' : ''}`);
    const head = el('div', 'head');
    head.append(R.pill(t.status.replace('_', ' '), t.status), el('span', 'muted',
      `${t.kind} · ${R.fmtTime(t.ts)}${t.dur_ms != null ? ' · ' + R.fmtDur(t.dur_ms) : ''}${t.agent ? ' · subagent ' + t.agent : ''}`));
    it.append(head, el('div', 'cmd', t.command));
    const counts = [];
    if (t.passed != null) counts.push(`${t.passed} passed`);
    if (t.failed != null) counts.push(`${t.failed} failed`);
    if (t.skipped != null) counts.push(`${t.skipped} skipped`);
    if (t.errors != null) counts.push(`${t.errors} errors, ${t.warnings} warnings, ${t.infos} infos`);
    else if (t.issues != null) counts.push(`${t.issues} issues`);
    if (counts.length) it.append(el('div', null, counts.join(', ')));
    if (t.basis) it.append(el('div', 'note', `Evidence: ${t.basis}`));
    const a = t.artifact;
    if (a && a.status !== 'none') {
      it.append(el('div', 'note', `Report ${a.path}: ${a.status}${a.note ? ' — ' + a.note : ''}`));
      if (a.baseline) it.append(el('div', 'note', a.baseline.verified
        ? `Baseline: ${a.baseline.matches ? 'failures match the configured baseline' : `${a.baseline.new_failures.length} new, ${a.baseline.no_longer_failing.length} fixed vs. baseline`} (verified)`
        : `Baseline comparison unverified: ${a.baseline.note}`));
      if (a.failing_tests && a.failing_tests.length) {
        const d = el('details');
        d.append(el('summary', null, `Failing tests (${a.failed})`), el('pre', 'detail', a.failing_tests.join('\n')));
        it.append(d);
      }
    }
    return it;
  }

  function tests(s) {
    const tab = $('tab-tests');
    text(slot(tab, 'note', 'div', 'note'), s.checks.length
      ? 'Passed/failed only from the tool\'s own output (summary line, JSON results or report, analyzer verdict) or the exit status of a plain, unwrapped invocation. Otherwise: unknown, or command error when a wrapper failed.'
      : 'No test, analyze, format-check or build commands observed yet.');
    keyed(slot(tab, 'list'), s.checks.slice().reverse(), (c) => c.id, checkItem);
  }

  function errors(s) {
    const e = s.execution;
    const exec = [];
    if (e.error) exec.push({ title: 'Execution error', body: e.error });
    if (e.timed_out) exec.push({ title: 'Timeout', body: `Exceeded the ${e.max_duration_minutes} minute limit.` });
    if (e.lifecycle === 'interrupted') exec.push({ title: 'Interrupted', body: 'The process disappeared without recording an exit status; logs were kept.' });
    if (s.process.alive === false) exec.push({ title: 'Process', body: 'The execution is marked running but its process is not; the bridge is reconciling.' });
    for (const line of (s.stderr && s.stderr.errors) || []) exec.push({ title: 'Claude Code stderr', body: line });
    const pc = s.metrics.problem_counts || {};
    const total = Object.values(pc).reduce((a, b) => a + b, 0) + exec.length;
    hide($('errors-badge'), !total);
    text($('errors-badge'), total);
    const groups = [];
    if (exec.length) groups.push({ key: 'exec', label: `Execution (${exec.length})`, items: exec.map((x, i) => ({ id: `e${i}`, ...x })) });
    for (const [type, label] of Object.entries(PROBLEM_LABELS)) {
      if (!pc[type]) continue;
      groups.push({ key: type, label: `${label} (${pc[type]})`,
        items: (s.problems || []).filter((p) => p.type === type).reverse().map((p) => ({ id: p.seq, ...p })) });
    }
    const tab = $('tab-errors');
    hide(slot(tab, 'none', 'div', 'note'), groups.length > 0);
    text(slot(tab, 'none', 'div', 'note'), 'No failures, command errors, tool errors or permission denials.');
    keyed(slot(tab, 'groups'), groups, (g) => g.key, (g) => {
      const box = el('div');
      box.append(el('h4'), el('div'));
      updateGroup(box, g);
      return box;
    }, updateGroup);
    const diag = (s.stderr && s.stderr.diagnostics) || [];
    text(slot(tab, 'diag', 'pre', 'detail'), diag.join('\n'));
    hide(slot(tab, 'diag', 'pre', 'detail'), !diag.length);
  }

  function updateGroup(box, g) {
    text(box.firstElementChild, g.label);
    keyed(box.lastElementChild, g.items, (x) => x.id, (x) => {
      const it = el('div', 'item err');
      it.append(el('div', 'head', x.title || `${R.fmtTime(x.ts)}${x.agent ? ' · subagent ' + x.agent : ''}${x.tool ? ' · ' + x.tool : ''}`));
      if (x.target) it.append(el('div', 'cmd', x.target));
      if (x.basis) it.append(el('div', 'note', `Evidence: ${x.basis}`));
      if (x.detail || x.body) it.append(el('pre', 'detail', x.detail || x.body));
      return it;
    });
  }

  function subagents(s, onFocus) {
    const list = s.subagents || [];
    const tab = $('tab-subagents');
    text(slot(tab, 'note', 'div', 'note'), list.length
      ? `${list.filter((a) => a.status === 'running').length} running, ${list.length} total. Click one to show only its activity.`
      : 'No subagents in this execution.');
    keyed(slot(tab, 'list'), list.slice().reverse(), (a) => a.id, (a) => {
      const it = el('div', `item clickable${a.status === 'failed' ? ' err' : ''}`);
      const head = el('div', 'head');
      head.append(R.pill(a.status, a.status), el('span', 'muted',
        `${a.type || 'subagent'}${a.started_at ? ' · started ' + R.fmtTime(a.started_at) : ''}${a.tool_calls ? ' · ' + a.tool_calls + ' tool calls' : ''}`));
      it.append(head, el('div', null, a.description || '(no description)'));
      if (a.last_activity) it.append(el('div', 'cmd', `Latest: ${a.last_activity}`));
      if (a.summary) it.append(el('div', 'note', a.summary));
      if (a.note) it.append(el('div', 'note', a.note));
      it.addEventListener('click', () => onFocus(a.id, a.description || a.type));
      return it;
    });
  }

  function assignment(s) {
    const tab = $('tab-assignment');
    // The complete prompt and the next planned assignment are rendered by
    // Automation into their own slots.
    slot(tab, 'planned', 'div');
    slot(tab, 'prompt', 'div');
    text(slot(tab, 'stream', 'div', 'note'), `Stream: ${s.stream.lines} lines, ${(s.stream.bytes / 1024).toFixed(0)} KB${s.stream.malformed_lines ? `, ${s.stream.malformed_lines} malformed` : ''}.`);
  }

  return { ACTIVE, ago, header, tick, activity, counters, files, checkItem, tests, errors, subagents, assignment };
})();
