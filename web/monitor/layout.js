// Page structure driven only by overview data: project header, Current Task,
// the compact all-projects list, the execution history, project-scoped and
// global notifications, and the Start Task workflow. No project is named
// here; every label comes from the configuration the Bridge reports.
'use strict';

const Layout = (() => {
  const $ = (id) => document.getElementById(id);
  const { el } = R;
  const ACTIVE = ['queued', 'running', 'finalizing'];
  const DISMISS_KEY = 'monitor.dismissedNotices';
  let lastSummary = { id: null, at: 0 };
  let extractedFor = null;
  let draftFor = null; // The project whose Start Task draft is kept.
  let bridgeUp = true;
  let startBusy = false;
  let taskTypes = null;
  let taskChoiceManual = false;
  let taskRequestGeneration = 0;
  let reasonFor = null;
  let startFor = null; // The project the open Start Task dialog belongs to.

  const STATE_CLASS = { enabled: 's-completed', paused: 's-finalizing', stopped: 's-neutral' };
  const REVIEW_LABEL = {
    reviewed: 'Reviewed', needs_correction: 'Needs correction', not_reviewed: 'Awaiting review',
    not_tracked: 'Not tracked', not_finished: 'Not finished',
  };

  const S = () => window.__monitor.S;
  const project = (o, id) => (o.projects || []).find((p) => p.id === id);

  function dismissed() {
    try { return new Set(JSON.parse(localStorage.getItem(DISMISS_KEY) || '[]')); } catch (_) { return new Set(); }
  }
  function dismiss(id) {
    try {
      const list = [...dismissed(), id].slice(-300);
      localStorage.setItem(DISMISS_KEY, JSON.stringify(list));
      // One dismissal for both the banner and the panel.
      if (id.startsWith('review:')) {
        const key = 'monitor.dismissedCompletions';
        const old = JSON.parse(localStorage.getItem(key) || '[]');
        localStorage.setItem(key, JSON.stringify([...old, id.slice(7)].slice(-200)));
      }
    } catch (_) { /* Private mode: it returns after a reload. */ }
  }

  function chip(text, cls) {
    const li = el('li', `chip${cls ? ` ${cls}` : ''}`, text);
    return li;
  }

  function msLabel(ex) {
    const m = ex && ex.milestone;
    if (!m || !m.label || m.label === ex.id) return null;
    return `${m.label}${m.title ? ` — ${m.title}` : ''}`;
  }

  function dur(ms) { return R.fmtDur(Math.max(0, ms)); }

  function testsText(t) {
    if (!t || (t.passed == null && t.failed == null)) return '—';
    return `${t.passed ?? 0} passed${t.failed ? `, ${t.failed} failed` : ''}`;
  }

  // ---------- header ----------
  function header(p) {
    const c = p.control || {};
    const cfg = p.config || {};
    D.text($('ph-name'), p.name);
    const state = c.automation_state || (p.automation && p.automation.state) || 'unknown';
    const chips = [
      chip(cfg.branch ? `Branch ${cfg.branch}` : (cfg.allowed_branches || []).length ? `Branches ${cfg.allowed_branches.join(', ')}` : 'Any branch', 'chip-plain'),
      chip(`Automation ${state}`, `chip-state ${STATE_CLASS[state] || 's-neutral'}`),
      chip(`${cfg.model || 'default model'} · ${cfg.effort || 'default effort'}`, 'chip-plain'),
    ];
    const cur = c.current_execution || c.latest_execution;
    const ms = msLabel(cur);
    if (ms) chips.push(chip(ms, 'chip-plain'));
    const ev = p.integration && p.integration.subscription;
    if (ev && ev !== 'subscribed') chips.push(chip(ev === 'expired' ? 'Events: subscription expired' : 'Events: not subscribed', 'chip-plain'));
    const hl = p.integration && p.integration.health;
    if (hl && hl.needs_owner_action) chips.push(chip('Completion not delivered to ChatGPT', 'chip-state s-finalizing'));
    const sig = chips.map((x) => x.className + x.textContent).join('|');
    const host = $('ph-chips');
    if (host.dataset.sig !== sig) { host.dataset.sig = sig; host.replaceChildren(...chips); }
    $('ph-chips').title = cfg.path || '';
    // The objective is shown once, in Current Task (not repeated here).
    D.text($('ph-task'), '');
  }

  // ---------- event integration (diagnostics) ----------
  function integration(p) {
    const i = p.integration;
    if (!i) return;
    const at = (v) => (v ? R.fmtDateTime(v) : '—');
    const sub = {
      subscribed: i.last_delivery
        ? 'Subscribed (a delivery was received by ChatGPT)'
        : 'Subscribed; no event has been delivered yet, so receipt is unverified',
      expired: 'Subscription expired; ChatGPT must renew it',
      not_configured: 'No MCP Events subscription for this project',
    }[i.subscription] || i.subscription;
    const le = i.last_event;
    const lr = i.last_review;
    const h = i.health;
    const DELIVERY = {
      evidence_not_final: 'Evidence not final yet',
      not_recorded: 'No delivery record',
      no_subscription: 'Not sent: no subscription for this project',
      not_targeted: 'Not sent: published before the current subscription',
      pending: 'Being delivered (retrying)',
      failed: 'FAILED',
      not_sent: 'Not sent (subscription ended or expired)',
      receipt_confirmed: 'Received by ChatGPT\'s endpoint (receipt only)',
    };
    const rows = [
      ...(h ? [
        ['Latest completion', `…${String(h.execution_id).slice(-8)} · ${h.event_id}`],
        ['Event published', h.publication === 'published' ? 'Yes (recorded by the Bridge)' : 'Waiting for final evidence'],
        ['Delivery', DELIVERY[h.delivery] || h.delivery],
        ['Read by ChatGPT', h.read_by_chatgpt_at ? at(h.read_by_chatgpt_at) : 'not read'],
        ['Independent review', REVIEW_LABEL[h.review] || h.review],
        ['Owner report', h.owner_report === 'reported_by_chatgpt' ? `ChatGPT reported it${h.owner_report_at ? ` · ${at(h.owner_report_at)}` : ''}` : 'none recorded'],
      ] : []),
      ['Subscription', i.subscription === 'subscribed' && i.subscription_expires_at ? `${sub}; renew before ${at(i.subscription_expires_at)}` : sub],
      ['Last event published', le ? `${at(le.published_at)} · …${String(le.execution_id).slice(-8)} · sent to ${le.subscriptions_targeted} subscription${le.subscriptions_targeted === 1 ? '' : 's'}` : 'none'],
      ['Last delivery to ChatGPT', i.last_delivery ? `${at(i.last_delivery.at)} (HTTP ${i.last_delivery.http_status}; receipt only${i.last_delivery.by_active_subscription ? '' : '; by a previous subscription, not the current one'})` : 'none'],
      ['Delivery state', i.last_failure
        ? `${i.last_failure.state === 'failed' ? 'FAILED' : 'Retrying'} after ${i.last_failure.attempts} attempt${i.last_failure.attempts === 1 ? '' : 's'}${i.last_failure.http_status ? ` (HTTP ${i.last_failure.http_status})` : ''}${i.last_failure.next_attempt_at ? `; next attempt ${at(i.last_failure.next_attempt_at)}` : ''}`
        : i.deliveries_not_sent ? `${i.deliveries_not_sent} not sent (subscription ended or expired)` : i.last_event ? 'no failure recorded' : '—'],
      ['Last event read by ChatGPT', at(i.last_acknowledged_at)],
      ['Last review recorded', lr ? `${lr.status}${lr.acceptance_met == null ? '' : lr.acceptance_met ? ', acceptance met' : ', acceptance not met'} · ${at(lr.at)}` : 'none'],
      ['Continuation', i.continuation ? `${i.continuation.state}${i.continuation.blocked_because ? `: ${i.continuation.blocked_because}` : ''}` : '—'],
      ['Last delivery error', i.last_delivery_error || 'none'],
    ];
    const sig = JSON.stringify(rows);
    const host = $('int-list');
    if (host.dataset.sig !== sig) {
      host.dataset.sig = sig;
      host.replaceChildren(...rows.map(([k, v]) => { const d = el('div'); d.append(el('dt', null, k), el('dd', null, v)); return d; }));
    }
    D.text($('int-note'), h && h.recommended_action ? `Recommended: ${h.recommended_action}` : i.subscription === 'not_configured'
      ? 'Events are not subscribed: finished work is still reviewable through get_pending_handoff, but nothing wakes ChatGPT automatically for this project.'
      : 'Only observed evidence is shown; "delivered" is ChatGPT\'s endpoint answering, not a review or a phone notification.');
  }

  // ---------- Current Task ----------
  function currentTask(o, p) {
    const c = p.control || {};
    const cur = c.current_execution;
    const latest = c.latest_execution;
    const show = cur || latest;
    const state = c.automation_state || 'enabled';
    D.hide($('ct-empty'), !!show);
    D.hide($('ct-body'), !show);
    const det = $('exec-details');
    D.hide(det, !show);
    // Open while a task runs; a finished one shows the compact outcome and
    // keeps the lifecycle detail one click away (unless the user chose).
    const key = show ? show.id : '';
    if (det.dataset.for !== key) { det.dataset.for = key; delete det.dataset.touched; }
    if (!det.dataset.touched) det.open = !!cur;
    D.text($('exec-details-hint'), cur ? '' : '(lifecycle, milestones, evidence, updates)');
    if (show) {
      const title = $('ct-title');
      D.text(title, show.objective || msLabel(show) || show.id);
      if (title.dataset.for !== show.id) { title.dataset.for = show.id; title.classList.add('clamped'); $('ct-more').setAttribute('aria-expanded', 'false'); D.text($('ct-more'), 'Show full objective'); }
      // Offer the full text only when it is actually cut off.
      D.hide($('ct-more'), title.classList.contains('clamped') ? title.scrollHeight <= title.clientHeight + 1 : false);
      D.text($('ct-milestone'), [msLabel(show), show.id.slice(-12)].filter(Boolean).join(' · '));
      D.pill($('ct-state'), show.owner_cancelled ? 'cancelled by owner' : show.lifecycle, show.owner_cancelled ? 'cancelled' : show.state);
      D.text($('ct-started'), show.started_at ? R.fmtDateTime(show.started_at) : 'not started');
      D.text($('ct-elapsed'), elapsed(show));
      const row = (p.executions || []).find((e) => e.id === show.id) || {};
      D.text($('ct-review'), cur ? 'Not finished' : row.review_status === 'reviewed' && row.acceptance_met != null ? (row.acceptance_met ? 'Accepted' : 'Reviewed, not accepted') : REVIEW_LABEL[row.review_status] || '—');
      const sum = S().summary;
      const act = sum && sum.execution && sum.execution.id === show.id && sum.activity;
      D.text($('ct-activity'), cur
        ? (act && act.title) || 'Waiting for the first event…'
        : show.finished_at ? `Finished ${UI.ago(show.finished_at)}` : '—');
      const blocker = show.held_reason
        || (!cur && show.owner_cancelled ? 'Cancelled by the owner. Recovery requires explicit authorization; it will not restart on its own.' : '');
      D.text($('ct-blocker'), blocker);
      D.hide($('ct-blocker'), !blocker);
    } else {
      D.pill($('ct-state'), 'Idle', 'cancelled');
      D.hide($('ct-blocker'), true);
      D.hide($('ct-stale'), true);
    }
    // Controls: the Bridge stays the authority; these only explain it.
    const start = $('start-button');
    let note = '';
    let canStart = true;
    if (!o.allow_launch) { canStart = false; note = o.read_only ? 'This is a read-only view.' : 'Starting tasks from the dashboard is disabled (monitor.allow_launch).'; }
    else if (cur) { canStart = false; note = 'A task is already running for this project; only one task runs per working directory.'; }
    else if (state !== 'enabled') { canStart = false; note = `Automation is ${state}, so the Bridge will not start a task. Use Resume Automation (it starts nothing by itself), then New Task.`; }
    start.disabled = !canStart || startBusy;
    D.text($('ct-note'), note);
    const stop = $('stop-button');
    const allowStop = !!o.allow_stop;
    D.hide(stop, !cur);
    stop.disabled = !allowStop || !!S().stopBusy;
    stop.title = allowStop ? '' : 'Stopping from the dashboard is disabled (monitor.allow_stop).';
    S().stopTarget = cur ? cur.id : null;
    const detBtn = $('details-button');
    D.hide(detBtn, !show);
    detBtn.dataset.exec = show ? show.id : '';
    $('projects-overview').dataset.state = state;
  }

  function elapsed(ex) {
    if (!ex.started_at) return '—';
    const end = ex.finished_at ? new Date(ex.finished_at) : new Date();
    return dur(end - new Date(ex.started_at));
  }

  function tick() {
    if(typeof Outcome !== 'undefined')Outcome.tick();
    const o = S().overview;
    if (!o) return;
    const p = project(o, S().projectId);
    const cur = p && p.control && p.control.current_execution;
    if (cur) D.text($('ct-elapsed'), elapsed(cur));
    // A running task whose live feed went quiet is flagged, never shown as
    // if progress were known.
    // Only the feed of this very execution can show that it went quiet.
    const quiet = lastSummary.id === (cur && cur.id) && Date.now() - lastSummary.at > 20000;
    const stale = !!cur && (!bridgeUp || quiet);
    D.text($('ct-stale'), !bridgeUp
      ? 'The connection to the Bridge was lost; what you see may be out of date. Reconnecting…'
      : 'No live update for over 20 seconds; the task may be waiting on a long tool call. Elapsed time is shown, not progress.');
    D.hide($('ct-stale'), !stale);
  }

  // ---------- project list ----------
  function projectList(o) {
    const items = o.projects.map((p) => {
      const c = p.control || {};
      const state = c.automation_state || 'unknown';
      const latest = c.latest_execution;
      const li = el('li');
      const b = el('button', `po-item${p.id === S().projectId ? ' selected' : ''}`);
      b.type = 'button';
      b.dataset.project = p.id;
      if (p.id === S().projectId) b.setAttribute('aria-current', 'true');
      const top = el('span', 'po-top');
      top.append(el('strong', null, p.name), el('span', `pill ${STATE_CLASS[state] || 's-neutral'}`, state));
      const bits = [
        c.current_execution ? `Running: ${msLabel(c.current_execution) || c.current_execution.lifecycle}` : 'No task running',
        latest ? `Latest: ${msLabel(latest) || latest.lifecycle}` : 'No history',
        c.latest_review ? `Review: ${REVIEW_LABEL[c.latest_review] || c.latest_review}` : null,
      ].filter(Boolean);
      b.append(top, el('span', 'po-line muted', bits.join(' · ')), el('span', 'po-next', c.next_action || ''));
      li.append(b);
      return li;
    });
    const host = $('projects-list');
    const sig = items.map((x) => x.innerHTML).join('|');
    if (host.dataset.sig !== sig) { host.dataset.sig = sig; host.replaceChildren(...items); }
    D.text($('po-count'), `(${o.projects.length})`);
  }

  // ---------- history ----------
  function history(o, p) {
    const rows = (p.executions || []).map((e) => {
      const li = el('li');
      const b = el('button', `h-row${e.id === S().execId ? ' selected' : ''}`);
      b.type = 'button';
      b.dataset.exec = e.id;
      if (e.id === S().execId) b.setAttribute('aria-current', 'true');
      const live = ACTIVE.includes(e.state);
      const when = e.finished_at ? `Finished ${R.fmtDateTime(e.finished_at)}` : live ? `Started ${R.fmtDateTime(e.started_at || e.created_at)}` : R.fmtDateTime(e.created_at);
      const top = el('span', 'h-top');
      top.append(
        el('strong', 'h-ms', msLabel(e) || `…${e.id.slice(-8)}`),
        el('span', `pill ${R.statusClass(e.owner_cancelled ? 'cancelled' : e.state)}`, e.owner_cancelled ? 'cancelled by owner' : e.lifecycle),
      );
      b.append(top);
      if (e.objective) b.append(el('span', 'h-obj', e.objective));
      const facts = el('span', 'h-facts muted');
      const bits = [when];
      if (!live) {
        bits.push(`Review: ${REVIEW_LABEL[e.review_status] || '—'}`);
        if (e.acceptance_met != null) bits.push(e.acceptance_met ? 'Acceptance met' : 'Acceptance not met');
        bits.push(`Tests: ${testsText(e.tests)}`);
        if (e.unresolved_errors) bits.push(`${e.unresolved_errors} unresolved error${e.unresolved_errors === 1 ? '' : 's'}`);
      }
      facts.textContent = bits.join(' · ');
      b.append(facts);
      li.append(b);
      return li;
    });
    const host = $('history');
    const sig = rows.map((x) => x.innerHTML + (x.firstChild.className)).join('|');
    if (host.dataset.sig !== sig) { host.dataset.sig = sig; host.replaceChildren(...rows); }
    D.hide($('history-empty'), rows.length > 0);
  }

  // ---------- notifications ----------
  function notices(o) {
    const gone = dismissed();
    const list = [];
    for (const item of o.awaiting_review || []) {
      const p = project(o, item.project_id);
      list.push({
        id: `review:${item.execution_id}`, project: item.project_id, name: p ? p.name : item.project_id,
        text: `finished (${item.final_state}) and is ready for independent review`, exec: item.execution_id,
      });
    }
    for (const p of o.projects) {
      const l = p.control && p.control.latest_execution;
      if (!l || !(l.owner_cancelled || ['failed', 'interrupted'].includes(l.lifecycle))) continue;
      list.push({
        id: `end:${l.id}`, project: p.id, name: p.name, exec: l.id,
        text: l.owner_cancelled ? 'execution cancelled by owner (recovery needs authorization)' : `execution ${l.lifecycle}`,
      });
    }
    return list.map((n) => ({ ...n, gone: gone.has(n.id), here: n.project === S().projectId }));
  }

  function renderNotices(o) {
    const all = notices(o);
    const others = all.filter((n) => !n.gone && !n.here);
    const badge = $('notif-badge');
    D.text(badge, others.length);
    D.hide(badge, others.length === 0);
    const host = $('notif-list');
    const rows = all.map((n) => {
      const li = el('li', `notif${n.gone ? ' read' : ''}`);
      li.append(el('strong', 'notif-project', n.name), el('span', null, ` ${n.text}`));
      if (n.here) li.append(el('span', 'chip chip-plain', 'this project'));
      const open = el('button', 'small', 'Open');
      open.type = 'button';
      open.dataset.openProject = n.project;
      open.dataset.openExec = n.exec;
      li.append(open);
      if (!n.gone) {
        const d = el('button', 'small', 'Dismiss');
        d.type = 'button';
        d.dataset.dismiss = n.id;
        li.append(d);
      }
      return li;
    });
    const sig = rows.map((r) => r.textContent).join('|');
    if (host.dataset.sig !== sig) { host.dataset.sig = sig; host.replaceChildren(...rows); }
    if (!rows.length) host.replaceChildren(el('li', 'muted', 'No notifications.'));
    return all;
  }

  // ---------- Start Task ----------
  async function openStart() {
    const o = S().overview;
    const p = o && project(o, S().projectId);
    if (!p || startBusy) return;
    startFor = p.id;
    const cfg = p.config || {};
    // A draft is kept until it is started or the project changes.
    if (draftFor !== p.id) { $('start-form').reset(); draftFor = p.id; extractedFor = null; taskChoiceManual = false; reasonFor = null; }
    showStep(1);
    for (const id of ['assignment', 'objective', 'criteria', 'reason', 'number']) fieldError(`st-${id}`, '');
    $('st-full-assignment').open = false;
    D.text($('st-project'), p.name);
    D.text($('st-dir'), cfg.path || '—');
    D.text($('st-branch'), cfg.branch || (cfg.allowed_branches || []).join(', ') || 'any (no branch policy)');
    D.text($('st-model'), `${cfg.model || 'default'} · ${cfg.effort || 'default'}`);
    const previous = $('st-follows').value;
    const generation = ++taskRequestGeneration;
    taskTypes = null;
    $('st-next').disabled = true;
    $('st-confirm').disabled = true;
    $('st-type-details').open = false;
    $('st-follows').replaceChildren();
    D.text($('st-action'), 'Checking project review…');
    D.text($('st-action-note'), '');
    D.hide($('st-correction-row'), true);
    D.text($('st-error'), '');
    D.hide($('st-error'), true);
    $('start-modal').hidden = false;
    for (const id of ['topbar-root', 'app']) { const n = $(id); if (n) n.inert = true; }
    $('st-assignment').focus();
    try {
      const state = await window.api(`projects/${p.id}/automation`);
      if (startFor !== p.id || generation !== taskRequestGeneration) return;
      if (!state.task_types || state.project !== p.id) throw new Error('The Bridge did not return valid task types.');
      taskTypes = state.task_types;
      D.text($('st-branch'), taskTypes.target?.branch || 'unknown');
      for (const type of taskTypes.options) {
        const option = new Option(type.label, type.value);
        option.disabled = !type.allowed;
        $('st-follows').append(option);
      }
      const keep = taskChoiceManual && taskTypes.options.some(x => x.value === previous && x.allowed);
      if (!keep) taskChoiceManual = false;
      $('st-follows').value = keep ? previous : taskTypes.suggested;
      syncTaskType();
    } catch (err) {
      if (startFor === p.id && generation === taskRequestGeneration) {
        D.text($('st-action'), 'Task type unavailable');
        fail(`Could not check the project review state: ${err.message || err}`);
      }
    }
  }

  function closeStart() {
    // A launch in flight keeps its dialog so its result is never hidden.
    if (startBusy) return;
    const was = !$('start-modal').hidden;
    $('start-modal').hidden = true;
    startFor = null;
    ++taskRequestGeneration;
    for (const id of ['topbar-root', 'app']) { const n = $(id); if (n) n.inert = false; }
    if (was) $('start-button').focus();
  }

  function showStep(n) {
    D.hide($('st-step1'), n !== 1);
    D.hide($('st-step2'), n !== 2);
    D.hide($('st-action'), n === 2);
    D.hide($('st-action-note'), n === 2);
    D.hide(document.querySelector('.st-facts'), n === 2);
    D.hide($('st-back'), n !== 2);
    D.hide($('st-confirm'), n !== 2);
    D.hide($('st-next'), n !== 1);
    D.hide($('st-error'), true);
  }

  function formValues() {
    const v = (id) => $(id).value.trim();
    const follow = v('st-follows');
    const [kind, execId] = follow ? follow.split(':') : [];
    const num = v('st-number');
    return {
      assignment: v('st-assignment'), objective: v('st-objective'), acceptance_criteria: v('st-criteria'),
      milestone_number: num === '' ? undefined : Number(num), milestone_name: v('st-name') || undefined,
      follows_execution_id: execId, continuation_kind: kind, correction_reason: kind === 'correction' ? v('st-reason') : undefined,
      expected_review_at: execId ? selectedTaskType()?.review_at : undefined,
      confirm_workspace: taskTypes?.target?.workspace,
      confirm_branch: taskTypes?.target?.branch,
      confirm_relationship: follow || 'new',
    };
  }

  function selectedTaskType() {
    return taskTypes && taskTypes.options.find(x => x.value === $('st-follows').value);
  }

  function syncTaskType() {
    const type = selectedTaskType();
    if (!type) return;
    D.text($('st-action'), `${taskChoiceManual ? 'Selected action' : 'Suggested action'}: ${type.label}`);
    D.text($('st-action-note'), type.blocked_because || type.explanation);
    $('st-next').disabled = !type.allowed;
    syncStartButton();
    D.hide($('st-correction-row'), type.kind !== 'correction');
    if (type.kind === 'correction' && reasonFor !== `${type.value}|${type.review_at}`) {
      $('st-reason').value = type.correction_reason || '';
      reasonFor = `${type.value}|${type.review_at}`;
    }
    if (!$('st-step2').hidden) reviewSummary();
  }

  function reviewSummary() {
    const v = formValues();
    const p = project(S().overview, startFor);
    const type = selectedTaskType();
    syncStartButton();
    const rows = [['Project', `${p.name} (${p.id})`], ['Directory', v.confirm_workspace || '—'], ['Branch', v.confirm_branch || 'unknown'],
      ['Model · effort', $('st-model').textContent],
      ...((v.milestone_number !== undefined || v.milestone_name) ? [['Milestone', [v.milestone_number, v.milestone_name].filter((x) => x !== undefined).join(' — ')]] : []),
      ['Task type', type ? type.label : 'Unavailable'],
      ...(v.follows_execution_id ? [['Predecessor', v.follows_execution_id]] : [])];
    $('st-review').replaceChildren(...rows.flatMap(([k, val]) => [el('dt', null, k), el('dd', null, val)]));
  }

  function fieldError(id, message) {
    const input = $(id);
    const error = $(`${id}-error`);
    D.text(error, message);
    D.hide(error, !message);
    if (message) input.setAttribute('aria-invalid', 'true');
    else input.removeAttribute('aria-invalid');
  }

  function syncStartButton() {
    const v = formValues();
    const objectiveError = v.objective.length < 5 ? 'State the objective (at least 5 characters).' : '';
    const criteriaError = v.acceptance_criteria.length < 5 ? 'Add measurable acceptance criteria (at least 5 characters).' : '';
    const numberError = v.milestone_number !== undefined && (!Number.isInteger(v.milestone_number) || v.milestone_number < 0) ? 'The milestone number must be a whole number, or empty.' : '';
    const reasonError = v.continuation_kind === 'correction' && (v.correction_reason || '').length < 20 ? 'Describe the verified failures (at least 20 characters), or choose Start new task for unrelated work.' : '';
    fieldError('st-number', numberError);
    fieldError('st-reason', reasonError);
    fieldError('st-objective', objectiveError);
    fieldError('st-criteria', criteriaError);
    $('st-confirm').disabled = startBusy || !selectedTaskType()?.allowed || !!objectiveError || !!criteriaError
      || v.assignment.length < 20
      || !!numberError || !!reasonError;
  }

  function validTaskType() {
    const type = selectedTaskType();
    if (!type || !type.allowed) { fail(type && type.blocked_because || 'Wait for the Bridge to check the project review state.'); return false; }
    if (type.kind === 'correction' && $('st-reason').value.trim().length < 20) {
      $('st-type-details').open = true;
      $('st-reason').focus();
      fail('The review has no complete correction findings. Add the verified failures or choose Start new task for unrelated work.', 'st-reason');
      return false;
    }
    return true;
  }

  function fail(msg, field) {
    if (field) { fieldError(field, msg); $(field).focus(); $(field).scrollIntoView({ block: 'nearest' }); return; }
    D.text($('st-error'), msg);
    D.hide($('st-error'), false);
    $('st-error').scrollIntoView({ block: 'nearest' });
  }

  function extractedSummary() {
    const v = formValues();
    $('st-extracted').replaceChildren(...[
      ['Objective', v.objective || 'Please complete the missing objective.'],
      ['Acceptance criteria', v.acceptance_criteria || 'Please complete the missing acceptance criteria.'],
    ].flatMap(([key, value]) => [el('dt', null, key), el('dd', 'report', value)]));
  }

  function review() {
    if (!validTaskType()) return;
    const v = formValues();
    if (v.assignment.length < 20) return fail('Enter the complete assignment (at least 20 characters).', 'st-assignment');
    if (extractedFor !== v.assignment) {
      const suggested = AssignmentDraft.extract(v.assignment);
      $('st-objective').value = suggested.objective;
      $('st-criteria').value = suggested.acceptance_criteria;
      extractedFor = v.assignment;
      D.text($('st-extraction-note'), suggested.missing.length
        ? `Complete only the missing information: ${suggested.missing.map((k) => k === 'objective' ? 'objective' : 'acceptance criteria').join(' and ')}. ${suggested.missing.map((k) => suggested.reasons?.[k]).filter(Boolean).join(' ')}`
        : 'Objective and acceptance criteria were suggested from the assignment. Review or edit them before starting.');
    }
    if (v.milestone_number !== undefined && (!Number.isInteger(v.milestone_number) || v.milestone_number < 0)) return fail('The milestone number must be a whole number, or empty.', 'st-number');
    reviewSummary();
    D.text($('st-assignment-preview'), v.assignment);
    extractedSummary();
    $('st-full-assignment').open = false;
    $('st-details').open = $('st-objective').value.trim().length < 5 || $('st-criteria').value.trim().length < 5;
    showStep(2);
    ($('st-objective').value.trim().length < 5 ? $('st-objective') : $('st-criteria').value.trim().length < 5 ? $('st-criteria') : $('st-confirm')).focus();
  }

  async function submit() {
    if (startBusy || !startFor) return; // Duplicate clicks start nothing.
    if (!validTaskType()) return;
    const v = formValues();
    if (v.objective.length < 5) { $('st-details').open = true; $('st-objective').focus(); return fail('State the objective (at least 5 characters).', 'st-objective'); }
    if (v.acceptance_criteria.length < 5) { $('st-details').open = true; $('st-criteria').focus(); return fail('Add measurable acceptance criteria (at least 5 characters).', 'st-criteria'); }
    const id = startFor;
    startBusy = true;
    $('st-confirm').disabled = true;
    $('start-button').disabled = true;
    D.text($('st-confirm'), 'Starting…');
    try {
      const res = await fetch(`/monitor/api/projects/${id}/tasks`, {
        method: 'POST', credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json', 'X-Bridge-Monitor-Action': 'launch' },
        body: JSON.stringify({ ...v, confirm: id }),
      });
      const body = await res.json().catch(() => ({}));
      if (!res.ok) {
        // The Bridge's own reason, shown as-is; nothing was started.
        showStep(2);
        return fail(body.error || `The Bridge refused the request (${res.status}). No task was started.`);
      }
      startBusy = false;
      draftFor = null;
      closeStart();
      Results.toast(`Started ${body.execution_id}. Automation is ${body.automation_state || 'unchanged'}.`);
      if (S().projectId === id && body.execution_id) window.select(body.execution_id, false);
    } catch (err) {
      fail(`Could not reach the Bridge (${err.message || err}). Check Advanced Diagnostics; the task may not have started.`);
    } finally {
      startBusy = false;
      syncStartButton();
      D.text($('st-confirm'), 'Start task');
      const o = S().overview;
      if (o) overview(o, S().projectId);
    }
  }

  // ---------- entry points ----------
  function overview(o, projectId) {
    const p = project(o, projectId);
    if (!p) return;
    header(p);
    integration(p);
    currentTask(o, p);
    projectList(o);
    history(o, p);
    renderNotices(o);
    tick();
  }

  function init() {
    $('exec-details').querySelector('summary').addEventListener('click', () => { $('exec-details').dataset.touched = '1'; });
    // The clamp depends on width and fonts: re-measure when they change.
    if (window.ResizeObserver) new ResizeObserver(() => { const t = $('ct-title'); if (t.classList.contains('clamped') && $('ct-body').offsetParent) D.hide($('ct-more'), t.scrollHeight <= t.clientHeight + 1); }).observe($('ct-title'));
    $('ct-more').addEventListener('click', () => {
      const t = $('ct-title');
      const open = t.classList.toggle('clamped') === false;
      $('ct-more').setAttribute('aria-expanded', String(open));
      D.text($('ct-more'), open ? 'Show less' : 'Show full objective');
    });
    $('start-button').addEventListener('click', openStart);
    $('approve-next-button').addEventListener('click', () => {
      const card = $('next-assignment');
      card.scrollIntoView({ block: 'start', behavior: 'smooth' });
      const approve = card.querySelector('button.primary');
      if (approve) approve.focus({ preventScroll: true });
    });
    $('st-cancel').addEventListener('click', closeStart);
    for (const id of ['st-objective', 'st-criteria']) $(id).addEventListener('input', () => { extractedSummary(); reviewSummary(); });
    $('st-details').addEventListener('toggle', () => D.hide($('st-extracted'), $('st-details').open));
    for (const id of ['st-assignment', 'st-reason', 'st-number']) $(id).addEventListener('input', () => { fieldError(id, ''); if (!$('st-step2').hidden) reviewSummary(); });
    $('st-back').addEventListener('click', () => showStep(1));
    $('st-confirm').addEventListener('click', submit);
    $('start-form').addEventListener('submit', (e) => { e.preventDefault(); if (!$('st-step1').hidden) review(); else submit(); });
    $('st-follows').addEventListener('change', () => { taskChoiceManual = true; syncTaskType(); });
    for (const id of ['st-name']) $(id).addEventListener('input', () => { if (!$('st-step2').hidden) reviewSummary(); });
    $('start-modal').addEventListener('keydown', (e) => {
      if (e.key === 'Escape') { closeStart(); return; }
      if (e.key !== 'Tab') return;
      const f = [...$('start-modal').querySelectorAll('button, input, textarea, select, summary')].filter((x) => !x.disabled && x.offsetParent);
      if (!f.length) return;
      const first = f[0], last = f[f.length - 1];
      if (e.shiftKey && document.activeElement === first) { e.preventDefault(); last.focus(); }
      else if (!e.shiftKey && document.activeElement === last) { e.preventDefault(); first.focus(); }
    });
    $('details-button').addEventListener('click', () => {
      const id = $('details-button').dataset.exec;
      if (!id) return;
      window.select(id, true);
      $('columns').scrollIntoView({ behavior: 'smooth', block: 'start' });
    });
    $('history').addEventListener('click', (e) => {
      const b = e.target.closest('button[data-exec]');
      if (!b) return;
      const p = project(S().overview, S().projectId);
      window.select(b.dataset.exec, !(p && p.active_execution === b.dataset.exec));
    });
    $('projects-list').addEventListener('click', (e) => {
      const b = e.target.closest('button[data-project]');
      if (b) switchProject(b.dataset.project);
    });
    $('notif-button').addEventListener('click', () => {
      const open = $('notif-panel').hidden;
      $('notif-panel').hidden = !open;
      $('notif-button').setAttribute('aria-expanded', String(open));
    });
    $('notif-close').addEventListener('click', () => {
      $('notif-panel').hidden = true;
      $('notif-button').setAttribute('aria-expanded', 'false');
      $('notif-button').focus();
    });
    $('notif-list').addEventListener('click', (e) => {
      const d = e.target.closest('button[data-dismiss]');
      if (d) {
        dismiss(d.dataset.dismiss);
        overview(S().overview, S().projectId);
        Review.banner(S().overview, (id) => window.select(id, true), S().projectId);
        return;
      }
      const o = e.target.closest('button[data-open-project]');
      if (o) { switchProject(o.dataset.openProject, o.dataset.openExec); $('notif-panel').hidden = true; }
    });
    setInterval(tick, 1000);
  }

  function switchProject(id, execId) {
    const sel = $('project-select');
    closeStart();
    if (sel.value !== id) { sel.value = id; sel.dispatchEvent(new Event('change')); }
    if (execId) window.select(execId, true);
  }

  return {
    init, overview, closeStart,
    noteSummary(id) { lastSummary = { id, at: Date.now() }; },
    bridge(up) { bridgeUp = up; tick(); },
    dismissNotice: dismiss,
  };
})();
