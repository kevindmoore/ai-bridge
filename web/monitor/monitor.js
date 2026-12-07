// Claude Code Monitor controller. One bridge-wide event stream (execution
// list, MCP activity) and one per-execution stream (log events, summaries).
// Every fetch is guarded so a stale response never overwrites newer state,
// and each panel re-renders only when its own section of the summary changed.
'use strict';

const $ = (id) => document.getElementById(id);
const prefs = MonitorState.prefs(window.localStorage);
const guard = MonitorState.requestGuard();
const S = {
  overview: null, projectId: null, execId: null, pinned: false, summary: null,
  files: null, es: null, bridgeEs: null, sig: {}, tab: 'files', resultsFor: null,
  diag: null,
};
window.__monitor = { S, Log, guard };

async function api(path, opts) {
  const res = await fetch(`/monitor/api/${path}`, { credentials: 'same-origin', ...opts });
  if (res.status === 401) { location.reload(); throw new Error('login required'); }
  return res.json();
}
window.api = api;

// ---------- bridge-wide state ----------
function connectBridge() {
  if (S.bridgeEs && S.bridgeEs.readyState !== 2) return; // Never two streams.
  const es = new EventSource('/monitor/api/bridge-events');
  S.bridgeEs = es;
  es.addEventListener('overview', (m) => { Layout.bridge(true); onOverview(JSON.parse(m.data)); });
  es.addEventListener('mcp', () => { if (S.tab === 'connection') refreshDiagnostics(false); });
  // A completion record or review decision changed: refresh only the
  // review panel of the execution being viewed.
  es.addEventListener('completion', (m) => {
    const d = JSON.parse(m.data);
    if (d.execution_id === S.execId) refreshReview();
  });
  es.onerror = () => { Layout.bridge(false); if (es.readyState === 2) setTimeout(connectBridge, 3000); };
}

function onOverview(o) {
  S.overview = o;
  // Signed in through the relay: read-only, so no action controls at all.
  document.body.classList.toggle('read-only', !!o.read_only);
  D.hide($('remote-bar'), !o.read_only);
  if (!S.projectId || !o.projects.some((p) => p.id === S.projectId)) {
    const fromExec = S.execId && o.projects.find((p) => p.executions.some((e) => e.id === S.execId));
    const active = o.active_executions[0];
    S.projectId = fromExec ? fromExec.id : active ? active.project_id : (o.projects[0] && o.projects[0].id);
  }
  fillSelects();
  bridgeStatus();
  const next = MonitorState.nextExecution({
    overview: o, projectId: S.projectId, current: S.execId,
    follow: $('follow-latest').checked, pinned: S.pinned,
  });
  if (next) select(next);
  else if (!S.execId) showEmpty(true);
  newerBanner();
  Review.banner(o, (id) => select(id, true), S.projectId);
  Automation.overview(o, S.projectId);
  Layout.overview(o, S.projectId);
  if (typeof Approvals !== 'undefined') Approvals.overview(o);
  if (typeof ProjectSummary !== 'undefined') ProjectSummary.overview(o, S.projectId);
  if (S.tab === 'connection' && S.diag) Connection.render(S.diag, o);
}

function fillSelects() {
  const ps = $('project-select');
  // Never touch a dropdown the user is interacting with.
  if (document.activeElement !== ps) {
    D.keyed(ps, S.overview.projects, (p) => p.id, () => R.el('option'), () => {});
    for (const o of ps.options) {
      const p = S.overview.projects.find((x) => x.id === o.dataset.key);
      o.value = p.id;
      D.text(o, p.name + (p.active_execution ? '  ● running' : ''));
    }
    if (ps.value !== S.projectId) ps.value = S.projectId;
  }
}

