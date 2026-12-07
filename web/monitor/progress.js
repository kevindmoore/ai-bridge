// Milestone progress, acceptance criteria and readable updates for one
// execution, from the summary's `progress` section. MonitorProgress is
// pure (unit-tested with `node --test`); ProgressUI patches the DOM in
// place. Progress is a count of completed milestones: elapsed time is
// shown separately and is never turned into a percentage.
'use strict';

const MonitorProgress = (() => {
  const STATE = {
    pending: ['Pending', 'unknown'],
    in_progress: ['In progress', 'running'],
    completed: ['Completed', 'completed'],
    failed: ['Failed', 'failed'],
    blocked: ['Blocked', 'warn'],
    skipped: ['Skipped', 'cancelled'],
    awaiting_verification: ['Awaiting verification', 'info'],
    review_pending: ['Awaiting review', 'unknown'],
    not_accepted: ['Not independently verified', 'neutral'],
    unavailable: ['Evidence unavailable', 'cancelled'],
    needs_correction: ['Needs correction', 'warn'],
  };
  const CLAUDE = {
    not_reported: ['Not reported yet', 'unknown'],
    not_addressed: ['No explicit claim in Claude\'s report', 'unknown'],
    claimed: ['Claimed by Claude (unverified)', 'info'],
  };
  const BRIDGE = {
    not_checkable: ['No Bridge check', 'unknown'],
    pending: ['Not verified yet', 'unknown'],
    verified: ['Verified by Bridge', 'completed'],
    failed: ['Bridge check failed', 'failed'],
  };
  const REVIEW = {
    not_finished: ['Review after the run', 'unknown'],
    awaiting: ['Awaiting independent ChatGPT review', 'warn'],
    accepted: ['Accepted by ChatGPT review', 'completed'],
    not_met: ['Assignment not accepted overall', 'neutral'],
    reviewed: ['Reviewed by ChatGPT', 'info'],
  };
  /// A review that asks for corrections is a decision about the work, not a
  /// failed step of the run: it never counts as a failure.
  const stateOf = (m) => (m.id === 'review' && m.state === 'failed' ? 'needs_correction' : m.state);
  const pick = (table, s) => table[s] || [String(s || 'unknown'), 'unknown'];

  /// "3 of 8 milestones completed · 1 failed", or "Progress unavailable".
  function headline(p) {
    if (!p || p.structure !== 'milestones') return 'Progress unavailable';
    const failed = Math.max(0, (p.failed || 0) - ((p.milestones || []).some((m) => stateOf(m) === 'needs_correction') ? 1 : 0));
    const extra = [
      failed ? `${failed} failed` : '',
      p.blocked ? `${p.blocked} blocked` : '',
    ].filter(Boolean);
    return `${p.completed} of ${p.total} milestones completed`
      + (extra.length ? ` · ${extra.join(' · ')}` : '');
  }

  /// Elapsed time against the limit, labelled as time, not completion.
  function elapsed(time, fmtDur) {
    if (!time || time.elapsed_ms == null) return 'Not started';
    const limit = time.limit_minutes ? ` of the ${time.limit_minutes}-minute limit` : '';
    return `${fmtDur(time.elapsed_ms)} elapsed${limit}${time.stopped ? ' (stopped)' : ''}`;
  }

  function cases(t) {
    const c = t && t.latest_cases;
    if (!c) return null;
    return `Latest reported test run: ${c.passed} passed, ${c.failed} failed, `
      + `${c.skipped} skipped (${c.total} cases)`;
  }

  function tests(t) {
    if (!t || !t.runs) return 'No test or check run yet';
    return `${t.runs} run(s): ${t.passed} passed, ${t.failed} failed, `
      + `${t.unknown} without a verified outcome`
      + (t.running ? `, ${t.running} running` : '')
      + ` · ${t.unresolved_failures} failure(s) without a later verified pass`;
  }

  /// The three tracks of one criterion, plus whether it may be called
  /// accepted (only on ChatGPT's recorded acceptance).
  function criterion(c) {
    return {
      claude: pick(CLAUDE, c.claude && c.claude.state),
      bridge: pick(BRIDGE, c.bridge && c.bridge.state),
      review: pick(REVIEW, c.review && c.review.state),
      accepted: !!(c.review && c.review.state === 'accepted'),
    };
  }

  /// One honest status per criterion. Verified / Failed only on evidence
  /// about this criterion (a Bridge check, or ChatGPT's acceptance of the
  /// whole assignment); a rejected assignment never marks a criterion failed.
  function criterionStatus(c, ended) {
    const b = (c.bridge && c.bridge.state) || 'not_checkable';
    const r = (c.review && c.review.state) || '';
    if (b === 'failed') return ['Failed', 'failed'];
    if (b === 'verified' || r === 'accepted') return ['Verified', 'completed'];
    if (!ended) return ['Incomplete', 'info'];
    if (b === 'pending') return ['Incomplete', 'info'];
    return ['Not independently verified', 'neutral'];
  }

  return { STATE, pick, stateOf, headline, elapsed, cases, tests, criterion, criterionStatus };
})();

