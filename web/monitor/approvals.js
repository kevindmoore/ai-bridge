// Owner Approval Center: pending owner decisions and history, with the
// owner's actions. Every state shown comes from the Bridge; an action is
// reported only after the Bridge confirms it.
'use strict';

const Approvals = (() => {
  let open = false;
  let data = null;
  let signature = null;
  let loading = false;
  let reloadPending = false;
  let ownerSignature = null;
  let statusKind = null;
  const el = D.el;

  function init() {
    $('approvals-button').addEventListener('click', () => show(!open));
    $('approvals-close').addEventListener('click', () => show(false));
    window.addEventListener('hashchange', fromHash);
    fromHash();
  }

  function fromHash() {
    const want = location.hash === '#approvals' || location.hash.startsWith('#approvals/');
    if (want !== open) show(want, false);
  }

  function show(on, setHash = true) {
    open = on;
    document.body.classList.toggle('approvals-mode', on);
    $('approvals-button').setAttribute('aria-pressed', String(on));
    if (setHash) {
      if (on) history.replaceState(null, '', '#approvals');
      else if (location.hash.startsWith('#approvals')) history.replaceState(null, '', location.pathname);
    }
    if (on) load();
  }

  /// The bridge overview: the badge, and a reload when any decision changed.
  function overview(o) {
    const od = o.owner_decisions;
    const n = (od ? od.pending : 0) + ((o.owner_actions || {}).pending_proposals || 0);
    const badge = $('approvals-badge');
    D.text(badge, n);
    D.hide(badge, !n);
    $('approvals-button').title = n ? `${n} owner decision(s) need you` : 'Owner approvals';
    if (od && od.signature !== signature) {
      signature = od.signature;
      if (open) load();
    }
    const os = o.owner_actions && o.owner_actions.signature;
    if (os && os !== ownerSignature) { ownerSignature = os; if (open) load(); }
    if (open) renderStats();
  }

  async function load() {
    if (loading) { reloadPending = true; return; }
    loading = true;
    try {
      data = await window.api('approvals');
      render();
    } catch (e) {
      status(`The Bridge did not answer: ${e.message}. The page tries again on the next update.`, true, 'connection');
    } finally {
      loading = false;
      if (reloadPending) { reloadPending = false; load(); }
    }
  }

  function status(msg, err, kind = 'action') {
    statusKind = kind;
    const s = $('approvals-status');
    D.text(s, msg || '');
    s.className = err ? 'appr-status err' : 'appr-status';
    D.hide(s, !msg);
  }

  function render() {
    if (statusKind === 'connection') status('');
    renderStats();
    list('appr-needs', data.needs_decision, 'Nothing needs your decision.');
    ownerControls();
    list('appr-history', data.history.slice(0, 30), 'No resolved decisions yet.');
  }

  function renderStats() {
    const host = $('appr-stats');
    host.textContent = '';
    const o = window.__monitor.S.overview;
    const running = o ? o.active_executions : [];
    const stat = (label, value) => {
      const d = el('div', 'appr-stat');
      d.append(el('div', 'appr-stat-v', value), el('div', 'appr-stat-l', label));
      host.append(d);
    };
    stat('Running now', running.length ? running.map((e) => `${e.project_id} · ${e.id}`).join(', ') : 'nothing');
    if (!data) return;
    stat('Needs my decision', data.needs_decision.length);
    const recent = data.history.filter((d) => d.resolution && d.resolution.at).length;
    stat('Resolved', recent);
  }

  function list(id, items, empty) {
    const host = $(id);
    const openIds = new Set([...host.querySelectorAll('details[open]')].map((d) => d.dataset.id));
    host.textContent = '';
    if (!items.length) { host.append(el('p', 'muted', empty)); return; }
    for (const d of items) host.append(card(d, openIds));
  }

  function when(iso) {
    if (!iso) return '—';
    const t = new Date(iso);
    return isNaN(t) ? iso : t.toLocaleString();
  }

  function row(dl, k, v) {
    if (v === undefined || v === null || v === '') return;
    dl.append(el('dt', null, k), el('dd', null, v));
  }

  function card(d, openIds) {
    const c = el('article', `appr-card cat-${d.category}${d.open ? '' : ' resolved'}`);
    const head = el('div', 'appr-head');
    head.append(el('h3', 'appr-title', d.title));
    const pill = el('span', `pill ${d.open ? (d.deferred ? 's-neutral' : 's-warn') : 's-ok'}`, d.state_label);
    head.append(pill);
    c.append(head);
    const kind = { judgment: 'Technical judgment', protected_operation: 'Protected operation' }[d.category] || d.category;
    c.append(el('div', 'appr-meta muted', `${d.project_name} · ${kind} · requested ${when(d.requested_at)}`));

    const dl = el('dl', 'appr-facts');
    row(dl, 'Proposed', d.operation);
    if (d.options.length) {
      const ul = el('ul', 'appr-options');
      for (const o of d.options) {
        const li = el('li', null, `${o.id}. ${o.label}`);
        if (o.recommended) li.append(el('span', 'pill s-ok appr-rec', 'recommended'));
        ul.append(li);
      }
      dl.append(el('dt', null, 'Options'));
      const dd = el('dd'); dd.append(ul); dl.append(dd);
    }
    row(dl, 'Depends on it', d.dependent_work);
    row(dl, 'Unrelated work', d.unrelated_work);
    row(dl, 'Notification', d.notification.state === 'reported_in_work_chat'
      ? `Reported in the Work chat ${when(d.notification.at)}` : d.notification.note);
    if (d.deferred) row(dl, 'Deferred', `${when(d.deferred.at)}${d.deferred.owner_action && d.deferred.owner_action.comment ? ` — ${d.deferred.owner_action.comment}` : ''}`);
    if (d.resolution) row(dl, 'Decision', `${d.resolution.decision || d.resolution.owner_action?.outcome || d.resolution.state} — ${d.resolution.by || ''}, ${when(d.resolution.at)}`);
    if (d.owner_authorization) row(dl, 'Authorization', `${d.owner_authorization.id}, granted ${when(d.owner_authorization.granted_at)}`);
    if (d.unresolved && d.open) row(dl, 'Waiting for', d.unresolved);
    c.append(dl);

    if (d.open && d.actions.length) c.append(actions(d));

    const more = el('details', 'appr-more');
    more.dataset.id = d.id;
    if (openIds.has(d.id)) more.open = true;
    more.append(el('summary', null, 'Details, evidence and history'));
    const why = el('div', 'appr-why');
    why.append(el('h4', null, 'Why it is needed (the review\'s rationale)'), el('p', 'appr-pre', d.why));
    if (d.open_issues && d.open_issues.length) {
      why.append(el('h4', null, 'Open issues'));
      const ul = el('ul'); for (const i of d.open_issues) ul.append(el('li', null, i)); why.append(ul);
    }
    const cons = el('dl', 'appr-facts');
    for (const [k, v] of Object.entries(d.consequences)) row(cons, `If you ${k}`, v);
    why.append(el('h4', null, 'Consequences'), cons);
    const diag = el('dl', 'appr-facts appr-diag');
    row(diag, 'Decision ID', d.id);
    row(diag, 'Execution', d.execution_id);
    row(diag, 'Kind / state', `${d.kind} / ${d.state}`);
    row(diag, 'Version', d.version);
    why.append(el('h4', null, 'Diagnostics'), diag);
    const hist = el('ol', 'appr-history');
    for (const h of d.history) {
      const a = h.owner_action;
      hist.append(el('li', null, `${when(h.at)} — ${h.state}${h.deferred ? ' (deferred)' : ''}${h.by ? ` — ${h.by}` : ''}${h.basis ? ` — ${h.basis}` : ''}${h.decision ? ` — ${h.decision}` : ''}${a && a.comment ? ` — “${a.comment}”` : ''}`));
    }
    why.append(el('h4', null, 'Audit history'), hist);
    more.append(why);
    c.append(more);
    return c;
  }

  function actions(d) {
    const box = el('div', 'appr-actions');
    const buttons = el('div', 'appr-buttons');
    const confirm = el('div', 'appr-confirm');
    confirm.hidden = true;
    for (const a of d.actions) {
      const b = el('button', `appr-btn o-${a.outcome}`, a.label);
      b.addEventListener('click', () => ask(d, a, confirm, buttons));
      buttons.append(b);
    }
    box.append(buttons, confirm);
    return box;
  }

  function ask(d, a, confirm, buttons) {
    confirm.textContent = '';
    confirm.hidden = false;
    buttons.hidden = true;
    confirm.append(el('div', 'appr-confirm-h', 'Confirm exactly this'), el('p', 'appr-confirm-t', a.confirmation));
    const note = el('textarea', 'appr-comment');
    note.placeholder = 'Optional comment (recorded with your decision)';
    note.maxLength = 1000;
    note.rows = 2;
    const go = el('button', `appr-btn o-${a.outcome}`, `Confirm: ${a.label}`);
    const cancel = el('button', 'appr-btn', 'Cancel');
    const msg = el('p', 'appr-msg');
    const bar = el('div', 'appr-buttons');
    bar.append(go, cancel);
    confirm.append(note, bar, msg);
    cancel.addEventListener('click', () => { confirm.hidden = true; buttons.hidden = false; });
    const requestId = `mon-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
    go.addEventListener('click', async () => {
      go.disabled = cancel.disabled = true;
      D.text(msg, 'Sending to the Bridge…');
      msg.className = 'appr-msg';
      try {
        const res = await fetch(`/monitor/api/approvals/${encodeURIComponent(d.project)}/${encodeURIComponent(d.id)}`, {
          method: 'POST',
          credentials: 'same-origin',
          headers: { 'Content-Type': 'application/json', 'X-Bridge-Monitor-Action': 'decision' },
          body: JSON.stringify({
            outcome: a.outcome, option: a.option, expected_version: d.version,
            confirmation: a.confirmation, comment: note.value, request_id: requestId,
          }),
        });
        const body = await res.json().catch(() => ({}));
        if (res.ok) {
          await load();
          status(`Recorded by the Bridge: “${body.decision.title}” is now ${body.decision.state_label}.`);
          return;
        }
        const why = body.error || `HTTP ${res.status}`;
        D.text(msg, res.status === 409
          ? `Not recorded: ${why}`
          : res.status === 401 ? 'Your session ended; sign in again.' : `Not recorded: ${why}`);
        msg.className = 'appr-msg err';
        if (res.status === 409) { cancel.disabled = false; setTimeout(load, 1500); }
        else { go.disabled = cancel.disabled = false; }
      } catch (e) {
        D.text(msg, `The Bridge could not be reached (${e.message}); nothing is known to be recorded. Try again.`);
        msg.className = 'appr-msg err';
        go.disabled = cancel.disabled = false;
      }
    });
  }

  async function ownerAction(project, payload, button, { refresh = load, report = status } = {}) {
    if (!window.confirm(payload.confirmation)) return;
    button.disabled = true;
    try {
      const response = await fetch(`/monitor/api/approvals/${encodeURIComponent(project)}/controls`, {
        method: 'POST', credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json', 'X-Bridge-Monitor-Action': 'decision' },
        body: JSON.stringify(payload),
      });
      const body = await response.json();
      await refresh();
      report(response.ok ? (body.execution_id ? `Launched ${body.execution_id}.` : body.launch_blocked_because ? `Approval recorded; launch blocked: ${body.launch_blocked_because}` : body.launch_state || 'Owner action recorded.') : `Not recorded: ${body.error || response.status}`, !response.ok);
    } catch (e) { report(`Result uncertain: ${e.message}. Refresh before retrying; the Bridge retains exact approval identity.`, true); }
    finally { button.disabled = false; }
  }

  // One owner scope editor, shared by Approvals and the selected project's Automation section.
  function developmentControls(host, p, writable, options = {}) {
    const au = p.autonomy || {}, effort = au.development_effort || {}, a = p.automation || {};
    D.slot(host, 'development-summary', 'div').replaceChildren();
    const editor = D.slot(host,'development-editor','div');
    const root = effort.root_execution_id || p.roots?.[0]?.id;
    const metadata = () => {
      const dl = el('dl','appr-facts development-metadata');dl.dataset.slot='scope-metadata';
      dl.dataset.signature=JSON.stringify([p.project,p.workspace,au.enabled,root,p.protected_exclusions,effort.scope,a.continuation,a.control?.notice]);
      row(dl,'Project / worktree',`${p.project} · ${p.workspace || 'Worktree unavailable'}`);
      row(dl,'Current mode',au.enabled ? 'Autonomous' : 'Manual');
      row(dl,'Root execution',root || 'No independently reviewed completed execution');
      const routineRow=el('div');routineRow.append(el('dt',null,'Operation boundary'));
      const routineValue=el('dd'), routine=el('details');routine.dataset.boundary='routine';routine.append(el('summary',null,effort.scope ? 'Existing permissions retained' : 'Existing routine-engineering baseline'),el('p',null,effort.scope || DevelopmentInstructions.routineScope));routineValue.append(routine);routineRow.append(routineValue);dl.append(routineRow);
      const protectedRow=el('div');protectedRow.append(el('dt',null,'Protected-operation exclusions'));
      const dd=el('dd'), exclusions=el('details');exclusions.dataset.boundary='protected';exclusions.append(el('summary',null,'Mandatory; separate approval required'),el('p',null,(p.protected_exclusions || []).join('; ')));dd.append(exclusions);protectedRow.append(dd);dl.append(protectedRow);
      row(dl,'Continuation',a.continuation?.state || 'No continuation recorded');
      const blocker=a.continuation?.planned?.launch_blocked_because || a.continuation?.blocked_because || (!p.workspace ? 'Project worktree is unavailable; activation is refused.' : null) || a.control?.notice;
      if(blocker)row(dl,'Blocker',blocker);
      return dl;
    };
    const currentMetadata=editor.querySelector('[data-slot="scope-metadata"]');
    if(currentMetadata) {
      const updated=metadata();
      if(currentMetadata.dataset.signature!==updated.dataset.signature) {
        for(const d of currentMetadata.querySelectorAll('details')) {
          const replacement=updated.querySelector(`details[data-boundary="${d.dataset.boundary}"]`);
          replacement.open=d.open;
        }
        const focused=document.activeElement.closest('details[data-boundary]');
        const focusBoundary=focused && currentMetadata.contains(focused) ? focused.dataset.boundary : null;
        currentMetadata.replaceWith(updated);
        if(focusBoundary)updated.querySelector(`details[data-boundary="${focusBoundary}"] summary`).focus();
      }
    }
    const sig = JSON.stringify([p.project,p.workspace,p.autonomy_version,p.roots,writable]);
    if (editor.dataset.sig === sig) return;
    editor.dataset.sig = sig;
    editor.replaceChildren();
    const scope=el('details','appr-more');scope.dataset.project=`scope:${p.project}`;scope.open=!!options.summary || !!options.expanded;
    scope.append(el('summary',null,au.enabled ? 'Update Scope' : 'Enable Autonomous Development'));
    const form=el(writable ? 'form' : 'div','appr-scope-form');
    const label=el('label',null,'Development Instructions'), instructions=el('textarea','development-instructions');
    instructions.rows=12;instructions.required=true;instructions.readOnly=!writable;
    instructions.placeholder='Describe the objective, routine work, validation, independent review and continuation, and safety boundaries.';
    instructions.value=DevelopmentInstructions.display(effort,p.roots?.[0]?.objective || '');
    label.append(instructions);form.append(label,metadata());
    if(!writable) {form.append(el('p','muted','Development authority is read-only here. Use the local Monitor on the Mac.'));scope.append(form);editor.append(scope);return;}
    const message=el('p','appr-msg err');message.hidden=true;message.setAttribute('role','alert');form.append(message);
    const enable=el('button','appr-btn',au.enabled ? 'Update Scope' : 'Enable Autonomous Development');enable.type='submit';enable.disabled=!root || !p.workspace;
    const submitOptions={refresh:options.refresh || load,report:options.report || status};
    form.append(enable);form.onsubmit=e=>{
      e.preventDefault();
      const mapped=DevelopmentInstructions.map(instructions.value,effort);
      if(mapped.error){D.text(message,mapped.error);message.hidden=false;instructions.focus();return;}
      message.hidden=true;
      ownerAction(p.project,{action:'enable_autonomy',...mapped,root_execution_id:root,expected_workspace:p.workspace,expected_version:p.autonomy_version,confirmation:`Enable scoped autonomy for ${p.project} from ${root}. Routine work only; protected operations remain excluded.`},enable,submitOptions);
    };
    scope.append(form);editor.append(scope);
    if(au.enabled) {const b=el('button','appr-btn','Disable Autonomous Development');b.type='button';b.onclick=()=>ownerAction(p.project,{action:'disable_autonomy',expected_version:p.autonomy_version,confirmation:`Disable autonomous development for ${p.project}. Running work is not stopped.`},b,submitOptions);editor.append(b);}
  }

  function ownerControls() {
    const host = $('appr-controls');
    const expanded = new Set([...host.querySelectorAll('details[open]')].map(d => d.dataset.project));
    host.replaceChildren();
    if (!data.owner_controls) { host.append(el('p', 'muted', 'Additional owner controls await backend activation. Existing decisions and Assignment approvals remain available.')); return; }
    const writable = !data.remote && !(window.__monitor.S.overview || {}).read_only;
    for (const p of data.owner_controls) {
      const card = el('article', 'appr-card');
      card.dataset.project = p.project;
      card.append(el('h3', 'appr-title', p.project_name));
      const a = p.automation || {}, au = p.autonomy || {}, effort = au.development_effort || {};
      const dl = el('dl', 'appr-facts');
      row(dl, 'Mode', a.batch?.status === 'active' ? 'Owner-finite batch authority' : au.enabled ? (effort.root_execution_id ? 'Scoped autonomous development' : 'Legacy project autonomy; no scoped effort recorded') : 'Manual; no per-cycle authority granted');
      row(dl, 'Automation', a.state);
      row(dl, 'Current execution', a.active_execution ? `${a.active_execution.id} (${a.active_execution.state})` : 'none running');
      row(dl, 'Root / workspace', effort.root_execution_id ? `${effort.root_execution_id} · ${effort.workspace}` : null);
      row(dl, 'Approved batch', a.batch ? `${a.batch.status}: ${a.batch.cycles_used} of ${a.batch.max_cycles} owner-selected cycles` : 'none');
      row(dl, 'Protected exclusions', (p.protected_exclusions || []).join('; '));
      row(dl, 'Per-task runtime', p.per_task_minutes == null ? 'Project-configured runtime' : `${p.per_task_minutes} minutes (existing owner setting)`);
      row(dl, 'Stop boundaries', 'Owner Pause/Stop, explicit goal completion, owner-finite batch scope, cancellation recovery and genuine protected-operation decisions. No arbitrary correction limit.');
      row(dl, 'Continuation', a.continuation ? `${a.continuation.state}${a.continuation.blocked_because ? `: ${a.continuation.blocked_because}` : ''}` : 'No reviewed predecessor');
      card.append(dl);
      const controls = el('button','appr-btn','Open project execution controls');controls.type='button';
      controls.onclick=()=>{show(false);const select=$('project-select');select.value=p.project;select.dispatchEvent(new Event('change'));if(a.active_execution?.id)window.select(a.active_execution.id,true);$('automation-card').scrollIntoView({block:'center'});};card.append(controls);
      const plan = a.planned_assignment;
      if (plan && plan.status === 'planned') {
        const proposed = el('details', 'appr-more'); proposed.dataset.project = `proposal:${p.project}`;
        proposed.open = expanded.has(proposed.dataset.project);
        proposed.append(el('summary', null, `Proposed assignment · ${plan.approval?.state || 'pending'} · ${plan.proposal_id}`));
        const details = el('dl', 'appr-facts');
        row(details, 'Predecessor', plan.follows_execution_id); row(details, 'Objective', plan.objective);
        row(details, 'Acceptance criteria', plan.acceptance_criteria); row(details, 'Scope and exclusions', JSON.stringify(plan.scope));
        row(details, 'Branch / workspace', `${plan.branch} · ${plan.workspace}`);
        row(details, 'Model / effort', `${plan.model} / ${plan.effort}`);
        row(details, 'Launch blocker', a.continuation?.planned?.launch_blocked_because || a.continuation?.blocked_because || 'none recorded');
        proposed.append(details, el('pre', 'detail prompt-text', plan.assignment));
        if (writable && plan.approval?.state === 'pending' && (data.allow_launch ?? (window.__monitor.S.overview || {}).allow_launch)) {
          for (const outcome of ['approve', 'reject']) {
            const button = el('button', 'appr-btn', outcome === 'approve' ? 'Approve exact assignment' : 'Reject assignment');button.type='button';
            button.onclick = () => {
              const action = `${outcome}_proposal`;
              ownerAction(p.project, {action, proposal_id:plan.proposal_id, confirmation:`${action} ${p.project} ${plan.proposal_id}`}, button);
            };
            proposed.append(button);
          }
        }
        card.append(proposed);
      }
      for(const grant of p.authorizations || []) {
        const d=el('details','appr-more');d.dataset.project=`grant:${p.project}:${grant.id}`;d.open=expanded.has(d.dataset.project);
        d.append(el('summary',null,`Authorization ${grant.id} · ${grant.state}`));
        const facts=el('dl','appr-facts');row(facts,'Scope',grant.scope);row(facts,'Target',grant.target);row(facts,'Operations',(grant.operations || []).join(', ') || `Exact decision ${grant.decision_id || ''}`);row(facts,'Approved plan SHA-256',grant.plan_sha256);d.append(facts);
        if(writable && grant.state === 'granted') {
          const b=el('button','appr-btn','Revoke authorization');b.type='button';b.onclick=()=>ownerAction(p.project,{action:'revoke_authorization',authorization_id:grant.id,expected_version:grant.version,confirmation:`Revoke ${p.project} ${grant.id}. Future dependent launches will be refused.`},b);d.append(b);
        }
        card.append(d);
      }
      const development = el('div');
      developmentControls(development,p,writable,{expanded:expanded.has(`scope:${p.project}`)});
      card.append(development);
      host.append(card);
    }
  }

  return { init, overview, developmentControls };
})();
