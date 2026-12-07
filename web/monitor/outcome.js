// Review & Next Action: the answer to "did the last execution succeed, did
// the independent review accept it, and what must happen next?". Four
// separate facts are shown and never merged: work performed (what the run
// did), evidence verified (what the Bridge checked), the independent review
// decision, and the corrections it asked for. A run that exited cleanly is
// never shown as accepted work. MonitorOutcome is pure (unit-tested with
// `node --test`); Outcome patches the DOM.
'use strict';

const MonitorOutcome = (() => {
  const REVIEW = {
    not_reviewed: 'Awaiting independent review',
    reviewed: 'Reviewed',
    needs_correction: 'Needs correction',
    not_tracked: 'Not tracked (finished before review tracking)',
    not_finished: 'Not finished',
  };

  /// First sentence of an issue, for the collapsed line.
  function headlineOf(text) {
    const t = String(text || '').trim();
    const m = t.match(/^(.{20,160}?[.:;])(\s|$)/);
    return m ? m[1] : (t.length > 160 ? `${t.slice(0, 157)}…` : t);
  }

  /// "Independent review found two issues requiring attention."
  function issuesTitle(n) {
    const words = ['no', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine'];
    const w = n < words.length ? words[n] : String(n);
    return `Independent review found ${w} issue${n === 1 ? '' : 's'} requiring attention.`;
  }

  /// The overall outcome, in the order of the questions an owner asks.
  /// Returns { tone, label, next, facts: [[key, value]] }.
  function summarize({ lifecycle, ownerCancelled, review, decision, tests, files, engineering, continuation, health, automation, outcome, verification, changeScope, postReview, successor, historical, disposition, errors }) {
    const live = ['queued', 'running', 'finalizing'].includes(lifecycle);
    const status = review || 'not_reviewed';
    const met = decision && decision.acceptance_met;
    const issues = (decision && decision.open_issues) || [];
    const exec = ownerCancelled ? 'Cancelled by the owner'
      : { completed: 'Completed', failed: 'Failed', cancelled: 'Cancelled', running: 'Running', queued: 'Queued', finalizing: 'Finalizing' }[lifecycle] || String(lifecycle || '—');
    const work = [];
    if (tests && tests.latest_cases) {
      work.push(`${tests.latest_cases.passed} passed, ${tests.latest_cases.failed} failed${tests.latest_cases.skipped ? `, ${tests.latest_cases.skipped} skipped` : ''} in the latest test run`);
    }
    if (files != null) work.push(`${files} file${files === 1 ? '' : 's'} changed`);
    const evidence = engineering && engineering.total
      ? `${engineering.completed} of ${engineering.total} steps verified by evidence`
        + (tests && tests.unresolved_failures ? ` · ${tests.unresolved_failures} test failure(s) without a later verified pass` : '')
      : (tests && tests.unresolved_failures ? `${tests.unresolved_failures} test failure(s) without a later verified pass` : 'No Bridge-verified steps recorded');
    const rejected = !live && outcome === 'valid_rejected_experiment';
    const reviewText = live ? 'Pending until execution finishes'
      : rejected ? 'Investigation accepted; hypothesis rejected'
      : status === 'reviewed' ? (met === true ? 'Accepted' : met === false ? 'Reviewed, not accepted' : 'Reviewed')
      : REVIEW[status] || status;
    let tone = 'neutral';
    let label = exec;
    let next;
    if (live) {
      tone = 'running'; label = exec;
      next = 'The run is in progress. Independent review starts after it finishes.';
    } else if (ownerCancelled) {
      tone = 'cancelled';
      next = 'Cancelled by the owner. It does not restart on its own; recovery needs your explicit authorization.';
    } else if (lifecycle === 'failed') {
      tone = 'failed';
      next = 'The run failed. Review its errors; a new task needs the owner or an authorized plan.';
    } else if (lifecycle === 'cancelled') {
      tone = 'cancelled';
      next = 'The run was cancelled. It is not restarted automatically; the next task needs the owner or an authorized plan.';
    } else if (rejected) {
      label = 'Experiment evaluated and rejected';
      next = 'Continue with a different evidence-backed approach when authorized.';
    } else if (status === 'needs_correction') {
      tone = 'warn'; label = 'Needs correction';
      next = continuation && continuation.state === 'launched' ? 'The authorized correction was launched.'
        : continuation && continuation.planned ? 'Inspect the complete correction proposal and its authorization before launch.'
        : 'Prepare a correction from the recorded findings. ChatGPT must produce the proposal before it can launch.';
    } else if (status === 'reviewed' && met === true) {
      tone = 'completed'; label = 'Accepted';
      next = continuation && continuation.state === 'launched' ? 'The authorized next assignment was launched.'
        : continuation && ['authorized', 'ready'].includes(continuation.state) ? 'The next assignment is authorized.'
        : 'Accepted. The existing ChatGPT Work chat must publish the next assignment under the current authority.';
    } else if (status === 'reviewed' && met === false) {
      label = 'Reviewed; acceptance not met';
      next = 'Waiting for independent experiment or defect classification. Unmet product acceptance alone does not establish a defect.';
    } else if (status === 'reviewed') {
      tone = 'neutral'; label = 'Reviewed';
      next = 'ChatGPT recorded a review without an acceptance verdict. The next step needs the owner.';
    } else if (status === 'not_tracked') {
      next = 'This run finished before review tracking; no independent decision exists.';
    } else if (status !== 'not_reviewed') {
      next = `Review status: ${REVIEW[status] || status}.`;
    } else {
      tone = 'warn'; label = 'Awaiting review';
      next = health && health.needs_owner_action && health.recommended_action
        ? health.recommended_action
        : 'Waiting for the independent ChatGPT review.';
    }
    if (!live) {
      const c = continuation || {};
      const post = postReview || {};
      if (successor || c.successor) {
        const id = successor ? successor.id : c.successor;
        const state = successor && successor.lifecycle;
        next = state === 'running' ? `Running authorized successor ${id}.`
          : state === 'queued' ? `Successor ${id} is queued${successor.held_reason ? ` and held: ${successor.held_reason}` : '; it has not started'}.${automation && automation !== 'enabled' ? ` Automation is ${automation}.` : ''}`
          : state ? `Successor ${id} is ${state}. Select it to see its own results.`
          : `Authorized successor ${id} was launched; its current state is not available here.`;
      } else if (ownerCancelled) { /* Recovery text above is authoritative. */ }
      else if (automation && automation !== 'enabled') next = `Automation is ${automation}. ${c.blocked_because || post.reason || 'No successor will launch automatically.'}`;
      else if (post.state === 'goal_completed') next = 'Completed development objective.';
      else if (historical) next = 'Historical execution. New work is governed by the current project review and continuation policy.';
      else if (c.blocked_by === 'assignment_approval' || (c.planned && c.planned.needs_user_confirmation && !c.blocked_by)) next = 'Approve proposed assignment through the existing proposal controls.';
      else if (['owner_judgment', 'protected_operation', 'owner_recovery'].includes(c.blocked_by) || post.state === 'waiting_for_owner') next = `Waiting for owner decision. ${c.blocked_because || post.reason || ''}`;
      else if (c.blocked_because) next = `Blocked: ${c.blocked_because}`;
      else if (c.state === 'ready') next = 'Continue previous work: the durable assignment is authorized and ready to launch.';
      else if (post.state === 'awaiting_next_action') next = `${status === 'needs_correction' ? 'Prepare correction' : 'Continue previous work'}: the existing ChatGPT Work chat must publish the complete next assignment. ${post.authority_note || ''}`;
      if (c.planned && c.planned.launch_blocked_because && !next.includes(c.planned.launch_blocked_because)) next += ` ${c.planned.launch_blocked_because}`;
    }
    const corrections = live ? null : issues.length || (status === 'needs_correction' || met === false ? 0 : null);
    const facts = [
      ['Work performed', [exec, ...work].join(' · ')],
      ['Evidence verified', evidence],
      ['Independent review', reviewText],
      ['Milestone acceptance', live ? 'Pending review' : met === true ? 'Met (independent review)' : met === false ? 'Not met (independent review)' : 'Not recorded'],
      ...(rejected ? [['Candidate baseline', disposition && disposition.candidate_disposition === 'isolated' ? 'Failed candidate isolated; previous implementation preserved' : 'Previous implementation restored and preserved']] : []),
      ['Functional improvement', rejected ? 'Not demonstrated' : 'Not separately recorded; acceptance alone does not prove improvement'],
      ['Production changes', changeScope ? (changeScope.production_changed === true ? 'Observed in retained changes' : changeScope.production_changed === false ? 'No retained production changes' : 'Not recorded') : 'Not recorded'],
      ['Evidence completeness', live ? 'Still being collected' : !verification || verification.evidence_finalized !== true ? 'Missing or incomplete finalized evidence' : `Retained check records: ${verification.checks_passed ?? 0} passed; ${verification.checks_failed ?? 0} failed; ${verification.checks_unknown ?? 0} unknown. Failure history is separate from current unresolved issues.`],
      ['Current evidence issues', live ? 'Pending finalized evidence' : errors && typeof errors.active_unresolved === 'number' && typeof errors.unverified === 'number' ? `${errors.active_unresolved} unresolved; ${errors.unverified} unverified; ${errors.corrected_and_verified ?? 0} corrected and verified (history)` : 'Not recorded'],
      ['Corrections', corrections == null ? (live ? '—' : 'none requested')
        : met === true ? `${corrections} issue${corrections === 1 ? '' : 's'} noted with the acceptance`
        : `${corrections} open issue${corrections === 1 ? '' : 's'}`],
    ];
    return { tone, label, next, facts, issues };
  }

  function explain({ objective, result, lifecycle, decision, outcome }) {
    const facts = Object.fromEntries(result.facts);
    const accepted = decision?.acceptance_met === true;
    const meaning = outcome === 'valid_rejected_experiment'
      ? 'The investigation was valid, but this candidate did not meet its adoption criteria. Product improvement was not demonstrated.'
      : (decision?.status === 'needs_correction' || outcome === 'defective_work') ? 'The recorded defects need correction before this work can be accepted. Product improvement has not been established.'
      : accepted ? 'The agreed engineering criteria were accepted. Application improvement has not been separately recorded.'
      : 'An accepted application improvement has not been established for this execution.';
    return [
      ['What Claude was trying to do', objective || 'No development objective was recorded for this execution.'],
      ['What happened and was verified', `${facts['Work performed']}. ${facts['Evidence verified']}. Current evidence: ${facts['Current evidence issues']}.`],
      ['What ChatGPT decided', ['queued','running','finalizing'].includes(lifecycle) ? 'Independent review is pending until this execution finishes.' : `${facts['Independent review']}. ${decision?.note ? headlineOf(decision.note) : 'No reviewer explanation was recorded.'}`],
      ['What this means for the project', meaning],
    ];
  }

  function handoff({ execution = {}, review = {}, delivery = {}, plan, continuation = {}, successor, automation, historical }) {
    const stages = delivery.stages || [];
    const find = id => stages.find(s => s.id === id);
    const localRequest=review.chatgpt_handoff?.kind === 'review_request' && !review.chatgpt_handoff.report_of ? find('delivered') : null;
    const receipt = [find('webhook'),localRequest].find(s => s?.state === 'done');
    const reviewed = ['reviewed','needs_correction'].includes(review.status);
    const actualPlan = plan && plan.follows_execution_id === execution.id ? plan : null;
    const eligible = !!actualPlan?.proposal_id && continuation.predecessor === execution.id && continuation.planned?.proposal_id === actualPlan.proposal_id && (!actualPlan.review_at || actualPlan.review_at === review.decision?.at) && continuation.authorized === true && continuation.planned?.eligible === true;
    const approval = actualPlan?.approval?.state === 'approved' ? actualPlan.approval : null;
    const timeline = [
      { label:'Execution completed', at:execution.finished_at || null, observed:!!execution.finished_at },
      { label:'Event delivered', at:receipt?.at || null, observed:!!receipt, detail:'Delivery is receipt only; it does not prove independent review.' },
      { label:'ChatGPT review recorded', at:reviewed ? review.decision?.at || null : null, observed:reviewed },
      { label:'Next action proposed', at:actualPlan?.at || null, observed:!!actualPlan },
      { label:'Authorized', at:eligible ? approval?.at || null : null, observed:eligible || !!successor?.started_at, detail:eligible && !approval ? 'Eligible under existing authority; the eligibility time was not recorded.' : approval && !eligible && !successor?.started_at ? 'Proposal approval is recorded, but all launch gates have not cleared.' : null },
      { label:'Claude launched', at:successor?.started_at || null, observed:!!successor?.started_at },
    ];
    const reason = continuation.planned?.launch_blocked_because || continuation.blocked_because;
    let label, detail = '', since;
    if (successor?.lifecycle === 'running' || successor?.lifecycle === 'finalizing') { label='Running';since=successor.started_at;detail=`Successor ${successor.id} has started.`; }
    else if (successor?.lifecycle === 'queued') { label=successor.held_reason ? 'Blocked' : 'Authorized and queued';detail=successor.held_reason || 'The successor is queued; no process start is recorded yet.';since=successor.created_at; }
    else if (successor) { label=`Successor ${successor.lifecycle || 'state unavailable'}`;detail='Select the successor to see its own results.';since=successor.finished_at || successor.started_at; }
    else if (execution.lifecycle === 'running' || execution.lifecycle === 'finalizing') {label='Running';detail='Completion and independent review are still pending.';since=execution.started_at;}
    else if (historical) {label='Historical execution';detail='This timeline belongs to the selected execution. Next Assignment shows the current project proposal.';}
    else if (review.post_review?.state === 'goal_completed') {label='Development objective completed';detail=review.post_review.reason || 'The reviewer explicitly recorded completion of the development objective.';}
    else if (automation && automation !== 'enabled') {label='Blocked';detail=`Automation is ${automation}. Resume it through the existing project controls when appropriate.`;}

    else if (execution.lifecycle === 'queued') {label='Authorized and queued';detail='This execution is queued; a process start is not recorded.';since=execution.created_at;}
    else if (execution.lifecycle === 'cancelled' || execution.owner_cancelled) {label='Blocked';detail='Cancelled work is not recovered automatically. Owner-authorized recovery is required.';}
    else if (!reviewed && find('webhook')?.state === 'failed') {label='Blocked';detail=find('webhook').detail || delivery.blocker || 'Completion delivery failed; inspect the existing delivery controls. The operation remains recoverable.';since=execution.finished_at;}
    else if (!reviewed) {label=receipt || find('claimed')?.state === 'done' ? 'Waiting for independent review' : 'Waiting for completion delivery';detail=delivery.blocker || 'No independent review decision has been recorded.';since=receipt?.at || execution.finished_at;}
    else if (review.post_review?.state === 'waiting_for_owner' || reason && !actualPlan) {label=['owner_judgment','protected_operation','owner_recovery','assignment_approval'].includes(continuation.blocked_by) || review.post_review?.state === 'waiting_for_owner' ? 'Waiting for authorization' : 'Blocked';detail=reason || review.post_review.reason || 'An owner decision is required.';since=review.decision?.at;}
    else if (!actualPlan) {label='Preparing next assignment';detail='Waiting for ChatGPT to publish a complete next assignment or explicit outcome. No proposal or generation activity is recorded.';since=review.decision?.at;}
    else if (reason) {label=['assignment_approval','protected_operation','owner_judgment'].includes(continuation.blocked_by) ? 'Waiting for authorization' : 'Blocked';detail=reason;since=actualPlan.at;}
    else {label=eligible ? 'Authorized; waiting to launch' : 'Waiting for authorization';detail=eligible ? 'The published assignment is eligible, but no successor start is recorded.' : 'An eligible authorization has not been verified for this proposal.';since=actualPlan.at;}
    const recordedTimes=[since,...timeline.filter(stage=>stage.observed).map(stage=>stage.at)].filter(at=>at && Number.isFinite(Date.parse(at))).sort((a,b)=>Date.parse(a)-Date.parse(b));
    return { timeline,label,detail,since:recordedTimes.at(-1) || null };
  }

  function nextAssignment(plan, continuation = {}, execution) {
    if (!plan) return null;
    let state=plan.status === 'planned' ? 'Proposed' : plan.status;
    if (plan.status === 'launched') state=execution?.held_reason ? 'Blocked' : execution?.lifecycle || 'Launch recorded; current execution state unavailable';
    else if (plan.status === 'planned') state=continuation.planned?.launch_blocked_because ? 'Blocked' : plan.proposal_id && continuation.predecessor === plan.follows_execution_id && continuation.planned?.proposal_id === plan.proposal_id && continuation.authorized && continuation.planned?.eligible ? 'Authorized' : 'Proposed';
    return { state, reason:plan.correction_reason || (plan.continuation_kind === 'correction' ? 'Corrective relationship recorded; no selection explanation was provided.' : 'No selection explanation was recorded.'),
      blocker:execution?.held_reason || (plan.status === 'planned' ? continuation.planned?.launch_blocked_because || continuation.blocked_because : null) || null };
  }

  return { summarize, issuesTitle, headlineOf, explain, handoff, nextAssignment };
})();

if (typeof module !== 'undefined') module.exports = MonitorOutcome;

const Outcome = (() => {
  const $ = (id) => document.getElementById(id);
  const O = MonitorOutcome;
  const reports = new Map();
  const prompts = new Map();
  const cache = new Map(); // execution id -> last review response
  const automationStatus = new Map(); // project id -> current proposal and gates

  async function prepareCorrection(id, project) {
    const button = $('rn-prepare');
    const host = $('rn-preparation');
    button.disabled = true;
    try {
      const response = await fetch(`/monitor/api/executions/${encodeURIComponent(id)}/correction?project=${encodeURIComponent(project)}`, { credentials: 'same-origin' });
      const data = await response.json();
      const m = window.__monitor.S;
      if (m.execId !== id || m.projectId !== project) return;
      host.hidden = false;
      host.replaceChildren(R.el('p', 'report', data.error || data.reason));
      if (data.chatgpt_request) {
        host.append(R.el('pre', 'detail prompt-text', data.chatgpt_request));
        const copy = R.el('button', 'small', 'Copy ChatGPT request');
        copy.type = 'button';
        copy.onclick = () => Results.copy(data.chatgpt_request, 'ChatGPT request copied');
        host.append(copy);
      }
      if (data.proposal) Automation.refresh();
    } catch (err) {
      const m = window.__monitor.S;
      if (m.execId === id && m.projectId === project) {
        host.hidden = false;
        host.replaceChildren(R.el('p', 'report', `Correction preparation could not be checked: ${err.message || err}`));
      }
    } finally { button.disabled = false; }
  }

  function issueRow(text) {
    const li = R.el('li', 'rn-issue');
    li.append(R.el('p', 'report', String(text)));
    return li;
  }

  function sync() {
    const host = $('review-next');
    if (!host) return;
    const m = window.__monitor && window.__monitor.S;
    const s = m && m.summary;
    if (!s || !m.execId) { host.hidden = true; return; }
    const rv = cache.get(m.execId) || null;
    if (s.execution.id !== m.execId || (rv && ((rv.execution_id && rv.execution_id !== m.execId) || (rv.project && rv.project !== m.projectId)))) { host.hidden = true; return; }
    const ov = m.overview;
    const proj = ov && (ov.projects || []).find((p) => p.executions.some((e) => e.id === m.execId));
    const row = proj && proj.executions.find((e) => e.id === m.execId);
    const lifecycle = s.execution.lifecycle;
    const live = ['queued', 'running', 'finalizing'].includes(lifecycle);
    if (!live && !rv) { host.hidden = true; return; }
    const decision = rv && rv.decision;
    const status = proj && automationStatus.get(proj.id);
    const cont = rv && rv.continuation || (status && status.continuation && status.continuation.predecessor === m.execId ? status.continuation : null);
    const out = O.summarize({
      lifecycle,
      ownerCancelled: !!(row && row.owner_cancelled),
      review: live ? 'not_finished' : rv.status,
      errors: rv && rv.digest && rv.digest.errors, outcome: rv && rv.engineering_outcome, disposition: rv && rv.review_disposition, verification: rv && rv.verification, changeScope: rv && rv.change_scope,
      postReview: rv && rv.post_review, successor: rv && rv.successor, historical: (rv && rv.current_predecessor === false) || (rv && rv.current_predecessor == null && !live && proj && proj.control && proj.control.latest_execution && proj.control.latest_execution.id !== m.execId),
      decision,
      tests: s.progress && s.progress.tests,
      files: s.metrics && s.metrics.files_changed != null ? s.metrics.files_changed : (m.files && Array.isArray(m.files.files) ? m.files.files.length : null),
      engineering: s.engineering,
      continuation: cont,
      health: proj && proj.integration && proj.integration.health && proj.integration.health.execution_id === m.execId ? proj.integration.health : null,
      automation: proj && proj.control && proj.control.automation_state,
    });
    host.hidden = false;
    D.text($('rn-selected'), `Selected execution: ${m.execId}`);
    D.pill($('rn-state'), out.label, out.tone);
    D.text($('rn-next'), out.next);
    const explanations=O.explain({objective:prompts.get(m.execId)?.objective || row?.objective,result:out,lifecycle,decision,outcome:rv?.engineering_outcome});
    const prose=$('rn-explanations');
    const proseSig=JSON.stringify(explanations);
    if(prose.dataset.sig!==proseSig){prose.dataset.sig=proseSig;prose.replaceChildren(...explanations.map(([title,text])=>{const d=R.el('div');d.append(R.el('dt',null,title),R.el('dd','report',text));return d;}));}
    const relatedSuccessor=rv?.successor && proj?.executions.find(e=>e.id===rv.successor.id);
    const timelinePlan=status?.planned_assignment;
    const handoff=O.handoff({execution:{...s.execution,owner_cancelled:row?.owner_cancelled},review:rv || {},delivery:s.delivery || {},plan:timelinePlan,continuation:cont || {},
      successor:rv?.successor ? {...rv.successor,...relatedSuccessor} : null,automation:proj?.control?.automation_state,historical:rv?.current_predecessor===false});
    D.text($('rn-handoff-stage'),handoff.label);D.text($('rn-handoff-reason'),handoff.detail);
    $('rn-wait').dataset.since=handoff.since || '';tick();
    const stageRow=x=>{const li=R.el('li');li.append(R.el('strong',null,x.label),R.el('span',null,x.observed ? x.at ? R.fmtDateTime(x.at) : 'Observed; timestamp not recorded' : 'Not recorded'));
      if(x.detail)li.append(R.el('p','muted small',x.detail));return li;};
    D.keyed($('rn-timeline'),handoff.timeline,x=>x.label,stageRow);

    if (!live && decision && decision.at) out.facts.push(['Reviewed at', `${R.fmtDateTime(decision.at)} by ${decision.by || 'ChatGPT'}`]);
    const dl = $('rn-facts');
    const sig = JSON.stringify([out.facts, decision && decision.at, decision && decision.by]);
    if (dl.dataset.sig !== sig) {
      dl.dataset.sig = sig;
      dl.replaceChildren(...out.facts.map(([k, v]) => { const x = R.el('div'); x.append(R.el('dt', '', k), R.el('dd', '', v)); return x; }));
    }
    const issues = live ? [] : out.issues;
    D.hide($('rn-issues-box'), !issues.length);
    if (issues.length) {
      D.text($('rn-issues-h'), decision && decision.acceptance_met === true
        ? `Accepted, with ${issues.length} issue${issues.length === 1 ? '' : 's'} noted by the reviewer.`
        : O.issuesTitle(issues.length));
      D.keyed($('rn-issues'), issues.map((t) => ({ t: String(t) })), (x) => x.t, (x) => issueRow(x.t));
    }
    const note = !live && decision && decision.note;
    D.text($('rn-summary'), note ? `Independent reviewer: ${O.headlineOf(note)}` : live ? 'Independent review is pending. Execution progress is not an acceptance verdict.' : 'No independent reviewer explanation recorded.');
    const digest = rv && rv.digest;
    const limits = live ? [] : [
      ...((digest && digest.open_items) || []).map((x) => `${String(x.classification || 'Unverified').replace(/_/g, ' ')}: ${x.title}`),
      ...(digest && digest.errors && digest.errors.unverified ? [`${digest.errors.unverified} unverified evidence item(s); inspect Tests & evidence.`] : []),
      ...(decision && decision.architecture_concerns ? ['Independent reviewer recorded architecture concerns; see the full explanation.'] : []),
    ];
    D.hide($('rn-limitations-box'), !limits.length);
    $('rn-limitations').replaceChildren(...limits.map((x) => R.el('li', '', x)));
    const claim = reports.get(m.execId);
    D.hide($('rn-claims-box'), !claim);
    D.text($('rn-claims'), claim || '');
    const openEvidence = (tab) => {
      showTab(tab, true);
      const button = document.querySelector(`#tabs button[data-tab="${tab}"]`);
      if (button) { button.scrollIntoView({ block: 'center' }); button.focus(); }
    };
    for (const [id, tab] of [['rn-tests', 'tests'], ['rn-files', 'files'], ['rn-results', 'results']]) $(id).onclick = () => openEvidence(tab);
    D.hide($('rn-note-box'), !note || live);
    D.text($('rn-note'), note || '');
    const plan = status && status.planned_assignment;
    const samePlan = plan && plan.follows_execution_id === m.execId;
    const proposalHost = $('rn-proposal');
    D.hide(proposalHost, !samePlan);
    if (samePlan) {
      if (!proposalHost.firstChild) {
        const button = R.el('button', 'link', 'Review proposed assignment'); button.type = 'button';
        button.onclick = () => openEvidence('assignment'); proposalHost.append(button);
      }
    }
    else { proposalHost.replaceChildren(); delete proposalHost.dataset.proposal; }
    const canPrepare = !live && rv && rv.status === 'needs_correction' && cont &&
      cont.predecessor === m.execId && !cont.successor && !(proj && proj.active_execution) && !samePlan;
    D.hide($('rn-correction'), !canPrepare);
    $('rn-prepare').onclick = canPrepare ? () => prepareCorrection(m.execId, proj.id) : null;
    D.text($('rn-scope'), live ? '' : 'This is the recorded independent review. Execution success and accepted improvement are separate.');
  }

  /// Called with each fetched review (results or review endpoint).
  function render(rv) {
    const id = window.__monitor && window.__monitor.S.execId;
    if (rv && id && (!rv.execution_id || rv.execution_id === id) && (!rv.project || rv.project === window.__monitor.S.projectId)) cache.set(id, rv);
    sync();
  }

  /// A new selection forgets what was known about any review: it is shown
  /// again only after its own fetch returns (never a stale decision).
  function reset() { cache.clear(); reports.clear(); prompts.clear(); const h = $('review-next'); if (h) h.hidden = true; const p = $('rn-preparation'); if (p) { p.replaceChildren(); p.hidden = true; } }

  function automation(s) {
    automationStatus.set(s.project, s);
    sync();
    const m = window.__monitor.S;
    if (m.projectId === s.project && cache.has(m.execId)) refreshReview();
  }

  function report(r, id) { if (id !== window.__monitor.S.execId) return; if (r && r.text) reports.set(id, r.text); sync(); }

  function tick() {
    const element=$('rn-wait');if(!element)return;
    const at=Date.parse(element.dataset.since);
    D.text(element,Number.isFinite(at) ? `Last recorded stage: ${UI.ago(element.dataset.since)}. This is elapsed time, not proof of progress.` : 'Waiting duration is not recorded.');
  }

  function prompt(p) {
    const m=window.__monitor.S;
    if(p.execution_id!==m.execId || p.project!==m.projectId)return;
    prompts.set(p.execution_id,p);sync();
  }

  return { render, sync, reset, automation, report, tick, prompt };
})();
