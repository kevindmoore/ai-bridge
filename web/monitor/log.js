// Activity log: rows are created once per event and never rebuilt.
// Duplicate events (reconnects, replays) are dropped by sequence number,
// bursts are inserted once per animation frame, filtering and search only
// toggle `hidden`, and the window is bounded to MAX_ROWS.
'use strict';

const MAX_ROWS = 2000;

const FILTERS = [
  ['all', 'All'], ['msgs', 'Claude messages'], ['cmd', 'Shell commands'],
  ['files', 'File operations'], ['tests', 'Tests'], ['agents', 'Subagents'],
  ['errors', 'Problems'],
];

const Log = (() => {
  const seq = MonitorState.seqFilter();
  const rowsById = new Map();
  const running = new Set();
  const pending = [];
  let flushScheduled = false;
  let earliestSeq = null;
  let programmaticScroll = false;
  let suspended = false;
  const view = { filter: 'all', query: '', agent: null, agentLabel: '' };
  const $ = (id) => document.getElementById(id);

  function reset() {
    seq.reset();
    rowsById.clear();
    running.clear();
    pending.length = 0;
    earliestSeq = null;
    suspended = false;
    $('log').replaceChildren();
    $('load-earlier').hidden = true;
    $('log-paused').hidden = true;
  }

  function visible(li) {
    if (view.agent && li.dataset.parent !== view.agent && li.dataset.id !== view.agent) return false;
    if (!MonitorState.matches(li._search || '', view.query)) return false;
    const f = view.filter, k = li.dataset.kind, c = li.dataset.cat || '';
    switch (f) {
      case 'msgs': return k === 'message' || k === 'final';
      case 'cmd': return ['bash', 'test', 'validate', 'build'].includes(c);
      case 'files': return ['read', 'edit', 'search'].includes(c);
      case 'tests': return ['test', 'validate', 'build'].includes(c);
      case 'agents': return k === 'subagent' || li.dataset.parent !== undefined && li.dataset.parent !== '';
      case 'errors': return li.dataset.problem === '1';
      default: return true;
    }
  }

  function applyView() {
    for (const li of $('log').children) {
      const h = !visible(li);
      if (li.hidden !== h) li.hidden = h;
    }
    const note = $('filter-note');
    note.hidden = !view.agent;
    if (view.agent) {
      note.replaceChildren(document.createTextNode(`Showing only subagent: ${view.agentLabel} `));
      const clear = R.el('button', 'link', 'Show all');
      clear.addEventListener('click', () => focusAgent(null));
      note.append(clear);
    }
  }

  function setFilter(f) { view.filter = f; applyView(); }
  function setQuery(q) { view.query = q; applyView(); }
  function focusAgent(id, label) { view.agent = id; view.agentLabel = label || ''; applyView(); }

  function tagProblem(li, ev) {
    if (ev.status === 'error' || ev.status === 'denied' ||
        (ev.outcome && ['failed', 'command_error'].includes(ev.outcome.status))) {
      li.dataset.problem = '1';
    }
  }

  function build(ev, batch) {
    if (ev.kind === 'result') {
      const li = (batch && batch.get(ev.ref)) || rowsById.get(ev.ref);
      if (li) {
        R.applyResult(li, ev);
        running.delete(li);
        tagProblem(li, ev);
        li.hidden = !visible(li);
        return null;
      }
    }
    const li = R.logRow(ev);
    li.dataset.kind = ev.kind;
    if (ev.cat) li.dataset.cat = ev.cat;
    if (ev.id) li.dataset.id = ev.id;
    tagProblem(li, ev);
    li.addEventListener('click', (e) => {
      if (e.target.closest('pre, button, a')) return;
      R.toggleDetail(li);
    });
    if (ev.id) (batch || rowsById).set(ev.id, li);
    if (li._running) running.add(li);
    li.hidden = !visible(li);
    return li;
  }

  /// Adds one streamed event; duplicates and replays are ignored.
  function add(ev) {
    if (!seq.accept(ev.seq)) return false;
    if (earliestSeq === null) earliestSeq = ev.seq;
    if (ev.kind === 'progress') return true; // Subagent panel only.
    const li = build(ev);
    if (li) pending.push(li);
    if (!flushScheduled) {
      flushScheduled = true;
      requestAnimationFrame(flush);
    }
    return true;
  }

  function following() { return $('autoscroll').checked && !suspended; }

  function flush() {
    flushScheduled = false;
    const log = $('log');
    if (pending.length) log.append(...pending.splice(0));
    while (log.children.length > MAX_ROWS) {
      const first = log.firstElementChild;
      if (first.dataset.id) rowsById.delete(first.dataset.id);
      running.delete(first);
      first.remove();
      earliestSeq = Number(log.firstElementChild.dataset.seq);
      $('load-earlier').hidden = false;
    }
    if (following()) {
      programmaticScroll = true;
      log.scrollTop = log.scrollHeight;
    }
  }

  /// A user scroll away from the bottom suspends auto-scroll until they
  /// resume it; programmatic scrolls are ignored.
  function onScroll() {
    const log = $('log');
    if (programmaticScroll) { programmaticScroll = false; return; }
    const atBottom = log.scrollHeight - log.scrollTop - log.clientHeight < 40;
    if (!atBottom && $('autoscroll').checked && !suspended) {
      suspended = true;
      $('log-paused').hidden = false;
    }
  }

  function resume() {
    suspended = false;
    $('log-paused').hidden = true;
    programmaticScroll = true;
    const log = $('log');
    log.scrollTop = log.scrollHeight;
  }

  /// Live durations for running tool rows (text only, once per second).
  function tick() {
    for (const li of running) {
      if (!li._since) continue;
      const d = li.querySelector('.dur');
      const t = `running ${R.fmtDur(Date.now() - new Date(li._since))}`;
      if (d.textContent !== t) d.textContent = t;
    }
  }

  async function loadEarlier(execId) {
    const before = earliestSeq ?? (seq.last + 1);
    const r = await api(`executions/${execId}/events?before=${before}&limit=200`);
    if (execId !== S.execId) return; // Stale response after a switch.
    const log = $('log');
    const batch = new Map();
    const frag = document.createDocumentFragment();
    for (const ev of r.events) {
      if (ev.kind === 'progress') continue;
      const li = build(ev, batch);
      if (li) frag.append(li);
    }
    const height = log.scrollHeight;
    programmaticScroll = true;
    log.prepend(frag);
    log.scrollTop += log.scrollHeight - height;
    for (const [k, v] of batch) if (!rowsById.has(k)) rowsById.set(k, v);
    if (r.events.length) earliestSeq = r.events[0].seq;
    $('load-earlier').hidden = r.complete;
    if (r.complete) log.prepend(R.noticeRow('Beginning of this execution.'));
  }

  function showEarlierAvailable() { $('load-earlier').hidden = false; }

  /// Scrolls to the row of event [seqNo] (clearing filters that hide it),
  /// marks it and pauses auto-scroll. False when it is not loaded.
  function reveal(seqNo) {
    const li = $('log').querySelector(`:scope > li[data-seq="${seqNo}"]`);
    if (!li) return false;
    if (li.hidden) {
      const all = $('filters').querySelector('button');
      if (all) all.click();
      $('log-search').value = '';
      view.query = '';
      focusAgent(null);
    }
    for (const x of $('log').querySelectorAll(':scope > li.focus-row')) x.classList.remove('focus-row');
    li.classList.add('focus-row');
    suspended = true;
    $('log-paused').hidden = false;
    programmaticScroll = true;
    li.scrollIntoView({ block: 'center' });
    return true;
  }

  return {
    reset, add, setFilter, setQuery, focusAgent, onScroll, resume, tick,
    loadEarlier, showEarlierAvailable, reveal, view, get rows() { return $('log').children.length; },
    get lastSeq() { return seq.last; },
  };
})();
