// Project summary card: the one authoritative, current picture of the
// selected project (/monitor/api/projects/<id>/summary), the same summary
// ChatGPT's get_project_summary and owner reports read. It keeps apart
// what is running, the latest outcome (four separate facts), why nothing
// runs, the next step, the owner decisions and the risks.
'use strict';

const ProjectSummary = (() => {
  let timer = null;
  let projectId = null;
  let last = '';
  const guard = MonitorState.requestGuard();

  function overview(o, id) {
    if (id !== projectId) {
      // Never show one project's summary under another's selection.
      last = '';
      D.hide($('owner-summary'), true);
    }
    projectId = id;
    if (!id) return D.hide($('owner-summary'), true);
    // Coalesce bursts of overview updates into one fetch.
    clearTimeout(timer);
    timer = setTimeout(load, 300);
  }

  async function load() {
    const id = projectId;
    const ticket = guard.begin('summary');
    let s;
    try {
      s = await api(`projects/${encodeURIComponent(id)}/summary`);
    } catch (_) { return; }
    if (!guard.isCurrent('summary', ticket) || id !== projectId || !s || s.error) return;
    const sig = JSON.stringify({ ...s, generated_at: null });
    if (sig === last) return;
    last = sig;
    render(s);
  }

  function row(dl, label, value, status) {
    if (value === null || value === undefined || value === '') return;
    const div = D.el('div');
    const dt = D.el('dt', null, label);
    const dd = D.el('dd');
    if (status) {
      const p = D.el('span', `pill ${R.statusClass(status)}`, value);
      dd.append(p);
    } else {
      dd.textContent = String(value);
    }
    div.append(dt, dd);
    dl.append(div);
  }

  function yesNo(v) { return v ? 'yes' : 'no'; }

  const CYCLE_LABEL = {
    executing: 'Executing',
    executing_successor: 'Running an authorized successor',
    cancelled: 'Cancelled by the owner; will not restart automatically',
    waiting_for_chatgpt_review: 'Waiting for the ChatGPT review',
    waiting_for_owner_approval: 'Waiting for owner approval',
    ready_to_launch: 'Authorized successor ready to launch',
    blocked: 'Blocked',
    paused: 'Paused',
    stopped: 'Stopped',
    goal_completed: 'Development goal completed',
    preparing_successor: 'Review completed; ChatGPT next action missing',
    waiting_for_review_disposition: 'Waiting for independent experiment or defect classification',
    completed: 'Accepted milestone; no explicit goal-completion decision',
    idle: 'Idle',
  };

  function render(s) {
    const box = $('owner-summary');
    D.hide(box, false);
    D.text($('os-headline'), s.headline);
    const ex = s.execution || {};
    const o = s.outcome;
    const a = s.automation || {};
    const eng = s.engineering || {};
    const effort = a.development_effort;
    const dec = s.owner_decisions || {};

    const run = $('os-execution');
    run.textContent = '';
    row(run, 'Running now', ex.active ? `${ex.active.id}${ex.active.objective ? ` — ${ex.active.objective}` : ''}` : 'nothing');
    row(run, 'Latest completed', ex.latest_completed ? `${ex.latest_completed.id} (${ex.latest_completed.outcome})` : null);
    row(run, 'Latest review', ex.latest_review ? `${ex.latest_review.execution_id}: ${ex.latest_review.status}` : 'none yet');
    row(run, 'Successor', ex.successor ? `${ex.successor.id} (${ex.successor.lifecycle})` : null);

    const out = $('os-outcome');
    out.textContent = '';
    if (o) {
      row(out, 'Execution succeeded', yesNo(o.execution_succeeded), o.execution_succeeded ? 'completed' : 'failed');
      row(out, 'Independent review', o.review, o.review === 'accepted' ? 'completed' : o.review === 'needs_correction' ? 'failed' : 'pending');
      if (o.engineering_outcome === 'valid_rejected_experiment') {
        row(out, 'Experiment', 'Evaluated and rejected; investigation accepted', 'completed');
        row(out, 'Baseline', o.candidate_disposition === 'reverted' ? 'Previous implementation restored and preserved' : 'Candidate isolated; previous production baseline preserved');
        row(out, 'Hypothesis', 'Rejected');
        row(out, 'Product improvement', 'Not demonstrated');
      }
      row(out, 'Acceptance met', yesNo(o.acceptance_met), o.acceptance_met ? 'completed' : 'pending');
      row(out, 'Functional improvement', o.functional_improvement ? 'application code changed' : `none (${o.change_scope || 'scope unknown'})`, o.functional_improvement ? 'completed' : null);
      if (o.evidence_conflict) row(out, 'Evidence conflict', o.evidence_conflict, 'failed');
    }

    const auto = $('os-automation');
    auto.textContent = '';
    // Enabled automation is not autonomous development: the label names which
    // one is operating, and the cycle state says where the project stands.
    row(auto, 'Mode', a.operating_label || `${a.control}${a.autonomous ? ' · persistent autonomy' : ''}`, a.control === 'enabled' ? 'completed' : 'failed');
    if (effort) {
      row(auto, 'Development goal', effort.objective);
      row(auto, 'Authorized scope', effort.scope);
      row(auto, 'Effort root', effort.root_execution_id);
    }
    row(auto, 'Per-task runtime', a.max_task_minutes ? `${a.max_task_minutes} minutes (owner configuration)` : null);
    if (a.batch) row(auto, 'Finite batch', `${(a.batch.cycles || []).length} of ${a.batch.max_cycles} owner-selected cycles · ${a.batch.status}`);
    row(auto, 'Cycle', CYCLE_LABEL[a.cycle_state] || a.cycle_state);
    row(auto, 'Progressing', a.progressing ? 'yes — Claude Code is working' : 'no', a.progressing ? 'running' : null);
    const repo = s.repository;
    if (repo && repo.newer_than_latest_execution) {
      row(auto, 'Repository', repo.state === 'diverged'
        ? 'differs from the latest execution\'s final commit; not reviewed'
        : `${[repo.commit_count > 0 ? `${repo.commit_count} commit(s)` : null,
              repo.uncommitted_files_saved_after > 0 ? `${repo.uncommitted_files_saved_after} uncommitted file(s)` : null]
            .filter(Boolean).join(' and ')} after ${repo.latest_execution_id}, made outside the Bridge; not reviewed or verified`, 'pending');
    }
    if (a.proposal_stale_against_repository) {
      row(auto, 'Proposed assignment', 'predates that repository work; re-plan before launching', 'failed');
    }
    row(auto, 'Why nothing runs', a.why_not_running);
    row(auto, 'Next', a.next);
    row(auto, 'Last functional improvement', eng.last_functional_improvement
      ? `${eng.last_functional_improvement.execution_id} (${eng.last_functional_improvement.finished_at || ''})` : 'none recorded');
    const m = eng.latest_measured;
    if (m) {
      row(auto, 'Latest measured', `${m.checks_passed ?? '—'} checks passed, ${m.checks_failed ?? '—'} failed; ${m.unresolved_errors ?? 0} unresolved`
        + (m.expected_negative_controls ? `; ${m.expected_negative_controls} expected negative control(s)` : ''));
    }
    row(auto, 'STATUS.md', eng.status_md_headline);

    const d = $('os-decisions');
    d.textContent = '';
    if (dec.pending > 0) {
      const head = D.el('p', 'muted', `${dec.pending} owner decision(s) pending — `
        + (dec.independent_work_continues ? 'independent work continues.' : 'the next step waits for them.'));
      d.append(head);
      const ul = D.el('ul', 'os-list');
      for (const x of dec.items) {
        const li = D.el('li', null, `${x.title} (${x.id}) — blocks: ${Array.isArray(x.blocks) ? x.blocks.join(', ') : x.blocks}`);
        ul.append(li);
      }
      d.append(ul);
    }
    const risks = eng.outstanding_risks || [];
    const r = $('os-risks');
    r.textContent = '';
    D.hide(r, risks.length === 0);
    if (risks.length) {
      r.append(D.el('div', 'auto-label', 'Outstanding risks'));
      const ul = D.el('ul', 'os-list');
      for (const x of risks.slice(0, 5)) ul.append(D.el('li', null, x));
      r.append(ul);
    }
  }

  return { overview };
})();
