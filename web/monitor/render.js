// DOM builders for the Claude Code Monitor. Every value from an execution
// is inserted with textContent (never innerHTML), so log text cannot inject
// markup or script.
'use strict';

const R = (() => {
  function el(tag, cls, text) {
    const n = document.createElement(tag);
    if (cls) n.className = cls;
    if (text !== undefined && text !== null) n.textContent = String(text);
    return n;
  }

  function fmtTime(iso) {
    if (!iso) return '';
    const d = new Date(iso);
    return isNaN(d) ? '' : d.toLocaleTimeString([], { hour12: false });
  }

  function fmtDateTime(iso) {
    if (!iso) return '—';
    const d = new Date(iso);
    return isNaN(d) ? '—' : d.toLocaleString([], { hour12: false });
  }

  function fmtDur(ms) {
    if (ms === null || ms === undefined || ms < 0) return '';
    const s = Math.round(ms / 1000);
    if (s < 60) return ms < 1000 ? `${ms} ms` : `${s}s`;
    const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), r = s % 60;
    return h ? `${h}h ${m}m ${r}s` : `${m}m ${r}s`;
  }

  /// Status colours: running/queued blue, completed/passed green,
  /// failed/interrupted red, finalizing/warnings amber, cancelled and
  /// unknown neutral, disconnected grey.
  function statusClass(s) {
    const map = {
      running: 's-running', queued: 's-running', live: 's-completed', ok: 's-completed',
      completed: 's-completed', passed: 's-completed', done: 's-completed',
      failed: 's-failed', error: 's-failed', denied: 's-failed', interrupted: 's-failed',
      finalizing: 's-finalizing', warn: 's-finalizing', command_error: 's-finalizing',
      'command error': 's-finalizing', reconnecting: 's-finalizing',
      cancelled: 's-neutral', unknown: 's-neutral', info: 's-neutral',
      disconnected: 's-gray',
    };
    return map[s] || 's-neutral';
  }

  function pill(text, status) {
    return el('span', `pill ${statusClass(status || text)}`, text);
  }

  const catLabel = {
    read: 'read', edit: 'edit', bash: 'shell', test: 'test', validate: 'check',
    search: 'search', agent: 'subagent', web: 'web', other: 'tool',
  };

  /// A log row. Tool rows are later updated in place by applyResult().
  function logRow(ev) {
    const li = el('li', 'row');
    li.dataset.seq = ev.seq;
    if (ev.id) li.dataset.id = ev.id;
    if (ev.agent) li.classList.add('sub');
    if (ev.kind === 'message') li.classList.add('message');
    li.append(el('span', 't', fmtTime(ev.ts)));
    li.append(el('span', 'cat', ev.kind === 'message' ? 'claude'
      : ev.kind === 'session' ? 'session' : ev.kind === 'final' ? 'finish'
      : ev.kind === 'subagent' ? 'subagent'
      : ev.kind === 'result' ? (catLabel[ev.cat] || 'result')
      : (catLabel[ev.cat] || ev.kind)));
    const main = el('div', 'main');
    const what = el('div', 'what');
    if (ev.agent) what.append(el('span', 'agent', ev.agent));
    what.append(document.createTextNode(ev.title));
    main.append(what);
    const target = ev.kind === 'message' ? ev.detail : ev.target;
    if (target) {
      const t = el('div', 'target', ev.kind === 'message' && target.length > 400
        ? target.slice(0, 400) + '…' : target);
      t.title = target;
      main.append(t);
    }
    li.append(main);
    const side = el('div', 'side');
    side.append(el('span', 'dur'));
    li.append(side);
    // A "Subagent started" row marks a moment, not a live state (the
    // Subagents panel tracks whether it is still running).
    const start = ev.kind === 'subagent' && ev.status === 'running';
    setStatus(li, start ? 'started' : ev.status, ev.outcome);
    if (ev.dur_ms != null) li.querySelector('.dur').textContent = fmtDur(ev.dur_ms);
    li._running = ev.kind === 'tool' && ev.status === 'running';
    li._since = ev.ts;
    li._details = [];
    li._search = MonitorState.searchText(ev);
    if (ev.parent) li.dataset.parent = ev.parent;
    if (ev.id && ev.kind === 'tool') li.dataset.parent = li.dataset.parent || '';
    rememberOutput(li, ev);
    if (ev.detail && ev.kind !== 'message') li._details.push(ev.detail);
    if (ev.kind === 'message' && ev.detail && ev.detail.length > 400) li._details.push(ev.detail);
    markExpandable(li);
    return li;
  }

  function setStatus(li, status, outcome) {
    const side = li.querySelector('.side');
    let label = null, st = null, title = '';
    if (outcome && outcome.status) {
      label = outcome.status.replace('_', ' ');
      if (outcome.passed != null || outcome.failed != null) {
        label += ` (${outcome.passed ?? '?'} passed, ${outcome.failed ?? 0} failed)`;
      } else if (outcome.issues != null) {
        label += ` (${outcome.issues} issues)`;
      }
      st = outcome.status;
      title = outcome.basis || '';
    } else if (status) {
      label = status === 'ok' ? 'done' : status;
      st = status;
    }
    let p = side.querySelector('.pill');
    if (!label) { if (p) p.remove(); return; }
    if (!p) { p = el('span'); side.prepend(p); }
    if (p.textContent !== label) p.textContent = label;
    const c = `pill ${statusClass(st)}`;
    if (p.className !== c) p.className = c;
    p.title = title;
  }

  function rememberOutput(li, ev) {
    if (ev.kind === 'result' && ev.output_chars > 4000 && ev.tool !== 'Read') {
      li._outputSeq = ev.seq;
      li._outputChars = ev.output_chars;
    }
  }

  /// Merges a tool result into its tool-call row.
  function applyResult(li, ev) {
    rememberOutput(li, ev);
    li._search += '\n' + MonitorState.searchText(ev);
    li._running = false;
    if (ev.exit_code != null) {
      let x = li.querySelector('.exit');
      if (!x) { x = el('span', 'exit'); li.querySelector('.side').prepend(x); }
      x.textContent = `exit ${ev.exit_code}`;
    }
    setStatus(li, ev.status, ev.outcome);
    if (ev.dur_ms != null) li.querySelector('.dur').textContent = fmtDur(ev.dur_ms);
    if (ev.detail) li._details.push(ev.detail);
    if (ev.outcome && ev.outcome.basis) li._details.push(`Outcome basis: ${ev.outcome.basis}`);
    markExpandable(li);
    const open = li.querySelector('.detail-box');
    if (open) { open.remove(); toggleDetail(li); }
  }

  function markExpandable(li) {
    li.classList.toggle('expandable', li._details.length > 0);
  }

  function toggleDetail(li) {
    const open = li.querySelector('.detail-box');
    if (open) { open.remove(); return; }
    if (!li._details.length) return;
    const box = el('div', 'detail-box');
    box.append(el('pre', 'detail', li._details.join('\n\n────────\n\n')));
    if (li._outputSeq) {
      // The event holds only the last 4,000 characters; page the rest.
      let next = 0;
      const more = el('button', 'link', `Show full output (${li._outputChars.toLocaleString()} characters)`);
      more.addEventListener('click', async (e) => {
        e.stopPropagation();
        if (next === null) return;
        const page = await window.loadOutput(li._outputSeq, next);
        if (next === 0) box.replaceChildren(more);
        box.insertBefore(el('pre', 'detail', page.text), more);
        next = page.next_offset;
        more.textContent = next === null ? 'End of output' : 'Load more output';
      });
      box.append(more);
    }
    li.append(box);
  }

  function noticeRow(text) {
    const li = el('li', 'row notice');
    li.append(el('span', 't'), el('span', 'cat', 'note'), el('div', 'main', text), el('div', 'side'));
    return li;
  }

  function counter(label, value, opts = {}) {
    const c = el('div', 'counter');
    const unknown = value === null || value === undefined;
    const n = el('div', unknown ? 'n na' : 'n', unknown ? 'unavailable' : value);
    if (unknown && opts.why) n.title = opts.why;
    if (!unknown && opts.bad && value > 0) c.classList.add('bad');
    c.append(n, el('div', 'k', label));
    if (opts.hint) c.title = opts.hint;
    return c;
  }

  function diffPre(text) {
    const pre = el('pre', 'diff');
    for (const line of text.split('\n')) {
      const cls = line.startsWith('+') && !line.startsWith('+++') ? 'add'
        : line.startsWith('-') && !line.startsWith('---') ? 'del' : null;
      pre.append(el('span', cls, line + '\n'));
    }
    return pre;
  }

  return {
    el, fmtTime, fmtDateTime, fmtDur, pill, statusClass, logRow, applyResult,
    toggleDetail, noticeRow, counter, diffPre,
  };
})();
