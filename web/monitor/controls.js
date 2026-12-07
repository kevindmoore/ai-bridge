// User controls and preferences: filters, search, tabs, follow mode,
// auto-scroll, compact mode, resizable columns, copy and the optional
// confirmed stop. Preferences persist per browser (localStorage).
'use strict';

function initControls() {
  Automation.init();
  Layout.init();
  Approvals.init();
  const f = $('filters');
  const saved = prefs.read('filter', 'all');
  for (const [key, label] of FILTERS) {
    const b = R.el('button', key === saved ? 'on' : null, label);
    b.addEventListener('click', () => {
      prefs.write('filter', key);
      f.querySelectorAll('button').forEach((x) => x.classList.toggle('on', x === b));
      Log.setFilter(key);
    });
    f.append(b);
  }
  Log.setFilter(saved);

  let searchTimer = null;
  $('log-search').addEventListener('input', (e) => {
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => Log.setQuery(e.target.value), 120);
  });

  $('tabs').addEventListener('click', (e) => {
    const b = e.target.closest('button');
    if (b) showTab(b.dataset.tab, true);
  });

  $('project-select').addEventListener('change', (e) => {
    S.projectId = e.target.value;
    Layout.closeStart();
    // Nothing project-specific survives a switch: clear the old
    // execution first, then show this project's newest or live one.
    const p = S.overview.projects.find((x) => x.id === S.projectId);
    const pick = p && (p.active_execution || (p.executions[0] && p.executions[0].id));
    select(pick || null, false);
    // Re-render every project-specific section now, not on the next push.
    onOverview(S.overview);
  });
  const follow = $('follow-latest');
  follow.checked = prefs.read('follow', true);
  follow.addEventListener('change', () => {
    prefs.write('follow', follow.checked);
    if (follow.checked) { S.pinned = false; onOverview(S.overview); }
  });
  $('live-button').addEventListener('click', () => {
    const p = S.overview.projects.find((x) => x.id === S.projectId);
    const target = p && (p.active_execution || (p.executions[0] && p.executions[0].id));
    S.pinned = false;
    if (target) select(target, false);
    newerBanner();
  });

  const auto = $('autoscroll');
  auto.checked = prefs.read('autoscroll', true);
  auto.addEventListener('change', () => {
    prefs.write('autoscroll', auto.checked);
    if (auto.checked) Log.resume();
  });
  $('log').addEventListener('scroll', Log.onScroll, { passive: true });
  $('resume-scroll').addEventListener('click', Log.resume);
  $('load-earlier').addEventListener('click', () => Log.loadEarlier(S.execId));

  const compact = $('compact-mode');
  compact.checked = prefs.read('compact', false);
  document.body.classList.toggle('compact', compact.checked);
  compact.addEventListener('change', () => {
    prefs.write('compact', compact.checked);
    document.body.classList.toggle('compact', compact.checked);
  });

  initSplitter();

  $('copy-id').addEventListener('click', () => Results.copy(S.execId, 'Execution ID copied'));
  $('stop-button').addEventListener('click', () => {
    if (!S.stopTarget || S.stopBusy) return;
    const project = S.overview.projects.find(p => p.id === S.projectId);
    if (!project) return;
    D.text($('modal-exec'), S.stopTarget);
    D.text($('modal-project'), `${project.name} (${project.id})`);
    D.text($('modal-workspace'), project.config?.path || 'Unknown worktree');
    $('modal').dataset.project = project.id;
    D.hide($('modal-error'), true);
    $('modal').hidden = false;
  });
  $('modal-cancel').addEventListener('click', () => { if (!S.stopBusy) $('modal').hidden = true; });
  $('modal-confirm').addEventListener('click', async () => {
    if (S.stopBusy || $('modal').hidden) return;
    // Freeze the exact execution and project shown, even if selection changes.
    const id = $('modal-exec').textContent;
    const project = $('modal').dataset.project;
    S.stopBusy = true;
    $('modal-confirm').disabled = true;
    $('modal-cancel').disabled = true;
    D.text($('modal-confirm'), 'Stopping…');
    D.hide($('modal-error'), true);
    let requestConfirmed = false;
    try {
      const response = await fetch(`/monitor/api/executions/${id}/stop`, {
        method: 'POST', credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json', 'X-Bridge-Monitor-Action': 'stop' },
        body: JSON.stringify({ confirm: id, project }),
      });
      const result = await response.json();
      if (!response.ok) throw new Error(result.error || `The Bridge refused cancellation (${response.status}).`);
      requestConfirmed = true;
      const outcome = result.outcome === 'already_finished' ? 'already finished; no cancellation was needed'
        : result.outcome === 'already_cancelled' ? 'already cancelled'
        : result.outcome === 'stopping' ? 'still stopping; check its current state' : result.state;
      Results.toast(`Execution ${result.execution_id || id}: ${outcome}. Automation is ${result.automation_state || 'unchanged'}.`);
      $('modal').hidden = true;
      // Refresh explicitly; a disconnected event stream must not leave it running.
      onOverview(await api('overview'));
      const summary = await api(`executions/${id}`);
      if (S.execId === id) onSummary(summary);
    } catch (err) {
      if (requestConfirmed) {
        Results.toast(`Stop request confirmed for ${id}; Monitor refresh unavailable: ${err.message || err}`);
        return;
      }
      D.text($('modal-error'), `Stop Execution failed: ${err.message || err}`);
      D.hide($('modal-error'), false);
      Results.toast(`Stop Execution failed: ${err.message || err}`);
    } finally {
      S.stopBusy = false;
      $('modal-confirm').disabled = false;
      $('modal-cancel').disabled = false;
      D.text($('modal-confirm'), 'Stop Execution');
      if (S.overview) Layout.overview(S.overview, S.projectId);
      Automation.refresh();
    }
  });

  ProgressUI.init();
  $('remote-signout').addEventListener('click', async () => {
    await fetch('/monitor/logout', { method: 'POST', credentials: 'same-origin' }).catch(() => {});
    location.href = '/monitor/login';
  });
  setInterval(() => { UI.tick(S.summary); ProgressUI.tick(S.summary); Log.tick(); }, 1000);
  // Diagnostics are polled only while the Connection tab is open.
  setInterval(() => { if (S.tab === 'connection') refreshDiagnostics(false).catch(() => {}); }, 15000);
}

/// Drag the bar between the activity log and the side panel.
function initSplitter() {
  const cols = $('columns');
  const set = (pct) => cols.style.setProperty('--left', `${Math.min(80, Math.max(30, pct))}%`);
  set(prefs.read('split', 62));
  let dragging = false;
  $('splitter').addEventListener('pointerdown', (e) => {
    dragging = true;
    e.target.setPointerCapture(e.pointerId);
  });
  $('splitter').addEventListener('pointermove', (e) => {
    if (!dragging) return;
    const r = cols.getBoundingClientRect();
    set(((e.clientX - r.left) / r.width) * 100);
  });
  $('splitter').addEventListener('pointerup', (e) => {
    dragging = false;
    const r = cols.getBoundingClientRect();
    prefs.write('split', Math.round(((e.clientX - r.left) / r.width) * 100));
  });
}

window.addEventListener('DOMContentLoaded', () => {
  initControls();
  const hash = new URLSearchParams(location.hash.slice(1)).get('exec');
  if (hash) select(hash, true); // A bookmarked execution stays pinned.
  showTab(prefs.read('tab', 'files'), false);
  connectBridge();
});
