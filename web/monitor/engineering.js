// Engineering progress: the assignment's own milestones (summary
// `engineering`). MonitorEngineering is pure (unit-tested with
// `node --test`); EngineeringUI patches the DOM in place. It counts steps
// verified by evidence and never estimates or draws a percentage.
'use strict';

const MonitorEngineering = (() => {
  const SOURCE = {
    'registered by ChatGPT': 'registered by ChatGPT at launch',
    'registered by the owner': 'registered by you',
    'derived at launch': 'read from the assignment at launch',
    derived: 'read from the assignment (not registered)',
  };

  /// Verified steps as a plain count; never a percentage or a bar. Steps
  /// with no Bridge check are named separately, not counted as done or failed.
  function headline(g) {
    if (!g || !g.total) return 'Engineering evidence unavailable';
    const c = g.counts || {};
    const unchecked = (c.not_accepted || 0) + (c.review_pending || 0);
    const extra = [
      g.failed ? `${g.failed} failed` : '',
      g.blocked ? `${g.blocked} blocked` : '',
      g.unavailable ? `${g.unavailable} evidence unavailable` : '',
      unchecked ? `${unchecked} without a Bridge check` : '',
    ].filter(Boolean);
    return `${g.completed} of ${g.total} steps verified by evidence`
      + (extra.length ? ` · ${extra.join(' · ')}` : '');
  }

  /// Every milestone by state, e.g. "2 verified · 4 pending · 3 review
  /// pending": what is verified, what is waiting and on whom.
  const BREAKDOWN = [
    ['completed', 'verified'], ['in_progress', 'in progress'], ['pending', 'pending'],
    ['awaiting_verification', 'awaiting verification'], ['review_pending', 'review pending'],
    ['not_accepted', 'not independently verified'], ['failed', 'failed'], ['blocked', 'blocked'],
    ['unavailable', 'evidence unavailable'],
  ];
  function breakdown(g) {
    const c = (g && g.counts) || {};
    return BREAKDOWN.filter(([k]) => c[k]).map(([k, label]) => `${c[k]} ${label}`).join(' · ');
  }

  function current(g) {
    if (!g || !g.current_phase) return 'No milestone in progress';
    return g.current_basis === 'order'
      ? `${g.current_phase} (next in the assignment; no evidence for it yet)`
      : g.current_phase;
  }

  function next(g, STATE) {
    if (!g || !g.next) return 'No other pending milestone';
    return `${g.next.title} — ${(STATE[g.next.state] || [g.next.state])[0]}`;
  }

  const KIND = { edit: 'Edited', test: 'Test', validate: 'Check', build: 'Build', bash: 'Command', read: 'Read', search: 'Searched', agent: 'Subagent', web: 'Web' };
  function lastEvent(g, fmt = (t) => t) {
    const e = g && g.last_event;
    if (!e) return 'None yet';
    const t = String(e.target || '');
    const target = t.length > 90 ? `${t.slice(0, 90)}…` : t;
    return `${KIND[e.kind] || 'Tool'}: ${target}${e.at ? ` (${fmt(e.at)})` : ''}`.trim();
  }

  /// Live evaluation counts exactly as the bridge counted them, or why
  /// none are available.
  function evaluation(c) {
    if (!c) return null;
    if (!c.available) return { title: 'Evaluation progress unavailable', lines: [c.reason] };
    const groups = Object.entries(c.groups || {}).sort((a, b) => b[1] - a[1]);
    return {
      title: `${c.completed} / ${c.total} completed`,
      lines: [
        ...groups.map(([k, v]) => `${k}: ${v}`),
        groups.length ? `(grouped by ${c.group_by})` : '',
        c.basis,
      ].filter(Boolean),
    };
  }

  function remaining(g) {
    const r = (g && g.remaining_criteria) || [];
    return r.length
      ? `${r.length} not yet independently accepted (${r.join(', ')})`
      : 'Every acceptance criterion is accepted by ChatGPT review';
  }

  function source(g) {
    return g ? `Milestones ${SOURCE[g.source] || g.source}` : '';
  }

  return { headline, breakdown, current, next, lastEvent, evaluation, remaining, source };
})();

if (typeof module !== 'undefined') module.exports = MonitorEngineering;

const EngineeringUI = (() => {
  const $ = (id) => document.getElementById(id);
  const G = MonitorEngineering;

  /// Actionable or changing states show their evidence; the rest keep it
  /// behind a disclosure, so repeated explanations do not crowd the list.
  const SHOWN = new Set(['in_progress', 'failed', 'blocked', 'not_accepted', 'unavailable']);

  function row(m) {
    const li = R.el('li', `milestone m-${m.state}`);
    const [label, status] = MonitorProgress.pick(MonitorProgress.STATE, m.state);
    li.append(R.el('span', `pill ${R.statusClass(status)}`, m.reopened ? `${label} (reopened)` : label));
    li.append(R.el('span', 'm-title', m.title));
    const text = `${m.detail}${m.at ? ` · ${R.fmtDateTime(m.at)}` : ''}`;
    if (SHOWN.has(m.state)) {
      li.append(R.el('div', 'm-detail muted', text));
    } else {
      const d = R.el('details', 'm-detail muted');
      d.append(R.el('summary', '', 'Evidence'), R.el('span', '', text));
      li.append(d);
    }
    return li;
  }

  function render(s) {
    const g = s.engineering;
    D.hide($('eng'), !g);
    if (!g) return;
    D.text($('eng-headline'), G.headline(g));
    D.text($('eng-counts'), G.breakdown(g));
    D.text($('eng-phase'), G.current(g));
    D.text($('eng-event'), G.lastEvent(g, R.fmtTime));
    D.text($('eng-last'), g.last_completed
      ? `${g.last_completed.title}${g.last_completed.at ? ` (${R.fmtTime(g.last_completed.at)})` : ''}` : 'None yet');
    D.text($('eng-next'), G.next(g, MonitorProgress.STATE));
    D.text($('eng-remaining'), G.remaining(g));
    D.text($('eng-source'), G.source(g));
    const ev = G.evaluation(g.evaluation);
    D.hide($('eng-eval'), !ev);
    if (ev) {
      D.text($('eng-eval-title'), ev.title);
      D.keyed($('eng-eval-lines'), ev.lines.map((t, i) => ({ i, t })), (x) => x.i, (x) => R.el('li', '', x.t));
    }
    const all = g.milestones || [];
    const open = all.filter((m) => SHOWN.has(m.state) && m.state !== 'not_accepted');
    const rest = all.filter((m) => !open.includes(m));
    D.keyed($('eng-milestones'), open, (m) => m.id, row);
    D.hide($('eng-rest-box'), !rest.length);
    D.text($('eng-rest-summary'), `Other steps (${rest.length}): verified, pending, or not independently verified`);
    D.keyed($('eng-rest'), rest, (m) => m.id, row);
  }

  return { render };
})();
