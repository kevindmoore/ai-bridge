// Independent review panel (Results tab) and the completion banner. The
// review status is ChatGPT's recorded decision (set_review_status); the
// bridge never marks work as approved. Both are patched in place.
'use strict';

const Review = (() => {
  const { el } = R;

  const LABEL = {
    not_reviewed: ['Not reviewed', null],
    reviewed: ['Reviewed', 'completed'],
    needs_correction: ['Needs correction', 'finalizing'],
    not_tracked: ['Not tracked (finished before review tracking)', 'disconnected'],
    not_finished: ['Not finished yet', 'running'],
  };

  function notificationText(n) {
    if (!n) return 'No completion record yet';
    switch (n.state) {
      case 'sent': return `Sent ${R.fmtDateTime(n.at)} (${n.channel})`;
      case 'pending': case 'sending': return 'Sending…';
      case 'failed': return `Failed: ${n.error}`;
      case 'unknown': return n.note || 'Unknown';
      default: return n.reason || 'Not sent';
    }
  }

  function linkButton(label, onClick) {
    const b = el('button', 'link', label);
    b.addEventListener('click', onClick);
    return b;
  }

  function showInLog(eventId) {
    const seq = Number(String(eventId).replace('ev_', ''));
    if (!Log.reveal(seq)) Results.toast('That event is not in the loaded log; use "Load earlier events".');
  }

  function build(rv, overview) {
    const box = el('div');
    const [label, status] = LABEL[rv.status] || [rv.status, null];
    const d = rv.decision || {};
    const req = rv.requests || {};
    const last = overview && overview.last_review_request;
    const dl = el('dl', 'facts compact');
    const fact = (k, v) => {
      const row = el('div');
      const dd = el('dd');
      if (v instanceof Node) dd.append(v); else dd.textContent = v ?? '—';
      row.append(el('dt', null, k), dd);
      dl.append(row);
    };
    fact('ChatGPT review', R.pill(label, status));
    if (d.at) fact('Decided', `${R.fmtDateTime(d.at)} by ${d.by || 'ChatGPT'}`);
    if (d.acceptance_met != null) fact('Functional acceptance', d.acceptance_met ? 'met (per ChatGPT)' : 'NOT met (per ChatGPT)');
    if (d.architecture_concerns != null) fact('Architecture concerns', d.architecture_concerns ? 'yes (per ChatGPT)' : 'none recorded');
    fact('Review requests for this run', req.count ? `${req.count} · last ${R.fmtDateTime(req.last_at)} (${req.last_tool})` : 'none yet');
    fact('Last MCP review request (any run)', last ? `${last.tool} · ${UI.ago(last.at)}` : 'none yet');
    const polls = (overview && overview.handoff_polls) || {};
    const sched = polls.scheduled_task;
    fact('Scheduled ChatGPT check', sched
      ? `${UI.ago(sched.last_at)} (${sched.count} checks)`
      : 'none yet (no ChatGPT scheduled task has called get_pending_handoff)');
    fact('Completion notification', notificationText(rv.notification));
    const ho = rv.chatgpt_handoff;
    if (ho) {
      fact('ChatGPT handoff', `${String(ho.state ?? 'unknown').replace(/_/g, ' ')}`
        + (ho.submitted_at ? ` · delivered ${R.fmtDateTime(ho.submitted_at)}` : '')
        + (ho.message_confirmed === false && ho.submitted ? ' (message not confirmed)' : '')
        + (ho.next_execution_id ? ` · next execution ${ho.next_execution_id}` : '')
        + (ho.reason ? ` · ${ho.reason}` : '')
        + (ho.blocked_reason ? ` · blocked: ${ho.blocked_reason}` : '')
        + (ho.error ? ` · ${ho.error}` : ''));
    }
    const ce = rv.completion_event;
    if (ce) {
      const pub = ce.published || {};
      fact('Completion event', `${ce.event_id} · ${ce.state}`
        + (pub.url ? ` · ${pub.mode} ${pub.pr_number ? '#' + pub.pr_number : ''}` : pub.channel ? ` · ${pub.channel}` : '')
        + (ce.last_error ? ` · last error: ${ce.last_error}` : '')
        + (ce.acknowledged_at ? ` · fetched by ChatGPT ${R.fmtDateTime(ce.acknowledged_at)}` : ''));
    }
    box.append(dl);
    if (d.note) box.append(el('div', 'report', `ChatGPT note: ${d.note}`));

    const g = rv.digest;
    if (g) {
      const c = g.errors;
      const counts = el('div', 'review-counts');
      for (const [k, txt, st] of [
        ['active_unresolved', 'unresolved', c.active_unresolved ? 'failed' : 'completed'],
        ['unverified', 'unverified', c.unverified ? 'finalizing' : null],
        ['corrected_and_verified', 'corrected (verified)', null],
        ['known_baseline', 'known baseline', null],
        ['expected_safety_restriction', 'safety restrictions', null],
      ]) counts.append(R.pill(`${c[k]} ${txt}`, st));
      box.append(el('h5', null, 'Independent evidence summary'), counts);
      if (g.open_items.length) {
        const ul = el('ul', 'bullets');
        for (const x of g.open_items) {
          const li = el('li', null, `${x.classification.replace(/_/g, ' ')} · ${x.title} `);
          if (x.event_id) li.append(linkButton('Show in log', () => showInLog(x.event_id)));
          ul.append(li);
        }
        box.append(el('h5', null, 'Open failures'), ul);
      }
      if (g.failing_runs.length) {
        const ul = el('ul', 'bullets');
        for (const f of g.failing_runs) {
          const li = el('li', null, `${f.command}${f.failed != null ? ` (${f.failed} failed)` : ''} `);
          li.append(linkButton('Show in log', () => showInLog(`ev_${f.seq}`)));
          if (f.failing_tests && f.failing_tests.length) li.append(el('div', 'note mono', f.failing_tests.join('\n')));
          ul.append(li);
        }
        box.append(el('h5', null, 'Test and check failures'), ul);
      }
    }
    box.append(el('div', 'note', 'Review status is the decision ChatGPT recorded with set_review_status. '
      + 'The bridge never marks work approved because Claude Code exited successfully.'));
    return box;
  }

  /// Fills (or patches) the Results tab's review section.
  function panel(rv, overview) {
    const host = document.getElementById('review-panel');
    if (!host || !rv) return;
    if (typeof Outcome !== 'undefined') Outcome.render(rv);
    const next = build(rv, overview);
    const cur = host.querySelector(':scope > div');
    if (cur) D.morph(cur, next); else host.append(next);
  }

  // ---------- completion banner ----------

  function dismissed() {
    try { return JSON.parse(localStorage.getItem('monitor.dismissedCompletions') || '[]'); } catch (_) { return []; }
  }

  function dismiss(id) {
    try {
      const list = dismissed().filter((x) => x !== id).concat(id).slice(-200);
      localStorage.setItem('monitor.dismissedCompletions', JSON.stringify(list));
    } catch (_) { /* Private mode: the banner simply returns after a reload. */ }
  }

  /// One stable banner for the newest finished execution awaiting review.
  function banner(overview, onOpen, projectId) {
    const host = document.getElementById('completion-banner');
    const gone = new Set(dismissed());
    const item = (overview.awaiting_review || []).find((x) => x.project_id === projectId && !gone.has(x.execution_id));
    D.hide(host, !item);
    if (!item) return;
    const project = (overview.projects.find((p) => p.id === item.project_id) || {}).name || item.project_id;
    const errors = (item.errors || {}).active_unresolved || 0;
    const files = item.changed_files == null ? 'no file snapshot' : `${item.changed_files} file${item.changed_files === 1 ? '' : 's'} changed`;
    const msg = D.slot(host, 'msg', 'span');
    D.text(msg, `${project} finished: execution ${item.final_state}; ${files}; ${errors} unresolved error${errors === 1 ? '' : 's'}. `
      + 'Ready for ChatGPT review: in your ChatGPT conversation, ask it to review the work.');
    const open = D.slot(host, 'open', 'button', 'small');
    D.text(open, 'Open');
    open.onclick = () => onOpen(item.execution_id);
    const close = D.slot(host, 'dismiss', 'button', 'small');
    D.text(close, 'Dismiss');
    close.onclick = () => {
      dismiss(item.execution_id);
      Layout.dismissNotice(`review:${item.execution_id}`);
      banner(overview, onOpen, projectId);
    };
    host.dataset.exec = item.execution_id;
  }

  return { panel, banner, showInLog };
})();
