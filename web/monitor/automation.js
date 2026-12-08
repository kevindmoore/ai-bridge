// The user's controls (Pause / Stop / Resume) and prompt visibility: the
// complete prompt of the selected execution and the next planned
// assignment, each expandable with Copy Prompt. Patched in place.
'use strict';

const Automation = (() => {
  const { el } = R;
  const $ = (id) => document.getElementById(id);
  let projectId = null;
  let lastSig = null;
  let refreshGeneration = 0;
  let selectionRevision = 0;
  let acting = false;
  const promptCache = new Map();

  const LABEL = {
    enabled: ['Automation enabled', 'completed'],
    paused: ['Automation PAUSED', 'finalizing'],
    stopped: ['Automation STOPPED', 'failed'],
  };

  function promptBlock(title, text, meta) {
    const box = el('div', 'prompt-block');
    box.append(el('h5', null, title));
    const dl = el('dl', 'facts compact');
    for (const [k, v] of meta) {
      if (v == null || v === '') continue;
      const row = el('div');
      row.append(el('dt', null, k), el('dd', null, v));
      dl.append(row);
    }
    box.append(dl);
    const d = el('details');
    d.open = (text || '').length < 4000;
    d.append(el('summary', null, `Complete prompt (${(text || '').length} characters)`), el('pre', 'detail prompt-text', text || 'unavailable'));
    const copy = el('button', 'small', 'Copy prompt');
    copy.addEventListener('click', () => Results.copy(text || '', 'Prompt copied'));
    box.append(copy, d);
    return box;
  }

  /// Complete prompt of the selected execution (fetched once; it never changes).
  async function showPrompt(execId) {
    const tab = $('tab-assignment');
    const slot = D.slot(tab, 'prompt', 'div');
    if (!execId) { slot.replaceChildren(); return; }
    let p = promptCache.get(execId);
    if (!p) {
      p = await window.api(`executions/${execId}/prompt`);
      promptCache.set(execId, p);
    }
    if (window.__monitor.S.execId !== execId) return; // Stale.
    if(typeof Outcome !== 'undefined')Outcome.prompt(p);
    const block = promptBlock('Prompt sent to Claude Code', p.prompt, [
      ['Execution', p.execution_id],
      ['Batch cycle', p.batch_cycle],
      ['Follows', p.follows_execution_id],
      ['Objective', p.objective || '(not stated)'],
      ['Acceptance criteria', p.acceptance_criteria || '(not stated)'],
    ]);
    const cur = slot.firstElementChild;
    if (cur && cur.dataset.exec === execId) return;
    block.dataset.exec = execId;
    slot.replaceChildren(block);
  }

  async function refresh() {
    if (!projectId) return;
    const selected = projectId;
    const generation = ++refreshGeneration;
    const selection = selectionRevision;
    const [stateResult, ownerResult] = await Promise.allSettled([window.api(`projects/${selected}/automation`), window.api('approvals')]);
    if (projectId !== selected || generation !== refreshGeneration) return;
    if (stateResult.status === 'fulfilled' && !stateResult.value.error) render(stateResult.value);
    const host = $('autonomous-development');
    const owner = ownerResult.status === 'fulfilled' ? ownerResult.value : {};
    const p = (owner.owner_controls || []).find(p => p.project === selected);
    if (!p) { host.textContent = 'Scoped development controls are unavailable from this backend.'; return; }
    Approvals.developmentControls(host,p,!owner.remote && !window.__monitor.S.overview.read_only,{
      summary:true,refresh:()=>selection===selectionRevision ? refresh() : Promise.resolve(),report:(message,error)=>{if(selection!==selectionRevision || projectId!==selected)return;const slot=$('development-status');D.text(slot,message);slot.className=error ? 'appr-status err' : 'appr-status';slot.hidden=false;},
    });
  }

  /// The Current Execution section, the project summary and the notice,
  /// all from the Bridge's own control summary (same facts as the MCP tools).
  function controls(s) {
    const c = s.control;
    if (!c) return;
    const cur = c.current_execution;
    const latest = c.latest_execution;
    const ex = cur || null;
    const ms = (ex || latest || {}).milestone;
    D.text($('ctl-milestone'), ms ? `${ms.label}${ms.title ? ` — ${ms.title}` : ''}` : 'No execution yet');
    const rows = [];
    if (ex) {
      rows.push(['Execution', ex.id], ['Status', ex.lifecycle], ['Objective', ex.objective || '(not stated)'],
        ['Started', R.fmtDateTime(ex.started_at)]);
      if (ex.held_reason) rows.push(['Held', ex.held_reason]);
    } else {
      rows.push(['Execution', 'None running']);
    }
    $('ctl-exec').replaceChildren(...rows.flatMap(([k, v]) => { const d = el('div'); d.append(el('dt', null, k), el('dd', null, v)); return [d]; }));
    const ov = window.__monitor.S.overview;
    const proj = ov && ov.projects.find((x) => x.id === projectId);
    const cfg = (proj && proj.config) || {};
    const sum = [
      ['Project', proj ? proj.name : projectId],
      ['Branch policy', cfg.branch || (cfg.allowed_branches && cfg.allowed_branches.join(', ')) || 'any'],
      ['Model / effort', `${cfg.model || 'default'} / ${cfg.effort || 'default'}`],
      ['Automation', c.automation_state],
      ['Current execution', ex ? ex.lifecycle : 'None'],
      ['Latest milestone', latest && latest.milestone ? `${latest.milestone.label}${latest.milestone.title ? ` — ${latest.milestone.title}` : ''}` : '—'],
      ['Latest execution', latest ? (latest.owner_cancelled ? 'cancelled (by owner)' : latest.lifecycle) : '—'],
      ['Latest independent review', c.latest_review || '—'],
      ['Next action', c.next_action],
    ];
    $('ctl-summary').replaceChildren(...sum.map(([k, v]) => { const d = el('div'); d.append(el('dt', null, k), el('dd', null, v)); return d; }));
    D.hide($('ctl-notice'), !c.notice);
    D.text($('ctl-notice'), c.notice || '');
  }

  function render(s) {
    controls(s);
    nextAssignment(s);
    const [label, status] = LABEL[s.state] || [s.state, null];
    D.pill($('automation-state'), label, status);
    $('automation-state').title = s.changed_by ? `${s.changed_by}, ${s.changed_at}` : '';
    D.hide($('auto-pause'), s.state !== 'enabled');
    D.hide($('auto-stop'), s.state === 'stopped');
    D.hide($('auto-resume'), s.state === 'enabled');
    const slot = D.slot($('tab-assignment'), 'planned', 'div');
    const p = s.planned_assignment;
    const sig = JSON.stringify([s.state, p, s.control, s.continuation]);
    if (sig === lastSig) return;
    lastSig = sig;
    proposal(slot, s);
    if (typeof Outcome !== 'undefined') Outcome.automation(s);
  }

  function nextAssignment(s) {
    const host=$('next-assignment-content');
    const p=s.planned_assignment, overview=window.__monitor.S.overview;
    if(s.project!==projectId)return;
    // A proposal waiting for the owner gets the primary action in the Current Task card; New Task becomes secondary.
    const waiting=awaitingApproval(p);
    D.hide($('approve-next-button'),!waiting);
    $('start-button').classList.toggle('primary',!waiting);
    const project=overview.projects.find(x=>x.id===s.project);
    const executionRow=p?.execution_id ? project?.executions.find(e=>e.id===p.execution_id) : null;
    const execution=executionRow ? {...executionRow,held_reason:s.control?.current_execution?.id===executionRow.id ? s.control.current_execution.held_reason : null} : null;
    const signature=JSON.stringify([s.project,s.state,waiting,p,s.continuation,execution]);
    if(host.dataset.sig===signature)return;
    host.dataset.sig=signature;
    const expanded=host.querySelector('details')?.open;
    host.replaceChildren();
    if(!p){host.append(el('p',null,'No next assignment has been published for this project.'));return;}
    const cont=s.continuation?.planned?.proposal_id===p.proposal_id ? s.continuation : {};
    const info=MonitorOutcome.nextAssignment(p,cont,execution);
    host.append(el('p','rn-next',p.objective || 'No objective was recorded.'),el('p','report',`Status: ${info.state}`));
    const facts=el('dl','appr-facts');
    for(const [label,text] of [['Why it was selected',info.reason],['Predecessor / review relationship',`${p.follows_execution_id || 'No predecessor recorded'} · ${String(p.continuation_kind || 'relationship not recorded').replace(/_/g,' ')} · ${String(p.review_outcome || 'review not recorded').replace(/_/g,' ')}${p.review_at ? ` at ${R.fmtDateTime(p.review_at)}` : ''}`],
      ['Expected accomplishment',p.objective || 'No expected accomplishment was recorded.'],['Acceptance criteria',p.acceptance_criteria || 'No acceptance criteria were recorded.'],['Launch blocker',info.blocker || 'None recorded.'],['Owner action',s.state!=='enabled' ? `Automation is ${s.state}; use the existing Resume control when appropriate.` : p.status==='planned' && ['assignment_approval','protected_operation','owner_judgment','owner_recovery'].includes(cont.blocked_by) ? 'Review the pending decision in Approvals.' : 'No owner action is recorded for this assignment.']]) {
      facts.append(el('dt',null,label),el('dd','report',text));
    }
    const full=el('details');full.open=!!expanded;full.append(el('summary',null,'View Full Instructions'),el('pre','detail prompt-text',p.assignment ?? 'The complete persisted assignment is unavailable.'));
    host.append(facts,full);
    const decide=approvalButtons(s,p);
    if(decide.length){const row=el('div','btn-row');row.append(...decide);host.append(el('p','report','This assignment is waiting for your approval. Approving starts it; rejecting starts nothing.'),row);}
    if(p.execution_id){const button=el('button','link','View submitted instructions in the launched execution');button.type='button';button.onclick=()=>{window.select(p.execution_id,true);window.showTab('assignment',true);};host.append(button);}
  }

  function proposal(slot, s) {
    const p = s.planned_assignment;
    const key = JSON.stringify([p, s.continuation, window.__monitor.S.overview.read_only, window.__monitor.S.overview.allow_launch]);
    if (slot.dataset.proposal === key) return;
    slot.dataset.proposal = key;
    if (!p) { slot.replaceChildren(); return; }
    slot.replaceChildren(promptBlock(`Next planned assignment (${p.status.replace(/_/g, ' ')})`, p.assignment, [
      ['Planned', R.fmtDateTime(p.at)],
      ['Batch cycle', p.cycle],
      ['Project', p.project], ['Branch', p.branch],
      ['Model · effort', `${p.model || 'default'} · ${p.effort || 'default'}`],
      ['Predecessor', p.follows_execution_id], ['Review', p.review_outcome],
      ['Continuation', p.continuation_kind],
      ['Milestone', [p.milestone_number, p.milestone_name].filter(x => x != null).join(' — ')],
      ['Correction findings', p.correction_reason], ['Required tests', p.tests_to_rerun],
      ['Authorization', s.continuation && s.continuation.authorization],
      ['Protected target', (p.scope || {}).protected_target],
      ['Owner authorization', (p.scope || {}).owner_authorization_id],
      ['Depends on decisions', ((p.scope || {}).depends_on_decisions || []).join(', ')],
      ['Excluded decisions', ((p.scope || {}).independent_of_decisions || []).join(', ')],
      ['Owner approval', p.approval && p.approval.state],
      ['Protected operations', ((p.scope || {}).protected_operations || []).join(', ') || 'none declared'],
      ['Launch blocked', s.continuation && s.continuation.planned && s.continuation.planned.launch_blocked_because],
      ['Starts automatically', p.starts_automatically ? `yes, under ${s.continuation && s.continuation.authority || 'project authorization'}` : 'no'],
      ['Objective', p.objective],
      ['Acceptance criteria', p.acceptance_criteria],
      ['Launched as', p.execution_id],
    ]));
    slot.append(...approvalButtons(s, p));
  }

  /// Whether [p] is a proposal waiting for the owner's approval that this view may decide.
  function awaitingApproval(p) {
    const o = window.__monitor.S.overview;
    return !!(p && p.proposal_id && p.status === 'planned' && p.approval && p.approval.state === 'pending' && !o.read_only && o.allow_launch);
  }

  /// Approve / Reject buttons for the pending proposal [p] (none when it is not awaiting approval).
  let decidingProposal = false;
  function approvalButtons(s, p) {
    const buttons = [];
    if (awaitingApproval(p)) {
      const display = (window.__monitor.S.overview.projects.find((x) => x.id === s.project)?.name) || s.project;
      const setLocked = (locked) => {
        for (const el of document.querySelectorAll('button[data-proposal-decision]')) el.disabled = locked;
      };
      for (const [outcome, label] of [['approve', 'Approve assignment'], ['reject', 'Reject assignment']]) {
        const button = R.el('button', outcome === 'approve' ? 'primary' : null, label);
        button.dataset.proposalDecision = outcome;
        button.addEventListener('click', async () => {
          if (decidingProposal) return;
          if (!window.confirm(`${label} for ${display}? ${outcome === 'approve' ? 'Approving starts it.' : 'Rejecting starts nothing.'} Review the full assignment shown here. Protected operations still need separate authorization.`)) return;
          decidingProposal = true;
          setLocked(true);
          try {
            const res = await fetch(`/monitor/api/projects/${encodeURIComponent(s.project)}/automation`, {
              method: 'POST', credentials: 'same-origin',
              headers: { 'Content-Type': 'application/json', 'X-Bridge-Monitor-Action': 'automation' },
              body: JSON.stringify({ confirm: s.project, action: `${outcome}_proposal`, proposal_id: p.proposal_id }),
            });
            let body = {};
            try { body = await res.json(); } catch (_) { /* non-JSON error body */ }
            const fallback = outcome === 'approve'
              ? (body.execution_id ? `Started ${body.execution_id}.` : (res.ok ? 'Approval recorded.' : `Request failed (${res.status}).`))
              : (res.ok ? 'Assignment rejected.' : `Request failed (${res.status}).`);
            Results.toast(body.error || body.launch_blocked_because || fallback);
          } catch (err) { Results.toast(`Decision could not be confirmed: ${err.message || err}`); }
          finally { decidingProposal = false; setLocked(false); refresh(); }
        });
        buttons.push(button);
      }
    }
    return buttons;
  }

  const TONE = { run: 's-run', ok: 's-completed', warn: 's-warn', err: 's-failed', neutral: 's-neutral' };

  /// The Development Automation summary: primary state, three indicators,
  /// the assignment, one line only when something needs attention, and the
  /// details on demand (the <details> element is kept, so its open state
  /// survives live updates; it is also remembered across reloads).
  function summary(o, p) {
    const box = $('auto-summary');
    D.hide(box, !p || !p.autonomy);
    if (!p || !p.autonomy) return;
    const s = MonitorStatus.classify(o, p, R.fmtDateTime);
    const sig = JSON.stringify(s);
    if (box.dataset.sig === sig) return;
    box.dataset.sig = sig;

    const st = $('auto-state');
    D.text(st, s.label);
    D.cls(st, `state ${TONE[s.tone] || 's-neutral'}`);
    D.text($('auto-cycles'), s.cycles);

    const list = $('auto-indicators');
    if (list.children.length !== s.indicators.length) {
      list.replaceChildren(...s.indicators.map(() => {
        const li = el('li');
        li.append(el('span', 'dot'), el('span', 'name'), el('span', 'value'), el('span', 'ind-note muted'));
        li.children[0].setAttribute('aria-hidden', 'true');
        return li;
      }));
    }
    s.indicators.forEach((ind, i) => {
      const li = list.children[i];
      li.setAttribute('aria-label', `${ind.name}: ${ind.value}`);
      D.cls(li.children[0], `dot t-${ind.tone}`);
      D.text(li.children[1], `${ind.name}:`);
      D.text(li.children[2], ind.value);
      D.cls(li.children[2], `value${ind.tone === 'err' ? ' v-err' : ''}`);
      D.text(li.children[3], ind.note || '');
    });
    const rv = $('auto-review');
    D.text(rv, s.review ? `ChatGPT review: ${s.review.text}` : '');
    D.cls(rv, `auto-review t-${s.review ? s.review.tone : 'neutral'}`);

    const att = $('auto-attention');
    D.hide(att, !s.attention);
    D.text(att, s.attention || '');
    D.cls(att, `auto-attention t-${s.attentionTone}`);

    D.text($('auto-assignment-heading'), s.assignment.heading);
    const title = $('auto-assignment-title');
    D.text(title, s.assignment.title);
    title.title = s.assignment.title;
    D.cls(title, `auto-assignment-title${s.assignment.empty ? ' is-empty' : ''}`);
    D.text($('auto-assignment-meta'), s.assignment.meta);
    D.hide($('auto-assignment-meta'), !s.assignment.meta);

    const dl = $('auto-details-list');
    dl.replaceChildren(...s.details.flatMap(([k, v]) => [el('dt', null, k), el('dd', null, v)]));
  }

  function rememberDetails() {
    const det = $('auto-details');
    try { det.open = localStorage.getItem('monitor.autoDetails') === 'open'; } catch (_) { /* private mode */ }
    det.addEventListener('toggle', () => {
      try { localStorage.setItem('monitor.autoDetails', det.open ? 'open' : 'closed'); } catch (_) { /* private mode */ }
    });
  }

  /// Called with every overview: refetches only when the state changed.
  function overview(o, pid) {
    const p = o.projects.find((x) => x.id === pid);
    summary(o, p);
    D.hide($('automation-bar'), !p || !p.automation);
    if (!p || !p.automation) return;
    const key = JSON.stringify([pid, p.automation, p.autonomy, p.integration && p.integration.continuation, o.owner_actions?.signature, o.read_only]);
    if (pid !== projectId || key !== overview.key) {
      if (pid !== projectId) {
        selectionRevision++;
        D.hide($('approve-next-button'), true);
        $('start-button').classList.add('primary');
        $('next-assignment-content').replaceChildren(el('p',null,'Loading this project’s recorded next assignment…'));
        delete $('next-assignment-content').dataset.sig;
        $('autonomous-development').replaceChildren();
        $('development-status').hidden = true;
      }
      projectId = pid;
      overview.key = key;
      refresh();
    }
  }

  async function act(action) {
    const text = {
      pause: `Pause automatic development for this project? The currently running Claude Code execution will continue and finish normally. No new autonomous tasks will start until automation is resumed.`,
      stop: `Stop automatic development for this project? The currently running Claude Code execution will continue and finish normally. No new autonomous tasks will start until automation is resumed.`,
      resume: `Resume automation for this project? This only allows future authorized work to start. It does not start a task, and cancelled executions are never restarted.`,
    }[action];
    if (acting || !window.confirm(text)) return;
    acting = true;
    for (const id of ['auto-pause', 'auto-stop', 'auto-resume']) $(id).disabled = true;
    try {
    const res = await fetch(`/monitor/api/projects/${projectId}/automation`, {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'Content-Type': 'application/json', 'X-Bridge-Monitor-Action': 'automation' },
      body: JSON.stringify({ action, confirm: projectId }),
    });
    const body = await res.json();
    // The state the Bridge confirms, not the click.
    Results.toast(res.ok ? `Automation is now ${body.state}` : `Failed: ${body.error}`);
    lastSig = null;
    refresh();
    } finally {
      acting = false;
      for (const id of ['auto-pause', 'auto-stop', 'auto-resume']) $(id).disabled = false;
    }
  }

  function init() {
    rememberDetails();
    $('auto-pause').addEventListener('click', () => act('pause'));
    $('auto-stop').addEventListener('click', () => act('stop'));
    $('auto-resume').addEventListener('click', () => act('resume'));
  }

  return { init, overview, proposal, showPrompt, refresh };
})();
