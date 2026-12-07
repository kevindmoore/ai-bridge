// Final Results tab: completion summary built only from the bridge's
// evidence (execution record, evidence.json, git snapshots, observed check
// results and STATUS.md). Claude's own report is labelled as unverified.
'use strict';

const Results = (() => {
  const { el } = R;
  const api = (path) => window.api(path);

  function section(title, ...children) {
    const s = el('section', 'result-section');
    s.append(el('h4', null, title), ...children.filter(Boolean));
    return s;
  }

  function facts(pairs) {
    const dl = el('dl', 'facts compact');
    for (const [k, v] of pairs) {
      const d = el('div');
      const dd = el('dd');
      if (v instanceof Node) dd.append(v); else dd.textContent = v ?? '—';
      d.append(el('dt', null, k), dd);
      dl.append(d);
    }
    return dl;
  }

  function bulletList(items, empty) {
    if (!items || !items.length) return el('div', 'note', empty);
    const ul = el('ul', 'bullets');
    for (const i of items) ul.append(el('li', null, i));
    return ul;
  }

  function outcome(r) {
    const o = r.outcome;
    return section('Execution outcome', facts([
      ['State', R.pill(o.lifecycle, o.lifecycle)],
      ['Started', R.fmtDateTime(o.started_at)],
      ['Finished', R.fmtDateTime(o.finished_at || o.process_ended_at)],
      ['Duration', o.duration_ms != null ? R.fmtDur(o.duration_ms) : '—'],
      ['Model', o.model || 'unavailable'],
      ['Exit code', o.exit_code ?? '—'],
      ['Claude turns', o.turns ?? '—'],
      ['Finalized by bridge', o.finalized ? 'yes' : 'no'],
      ['Billing / auth', o.init_api_key_source && o.init_api_key_source !== 'none'
        ? `API key (${o.init_api_key_source})`
        : o.auth && o.auth.ok ? `claude.ai subscription (${o.auth.subscription}), verified` : 'not pre-verified'],
      ['Estimated usage', o.estimated_cost_usd != null
        ? `$${Number(o.estimated_cost_usd).toFixed(2)} (Claude Code estimate, not an actual charge)` : '—'],
    ]), o.finalization_note && el('div', 'note', o.finalization_note),
    o.error && el('pre', 'detail', o.error));
  }

  function claude(r) {
    const c = r.claude_summary;
    return section("Claude Code's report (not independently verified)",
      el('div', 'note', c.note),
      el('div', 'report', c.text || 'No final response was recorded.'));
  }

  function changes(r, onDiff) {
    const f = r.changes;
    const box = el('div');
    if (f.available) {
      const added = f.files.reduce((a, x) => a + (x.added || 0), 0);
      const removed = f.files.reduce((a, x) => a + (x.deleted || 0), 0);
      box.append(el('div', null, `${f.created} created · ${f.modified} modified · ${f.deleted} deleted · +${added} / -${removed} lines`));
    }
    const list = el('div');
    UI.files(f, onDiff, () => {}, list);
    box.append(list);
    return section('Verified engineering changes (task-scoped git snapshots)', box);
  }

  function validation(r) {
    const v = r.validation;
    const all = [...v.tests, ...v.checks, ...v.builds];
    const count = (st) => all.filter((c) => c.status === st).length;
    const parts = [
      el('div', null, `${all.length} runs: ${count('passed')} passed, ${count('failed')} failed, `
        + `${count('unknown')} unknown, ${count('command_error')} command errors, ${count('cancelled')} cancelled`),
    ];
    parts.push(el('h5', null, `Failures without a later verified pass (${v.outstanding_failures.length})`));
    if (v.outstanding_failures.length) {
      for (const c of v.outstanding_failures) parts.push(UI.checkItem(c));
    } else {
      parts.push(el('div', 'note', 'None: every failed test was followed by verified passing runs covering the same test files (or no test failed).'));
    }
    for (const [label, list] of [['Tests', v.tests], ['Analyzer & format checks', v.checks], ['Builds', v.builds]]) {
      if (!list.length) continue;
      const d = el('details');
      d.append(el('summary', null, `${label} (${list.length})`), ...list.slice().reverse().map(UI.checkItem));
      parts.push(d);
    }
    if (v.bridge_verify_commands.length) {
      parts.push(el('h5', null, 'Bridge verification (re-run by the bridge itself)'));
      for (const b of v.bridge_verify_commands) {
        const it = el('div', `item${b.passed ? '' : ' err'}`);
        it.append(el('div', 'head', `${b.passed ? 'passed' : 'failed'} · ${b.command} · exit ${b.exit_code ?? '—'}`));
        if (b.output_tail) it.append(el('pre', 'detail', b.output_tail));
        parts.push(it);
      }
    }
    if (v.not_run.length) parts.push(el('h5', null, 'Not run'), bulletList(v.not_run));
    return section('Validation results', ...parts);
  }

  function statusMd(r) {
    const s = r.status_md;
    if (!s.available) return section('STATUS.md', el('div', 'note', 'No STATUS.md available for this project.'));
    const changed = s.changed_by_task === true ? 'updated by this task'
      : s.changed_by_task === false ? 'not changed by this task' : 'change unknown';
    const drift = s.current_matches_task_result === false
      ? ' (the file has changed again since this task finished; showing the current file)' : '';
    const full = el('details');
    full.append(el('summary', null, `Full STATUS.md (${s.line_count} lines)`), el('pre', 'detail', s.text));
    return section('STATUS.md',
      el('div', 'note', `${s.path}: ${changed}${drift}`),
      el('div', 'headline', s.headline || '(no headline found)'),
      el('h5', null, 'Accomplishments (latest entry)'), bulletList(s.accomplishments, 'No bullet points found in the latest entry.'),
      el('h5', null, 'Blockers & failures mentioned'), bulletList(s.blockers, 'None mentioned.'),
      el('h5', null, 'Human decisions & authorizations'), bulletList(s.decisions, 'None mentioned.'),
      el('h5', null, 'Remaining / next steps'), bulletList(s.next, 'None mentioned.'),
      full);
  }

  function artifacts(r, execId) {
    const box = el('div');
    for (const a of r.artifacts) {
      const row = el('div', 'artifact');
      const view = el('button', 'link', 'View');
      const out = el('div');
      let next = 0;
      view.addEventListener('click', async () => {
        if (next === null) return;
        const page = await api(`executions/${execId}/artifact?name=${a.name}&offset=${next}`);
        out.append(el('pre', 'detail', page.text));
        next = page.next_offset;
        view.textContent = next === null ? 'End of file' : 'Load more';
      });
      row.append(el('span', null, `${a.label} · ${(a.bytes / 1024).toFixed(1)} KB `), view, el('div', 'note mono', a.path), out);
      box.append(row);
    }
    return section('Execution artifacts (redacted)', box);
  }

  function banner(r, execId) {
    const o = r.outcome;
    const b = el('section', `result-banner ${R.statusClass(o.lifecycle)}`);
    const denials = (r.permission_denials || []).length;
    const problems = Object.values(r.remaining_problems || {}).reduce((a, x) => a + x, 0);
    const outstanding = r.validation.outstanding_failures.length;
    const top = el('div', 'banner-top');
    top.append(R.pill(o.lifecycle, o.lifecycle), el('strong', null, ` ${execId}`),
      el('span', 'muted', ` · ${o.duration_ms != null ? R.fmtDur(o.duration_ms) : '—'} · exit ${o.exit_code ?? '—'}`));
    const copyId = el('button', 'small', 'Copy ID');
    copyId.addEventListener('click', () => copy(execId, 'Execution ID copied'));
    const copySum = el('button', 'small', 'Copy results summary');
    copySum.addEventListener('click', () => copy(summaryText(r, execId), 'Results summary copied'));
    top.append(el('span', 'spacer'), copyId, copySum);
    const f = r.changes.available ? `${r.changes.created} created, ${r.changes.modified} modified, ${r.changes.deleted} deleted` : 'unavailable';
    b.append(top, el('div', null,
      `Files: ${f} · Outstanding check failures: ${outstanding} · Problems: ${problems} · Permission denials: ${denials}`));
    return b;
  }

  /// Plain-text summary for discussing the run in ChatGPT: verified facts
  /// first, Claude's claims labelled as such; no raw logs or secrets.
  function summaryText(r, execId) {
    const o = r.outcome, v = r.validation, c = r.changes, st = r.status_md;
    const all = [...v.tests, ...v.checks, ...v.builds];
    const n = (x) => all.filter((k) => k.status === x).length;
    const lines = [
      `Claude Code execution ${execId}: ${o.lifecycle} (exit ${o.exit_code ?? '—'}, ${o.duration_ms != null ? R.fmtDur(o.duration_ms) : '—'}, model ${o.model || 'unknown'})`,
      '',
      'Bridge-verified evidence:',
      `- Files: ${c.available ? `${c.created} created, ${c.modified} modified, ${c.deleted} deleted` : 'unavailable'}`,
      ...(c.available ? c.files.slice(0, 30).map((x) => `  - ${x.change} ${x.path}${x.added != null ? ` (+${x.added}/-${x.deleted})` : ''}`) : []),
      ...(c.available && c.files.length > 30 ? [`  - … ${c.files.length - 30} more`] : []),
      `- Checks: ${n('passed')} verified passed, ${n('failed')} verified failed, ${n('unknown')} unknown, ${n('command_error')} command errors`,
      ...v.outstanding_failures.map((x) => `  - outstanding failure: ${String(x.command).slice(0, 160)}`),
      ...all.filter((x) => x.artifact && ['passed', 'failed'].includes(x.artifact.status)).map((x) =>
        `  - report ${x.artifact.path}: ${x.artifact.passed} passed, ${x.artifact.failed} failed, ${x.artifact.skipped} skipped; baseline ${x.artifact.baseline && x.artifact.baseline.verified ? (x.artifact.baseline.matches ? 'matches (verified)' : 'differs (verified)') : 'unverified'}`),
      `- Permission denials: ${(r.permission_denials || []).length}`,
      `- STATUS.md: ${st.available ? `${st.changed_by_task ? 'updated' : 'not changed'}; headline: ${st.headline || '—'}` : 'unavailable'}`,
      `- ChatGPT review status: ${(r.review && r.review.status || 'unknown').replace(/_/g, ' ')}`
        + (r.review && r.review.digest ? `; unresolved errors: ${r.review.digest.errors.active_unresolved}, unverified: ${r.review.digest.errors.unverified}` : ''),
      '',
      "Claude Code's own report (not verified by the bridge):",
      (r.claude_summary.text || '(none)').slice(0, 1500),
    ];
    return lines.join('\n');
  }

  async function copy(textValue, done) {
    try {
      await navigator.clipboard.writeText(textValue);
      toast(done);
    } catch (_) {
      toast('Copy failed: the browser blocked clipboard access.');
    }
  }

  function toast(msg) {
    const t = document.getElementById('toast');
    t.textContent = msg;
    t.hidden = false;
    clearTimeout(toast.timer);
    toast.timer = setTimeout(() => { t.hidden = true; }, 2200);
  }

  let lastSig = null;

  /// Rebuilds only when the results for this execution actually changed
  /// (selection, lifecycle or new evidence); otherwise leaves the DOM alone.
  function render(r, execId, onDiff) {
    const sig = `${execId}|${JSON.stringify(r)}`;
    if (sig === lastSig) return false;
    lastSig = sig;
    const tab = document.getElementById('tab-results');
    const scroll = tab.scrollTop;
    const nodes = [];
    if (!r.available) {
      nodes.push(el('div', 'note', `${r.outcome.finalization_note || 'The execution is still running.'} The complete summary appears here when it ends; the Files, Tests and Problems tabs are live meanwhile.`));
      nodes.push(outcome(r));
    } else {
      const rp = el('section', 'result-section review-panel');
      rp.id = 'review-panel';
      rp.append(el('h4', null, 'Independent review'));
      nodes.push(banner(r, execId), rp,
        el('h3', 'evidence-h', 'Bridge-verified evidence'),
        outcome(r), changes(r, onDiff), validation(r), statusMd(r), artifacts(r, execId),
        el('h3', 'claims-h', "Claude Code's claims"),
        claude(r));
    }
    tab.replaceChildren(...nodes);
    tab.scrollTop = scroll;
    return true;
  }

  function reset() { lastSig = null; document.getElementById('tab-results').replaceChildren(); }

  return { render, reset, summaryText, copy, toast };
})();