function bridgeStatus() {
  const o = S.overview;
  const tool = o.last_mcp_tool_call;
  const mcp = tool ? ` · ChatGPT last called ${tool.tool} ${UI.ago(tool.at)}` : '';
  const running = o.active_executions;
  const ch = o.chatgpt_handoff || {};
  const problems = (ch.problems || []).length;
  const handoff = ch.enabled === undefined ? ''
    : !ch.enabled ? ' · ChatGPT handoff off'
    : ` · ChatGPT handoff ON since ${R.fmtDateTime(ch.enabled_at)} (agent ${ch.agent_running ? 'running' : 'NOT running'})`
      + (ch.latest ? `, last ${String(ch.latest.event_id).replace('evt-', '')}: ${String(ch.latest.state).replace(/_/g, ' ')}` : '')
      + (problems ? ` · ${problems} handoff${problems === 1 ? '' : 's'} blocked or failed: `
        + ch.problems.map((p) => `${String(p.execution_id).slice(-6)} ${p.state}${p.reason ? ` (${p.reason})` : ''}`).join('; ') : '');
  D.text($('bridge-status'), running.length
    ? `Claude Code running: ${running.map((r) => `${r.project_id} (${r.lifecycle})`).join(', ')}${mcp}${handoff}`
    : `No Claude Code task is currently running through this bridge.${mcp}${handoff}`);
  D.cls($('bridge-status'), `bridge-status ${running.length ? 'running' : 'idle'}`);
}

function newerBanner() {
  const newer = MonitorState.newerActive(S.overview, S.projectId, S.execId);
  D.hide($('newer-banner'), !newer);
  D.hide($('live-button'), !newer && !S.pinned);
  if (newer) D.text($('newer-banner'), `A newer execution is running for this project (${newer}). You are viewing ${S.execId}. Use "Show live execution" to switch.`);
}

// ---------- selection ----------
function showEmpty(empty) {
  D.hide($('empty'), !empty);
  for (const x of ['header', 'activity', 'counters', 'columns']) D.hide($(x), empty);
  if (empty) {
    D.hide($('progress'), true);
    D.hide($('eng'), true);
    D.hide($('delivery'), true);
  }
}

/// [pin]: true when the user picked this execution explicitly (stop
/// following), false for "show live", undefined for automatic switches.
function select(id, pin) {
  if (pin !== undefined) S.pinned = pin;
  if (id === S.execId && S.es) { newerBanner(); return; }
  S.execId = id;
  guard.invalidateAll();
  if (S.es) { S.es.close(); S.es = null; }
  S.summary = null; S.files = null; S.sig = {}; S.resultsFor = null; S.userTab = false;
  if (typeof Outcome !== 'undefined') Outcome.reset();
  Log.reset();
  Results.reset();
  showEmpty(!id);
  // The Approvals view owns the address while it is open.
  if (!document.body.classList.contains('approvals-mode')) {
    history.replaceState(null, '', S.pinned && id ? `#exec=${id}` : '#');
  }
  if (S.overview) { fillSelects(); newerBanner(); }
  if (!id) return;
  connectExecution(id);
  refreshFiles(false);
  Automation.showPrompt(id);
}

function connectExecution(id) {
  const es = new EventSource(`/monitor/api/executions/${id}/stream`);
  S.es = es;
  setLink('connecting', 'reconnecting');
  es.onopen = () => { if (S.es === es) setLink('live', 'live'); };
  es.onerror = () => {
    if (S.es !== es) return;
    setLink(es.readyState === 2 ? 'disconnected' : 'reconnecting', es.readyState === 2 ? 'disconnected' : 'reconnecting');
  };
  es.addEventListener('log', (m) => { if (S.es === es) Log.add(JSON.parse(m.data)); });
  es.addEventListener('summary', (m) => { if (S.es === es) onSummary(JSON.parse(m.data)); });
  es.addEventListener('gap', () => { if (S.es === es) Log.showEarlierAvailable(); });
  es.addEventListener('reset', () => { if (S.es === es) { S.execId = null; select(id); } });
}

function setLink(label, status) { D.pill($('h-link'), label, status); }

// ---------- summary ----------
const SECTIONS = {
  header: (s) => [s.execution, s.process, s.metrics.model, s.metrics.api_key_source, (s.bridge || {}).tunnel],
  activity: (s) => s.activity,
  progress: (s) => s.progress,
  engineering: (s) => s.engineering,
  delivery: (s) => s.delivery,
  counters: (s) => s.metrics,
  tests: (s) => s.checks,
  errors: (s) => [s.problems, s.metrics.problem_counts, s.stderr, s.execution.error, s.process],
  subagents: (s) => s.subagents,
  assignment: (s) => [s.execution.assignment_preview, s.stream.lines, s.stream.bytes],
};

function isActive(s) { return s && UI.ACTIVE.includes(s.execution.lifecycle); }