if (typeof module !== 'undefined') module.exports = MonitorProgress;

const ProgressUI = (() => {
  const $ = (id) => document.getElementById(id);
  const P = MonitorProgress;

  function chip(label, status) {
    return R.el('span', `pill ${R.statusClass(status)}`, label);
  }

  function milestoneRow(m) {
    const li = R.el('li', `milestone m-${m.state}`);
    const [label, status] = P.pick(P.STATE, P.stateOf(m));
    li.append(chip(label, status), R.el('span', 'm-title', m.title));
    li.append(R.el('div', 'm-detail muted', m.detail + (m.at ? ` · ${R.fmtDateTime(m.at)}` : '')));
    return li;
  }

  function criterionRow(c, ended) {
    const li = R.el('li', 'criterion');
    const [label, tone] = P.criterionStatus(c, ended);
    const head = R.el('div', 'c-head');
    head.append(chip(label, tone), R.el('span', 'c-text', `${c.label}. ${c.text}`));
    li.append(head);
    const t = P.criterion(c);
    const notes = [
      c.claude && c.claude.excerpt ? `Claude reported: “${c.claude.excerpt}”` : `Claude: ${t.claude[0]}`,
      c.bridge && c.bridge.basis ? `Bridge: ${c.bridge.basis}` : `Bridge: ${t.bridge[0]}`,
      `Independent review: ${t.review[0]}`,
    ];
    const d = R.el('details', 'c-evidence');
    d.append(R.el('summary', '', 'Evidence'));
    for (const n of notes) d.append(R.el('div', 'c-note muted', n));
    li.append(d);
    return li;
  }

  function updateRow(u) {
    const li = R.el('li', `update${u.tone ? ` u-${u.tone}` : ''}`);
    li.append(R.el('span', 't', R.fmtTime(u.ts)), R.el('span', 'u-text', u.text));
    return li;
  }

  function render(s) {
    const p = s.progress;
    D.hide($('progress'), !p);
    if (!p) return;
    D.text($('p-headline'), P.headline(p));
    D.cls($('p-headline'), `p-headline${p.structure === 'milestones' ? '' : ' muted'}`);
    D.text($('p-reason'), p.unavailable_reason || '');
    D.text($('p-current'), p.current_milestone ? `Current milestone: ${p.current_milestone}` : '');
    D.text($('p-tests'), P.tests(p.tests));
    D.text($('p-cases'), P.cases(p.tests) || p.tests.live_cases_note);
    D.text($('p-last'), p.last_progress_at
      ? `Last progress: ${p.last_progress} at ${R.fmtTime(p.last_progress_at)}` : 'No progress recorded yet');
    const quiet = p.inactivity;
    D.hide($('p-inactive'), !quiet);
    if (quiet) D.text($('p-inactive'), `${quiet.text} ${quiet.note}`);
    D.keyed($('p-milestones'), p.milestones || [], (m) => m.id, milestoneRow);
    D.hide($('p-blockers-box'), !(p.blockers || []).length);
    D.keyed($('p-blockers'), p.blockers || [], (b) => `${b.kind}|${b.seq || b.text}`, (b) => R.el('li', '', b.text));
    D.hide($('p-criteria-box'), !(p.criteria || []).length);
    const ended = !UI.ACTIVE.includes(s.execution.lifecycle);
    const crit = p.criteria || [];
    const tally = {};
    for (const c of crit) { const l = P.criterionStatus(c, ended)[0]; tally[l] = (tally[l] || 0) + 1; }
    D.text($('p-criteria-summary'), `Acceptance criteria (${crit.length})${crit.length ? ` · ${Object.entries(tally).map(([k, v]) => `${v} ${k.toLowerCase()}`).join(' · ')}` : ''}`);
    D.keyed($('p-criteria'), crit, (c) => `${c.id}|${ended}`, (c) => criterionRow(c, ended));
    const ups = (p.updates || []).slice().reverse();
    D.keyed($('p-updates'), ups, (u) => u.seq, updateRow);
    D.text($('p-updates-note'), p.updates_total > ups.length
      ? `Newest ${ups.length} of ${p.updates_total} updates; the technical log has everything.` : '');
    tick(s);
  }

  /// Time-relative text, refreshed every second without new data.
  function tick(s) {
    const p = s && s.progress;
    if (!p) return;
    const time = { ...p.time };
    const e = s.execution;
    if (!time.stopped && e.started_at) time.elapsed_ms = Date.now() - new Date(e.started_at);
    D.text($('p-elapsed'), P.elapsed(time, R.fmtDur));
  }

  function init() {
    $('p-show-log').addEventListener('click', () => {
      document.body.classList.toggle('show-log');
      const cols = $('columns');
      if (cols && !cols.hidden) cols.scrollIntoView({ behavior: 'smooth', block: 'start' });
    });
  }

  return { render, tick, init };
})();