function onSummary(s) {
  const prev = S.summary;
  S.summary = s;
  Layout.noteSummary(s.execution.id);
  const changed = MonitorState.changedSections(S.sig, s, SECTIONS);
  if (changed.includes('header')) UI.header(s, S.overview);
  if (changed.includes('activity')) UI.activity(s);
  if (changed.includes('progress')) ProgressUI.render(s);
  if (changed.includes('engineering')) EngineeringUI.render(s);
  if (changed.includes('delivery')) DeliveryUI.render(s);
  if (changed.includes('counters')) UI.counters(s, S.files);
  if (changed.includes('tests')) UI.tests(s);
  if (changed.includes('errors')) UI.errors(s);
  if (changed.includes('subagents')) UI.subagents(s, (id, label) => Log.focusAgent(id, label));
  if (changed.includes('assignment')) UI.assignment(s);
  UI.tick(s);
  if (typeof Outcome !== 'undefined') Outcome.sync();
  if (!prev) refreshReview();
  const lifecycleChanged = prev && prev.execution.lifecycle !== s.execution.lifecycle;
  if (prev && isActive(s) && s.metrics.files_edited_by_tools !== prev.metrics.files_edited_by_tools) refreshFiles(false);
  if (lifecycleChanged) refreshFiles(false);
  // Results are fetched once per execution state, not on every summary.
  const key = `${s.execution.id}|${s.execution.lifecycle}|${s.execution.finalized}`;
  if (S.resultsFor !== key && (S.tab === 'results' || !isActive(s))) {
    S.resultsFor = key;
    // Hand over to Results when the run ends, unless the user picked a tab
    // while viewing this execution.
    loadResults(!isActive(s) && !S.userTab && (lifecycleChanged || !prev));
  }
}

async function loadResults(switchTab) {
  const id = S.execId, t = guard.begin('results'), reviewTicket = guard.begin('review');
  const r = await api(`executions/${id}/results`);
  if (!guard.isCurrent('results', t) || id !== S.execId) return; // Stale.
  Results.render(r, id, showDiff);
  if (guard.isCurrent('review', reviewTicket)) Review.panel(r.review, S.overview);
  Outcome.report(r.claude_summary, id);
  if (switchTab && !S.userTab) showTab('results', false);
}

async function refreshReview() {
  const id = S.execId, t = guard.begin('review');
  const rv = await api(`executions/${id}/review`);
  if (!guard.isCurrent('review', t) || id !== S.execId) return; // Stale.
  Review.panel(rv, S.overview);
}

async function refreshFiles(force) {
  const id = S.execId;
  if (!id) return;
  const t = guard.begin('files');
  const f = await api(`executions/${id}/files${force ? '?refresh=1' : ''}`);
  if (!guard.isCurrent('files', t) || id !== S.execId) return; // Stale.
  S.files = f;
  UI.files(f, showDiff, () => refreshFiles(true));
  if (S.summary) UI.counters(S.summary, f);
  if (typeof Outcome !== 'undefined') Outcome.sync();
}

async function showDiff(path, row) {
  const next = row.nextElementSibling;
  if (next && next.classList.contains('diff-row')) { next.remove(); return; }
  const d = await api(`executions/${S.execId}/diff?path=${encodeURIComponent(path)}`);
  const tr = R.el('tr', 'diff-row');
  const td = R.el('td');
  td.colSpan = 4;
  td.append(R.diffPre(d.diff || d.error || '(empty diff)'));
  if (d.note) td.append(R.el('div', 'note', d.note));
  tr.append(td);
  row.after(tr);
}

async function refreshDiagnostics(force) {
  const t = guard.begin('diag');
  const d = await api(`diagnostics${force ? '?refresh=1' : ''}`);
  if (!guard.isCurrent('diag', t)) return;
  S.diag = d;
  Connection.render(d, S.overview);
}
window.refreshDiagnostics = refreshDiagnostics;

window.loadOutput = async (seq, offset) =>
  api(`executions/${S.execId}/output?seq=${seq}&offset=${offset}`);

function showTab(tab, explicit) {
  S.tab = tab;
  prefs.write('tab', tab);
  if (explicit) S.userTab = true;
  document.querySelectorAll('#tabs button').forEach((x) => x.classList.toggle('active', x.dataset.tab === tab));
  document.querySelectorAll('.tab').forEach((t) => { D.hide(t, t.id !== `tab-${tab}`); });
  if (tab === 'connection') refreshDiagnostics(false);
  if (tab === 'results' && S.summary && !S.resultsFor) {
    S.resultsFor = `${S.summary.execution.id}|${S.summary.execution.lifecycle}|${S.summary.execution.finalized}`;
    loadResults(false);
  }
}
