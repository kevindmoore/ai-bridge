// The Development Automation summary, as pure data (no DOM): one primary
// state, three indicators, the current assignment, at most one line that
// needs attention, and the details shown on demand. Unit-tested with
// `node --test`.
'use strict';

const MonitorStatus = (() => {
  /// Reasons the next cycle cannot start yet that are part of normal
  /// operation, never a problem: a successor already runs, or ChatGPT has
  /// not reviewed yet. (There is no cooldown or daily cap any more.)
  const BENIGN = [/already has a successor/, /has not been independently reviewed/];
  const benign = (why) => !why || BENIGN.some((r) => r.test(why));
  const short = (id) => String(id || '').slice(-6);

  /// Why the local Chrome path cannot deliver now (from the agent's
  /// never-waking session check).
  const LOCAL = {
    displays_asleep: 'displays asleep',
    screen_saver: 'screen saver',
    locked: 'screen locked',
    chrome: 'Chrome closed',
  };

  /// The scheduled-task fallback, as the bridge observed it.
  const CLOUD = {
    not_configured: { value: 'Not set up', tone: 'neutral' },
    configured_unverified: { value: 'Unverified', tone: 'neutral' },
    available: { value: 'Available', tone: 'ok' },
    // Optional: an unavailable fallback never blocks the review itself.
    unavailable: { value: 'Fallback unavailable', tone: 'neutral' },
  };

  const KIND = {
    autonomous_correction: 'Corrective execution',
    autonomous: 'Autonomous execution',
    batch: 'Batch cycle',
    manual: 'Manual execution',
  };

  /// [o] is the dashboard overview, [p] one of its projects. [fmt] formats
  /// timestamps (identity in tests).
  function classify(o, p, fmt = (t) => t) {
    const a = p.autonomy || {};
    const au = p.automation || {};
    const ch = o.chatgpt_handoff || {};
    const c = a.correction || null;
    const activeId = p.active_execution || null;
    const active = p.active || (activeId ? { id: activeId } : null);
    const finished = (p.executions || []).find((e) => ['completed', 'failed', 'cancelled'].includes(e.state)) || null;
    const pending = (o.awaiting_review || []).filter((x) => x.project_id === p.id);
    const awaiting = pending[0] || null;
    const local = ch.local || null;
    const cloud = ch.cloud || null;
    const latestHandoff = ch.latest && ch.latest.project_id === p.id ? ch.latest : null;

    // Indicators.
    const claude = active ? { value: 'Running', tone: 'run' } : { value: 'Idle', tone: 'neutral' };
    let handoff;
    let handoffProblem = null;
    if (ch.enabled === undefined) handoff = { value: 'Not configured', tone: 'neutral' };
    else if (!ch.enabled) handoff = { value: 'Inactive', tone: 'neutral' };
    else if (!ch.agent_running) {
      handoff = { value: 'Error', tone: 'err' };
      handoffProblem = 'The handoff agent is not running, so finished work is not sent to ChatGPT for review. Run ./bridge up.';
    } else if (latestHandoff && ['failed', 'uncertain'].includes(latestHandoff.state)) {
      handoff = { value: 'Error', tone: 'err' };
      handoffProblem = latestHandoff.state === 'failed'
        ? `The handoff of ${short(latestHandoff.execution_id)} failed: ${latestHandoff.error || 'not delivered'}`
        : `The handoff of ${short(latestHandoff.execution_id)} may not have reached ChatGPT; check the conversation.`;
    } else if (local && local.available === false) {
      // Informational: the handoff waits (nothing is lost), never an error.
      handoff = { value: `Waiting (${LOCAL[local.kind] || 'Mac unavailable'})`, tone: 'neutral' };
    } else handoff = { value: 'Active', tone: 'ok' };
    const cloudInd = cloud ? { ...(CLOUD[cloud.status] || CLOUD.not_configured) } : null;
    const localWorks = !!ch.agent_running && !(local && local.available === false);
    // Who can review while the Mac is locked or its displays are asleep
    // (the local handoff then waits): MCP Events, proven only by reviews
    // an event-triggered task actually recorded, else the polling fallback.
    const lm = (ch.locked_mac || {})[p.id] || null;
    const cloudUp = !!cloud && cloud.status === 'available';
    let locked = null;
    if (lm) {
      if (lm.subscribed && lm.event_reviews > 0) {
        locked = { value: 'MCP Events', tone: 'ok', note: `Finished runs reach ChatGPT Work even while the Mac is locked; ${lm.event_reviews} review${lm.event_reviews === 1 ? '' : 's'} recorded by event-triggered tasks${lm.expires_at ? `; the subscription must be renewed by ${fmt(lm.expires_at)}` : ''}.` };
      } else if (lm.subscribed) {
        locked = { value: 'Subscribed (unverified)', tone: 'neutral', note: 'An MCP Events subscription is active, but no event-triggered review has been recorded for this project yet.' };
      } else if (cloudUp) {
        locked = { value: 'Polling fallback', tone: 'neutral', note: 'No MCP Events subscription; a ChatGPT scheduled task checks for finished runs.' };
      } else {
        locked = { value: 'Not covered', tone: localWorks ? 'neutral' : 'warn', note: 'No MCP Events subscription and no working polling fallback: while the Mac is locked or its displays are asleep, the local handoff waits and nothing reviews this project until you are back.' };
      }
    }
    const autonomy = a.enabled ? { value: 'Enabled', tone: 'ok' } : { value: 'Disabled', tone: 'neutral' };

    // One plain sentence per indicator: what the value means here.
    claude.note = active
      ? `Working on ${short(active.id)}${active.lifecycle === 'finalizing' ? '; the Bridge is collecting its evidence' : ''}.`
      : 'No Claude Code task is running for this project.';
    handoff.note = handoffProblem
      || (ch.enabled === undefined ? 'The ChatGPT handoff is not set up; reviews start when you ask ChatGPT.'
        : !ch.enabled ? 'Handoff is off: finished work is reviewed only when you ask ChatGPT.'
        : local && local.available === false ? `Handoffs wait while ${local.reason || 'the Mac is unavailable'}; nothing is lost.`
        : 'Finished work is sent to your ChatGPT conversation for review automatically.');
    autonomy.note = a.enabled
      ? 'After an accepted review, ChatGPT may start the next cycle by itself.'
      : 'Each new cycle needs your request.';
    if (cloudInd) {
      cloudInd.note = {
        available: 'A ChatGPT scheduled task can review while the Mac is away.',
        configured_unverified: 'Set up, but the Bridge has not yet seen it run.',
        unavailable: `The optional scheduled-task fallback is unavailable${cloud.reason ? ` (${cloud.reason})` : ''}. ${localWorks
          ? 'Not needed now: the local handoff works.'
          : lm && lm.subscribed ? 'MCP Events still deliver finished runs.'
          : 'Reviews wait until the Mac is available again.'}`,
      }[cloud.status] || 'No scheduled-task fallback is set up.';
    }

    // Primary state; warning or error styling only for real problems.
    const blocker = a.enabled && !active && !awaiting && !benign(a.next_cycle_blocked_because)
      ? a.next_cycle_blocked_because : null;
    let status;
    let attention = null;
    if (au.state === 'stopped') {
      status = ['stopped', 'Stopped', 'err'];
      attention = `Automation was stopped${au.reason ? ` (${au.reason})` : ''}. Only you can resume it.`;
    } else if (au.state === 'paused') {
      status = ['paused', 'Paused', 'neutral'];
    } else if (active) {
      status = ['running', 'Running', 'run'];
    } else if (awaiting) {
      status = handoffProblem ? ['action_required', 'Action Required', 'warn'] : ['awaiting_review', 'Awaiting Review', 'neutral'];
    } else if (blocker) {
      status = ['action_required', 'Action Required', 'warn'];
      attention = `Autonomous development cannot continue: ${blocker}.`;
    } else {
      status = ['idle', 'Idle', 'neutral'];
    }
    if (!attention && handoffProblem) attention = handoffProblem;
    if (!attention && awaiting && local && local.available === false && cloud && cloud.status === 'unavailable' && !(lm && lm.subscribed)) {
      attention = `The review of ${short(awaiting.execution_id)} is waiting: ${local.reason}, no MCP Events subscription covers this project and the polling fallback is unavailable (${cloud.reason}).`;
    }

    // Assignment: one title, never repeated elsewhere in the summary.
    const kindKey = active && (active.launch_authority
      || (c && c.successor === active.id ? 'autonomous_correction' : (a.enabled ? 'autonomous' : null)));
    const title = active && (active.objective
      || (c && c.successor === active.id && c.objective)
      || (au.planned === 'launched' && au.planned_objective));
    let assignment;
    if (active) {
      const cycle = kindKey && kindKey.startsWith('autonomous') ? `Cycle ${(a.cycles_completed || 0) + 1}` : null;
      assignment = {
        heading: 'Current assignment',
        title: title || 'Untitled assignment',
        meta: [cycle, KIND[kindKey] || null].filter(Boolean).join(' · '),
        empty: false,
      };
    } else if (au.planned === 'planned' && au.planned_objective) {
      assignment = { heading: 'Next assignment', title: au.planned_objective, meta: 'Planned, not started', empty: false };
    } else {
      assignment = { heading: 'Current assignment', title: 'No assigned task', meta: '', empty: true };
    }

    // Details, on demand.
    const rv = a.last_review;
    const d = a.last_decision;
    const details = [];
    const add = (k, v) => { if (v !== null && v !== undefined && v !== '') details.push([k, String(v)]); };
    add('Execution', active ? active.id : (finished ? `${finished.id} (${finished.state})` : null));
    add('Started', active && active.started_at ? fmt(active.started_at) : null);
    add('Last ChatGPT review', rv
      ? `${rv.execution}: ${String(rv.status).replace(/_/g, ' ')}${rv.acceptance_met === true ? ', accepted' : rv.acceptance_met === false ? ', not accepted' : ''}${rv.at ? ` (${fmt(rv.at)})` : ''}`
      : null);
    if (au.planned && au.planned_objective && !(active && au.planned === 'launched' && au.planned_objective === title)) {
      add('Next assignment', `${au.planned_objective} (${String(au.planned).replace(/_/g, ' ')})`);
    }
    add('Previous continuation decision', d
      ? `${String(d.decision).replace(/_/g, ' ')}${d.execution ? ` ${d.execution}` : ''}${d.reason ? ` — ${d.reason}` : ''}${d.at ? ` (${fmt(d.at)})` : ''}`
      : null);
    if (c) {
      add('Correction', c.successor
        ? `${c.predecessor} (needs correction) → ${c.successor} (${c.successor_state}); ${c.resolution}`
        : `${c.predecessor} needs correction; no corrective cycle yet`);
      if (c.reason) add('Correction reason', c.reason);
      if (c.unproductive_attempts) add('Attempts without progress', c.unproductive_attempts);
    }
    const issues = a.open_issues !== undefined && a.open_issues !== null
      ? a.open_issues
      : (c && Array.isArray(c.problems) ? c.problems.length : null);
    add('Open issues (latest finished execution)', issues);
    add('Autonomous development since', a.enabled && a.enabled_at ? fmt(a.enabled_at) : null);
    add('Completions awaiting review', ch.enabled === undefined && !pending.length ? null : pending.length);
    if (a.enabled) {
      add('Autonomy waiting on a review', awaiting
        ? `yes: ${awaiting.execution_id} needs a recorded review (an acknowledgement does not count)`
        : (/has not been independently reviewed/.test(a.next_cycle_blocked_because || '') ? 'yes' : 'no'));
    }
    const claim = cloud && (cloud.active_claims || []).find((x) => pending.some((y) => y.execution_id === x.execution_id));
    if (claim) add('Review in progress', `${claim.execution_id} by ${({ scheduled_task: 'the scheduled task', conversation: 'a ChatGPT conversation' })[claim.holder] || 'the conversation (local handoff)'} since ${fmt(claim.claimed_at)} (claim generation ${claim.generation}; never expires)`);
    const bw = ch.bridge_window;
    if (bw && ch.enabled !== undefined) {
      const st = { available: 'available', creating: 'being created', unavailable: 'unavailable', not_created: 'made on the first handoff' }[bw.state] || bw.state;
      add('ChatGPT window', `${st}${bw.reason ? `: ${bw.reason}` : ''}${bw.waiting_because ? ` (${String(bw.waiting_because).replace(/^Waiting: /, 'waiting: ')})` : ''}`);
    }
    if (ch.conversation_url) add('Conversation', ch.conversation_url);
    if (ch.last_confirmed) add('Last confirmed handoff', `${ch.last_confirmed.execution_id} (${fmt(ch.last_confirmed.at)})`);
    // History reconciled away is never a problem or an action.
    if (ch.suppressed) add('Historical notifications suppressed', `${ch.suppressed} (already reviewed and continued, or reported in the Work chat; never sent)`);
    if (ch.last_restore) {
      add('Focus restored', ch.last_restore.kept_in_front
        ? 'not needed: the Bridge window was left in front for ChatGPT\'s report'
        : ch.last_restore.restored
        ? 'yes (your front app, window and tab)'
        : `not fully: ${[ch.last_restore.app_detail, ch.last_restore.window_detail].filter(Boolean).join('; ')}`);
    }
    if (local) {
      add('Local handoff', local.available === false
        ? `unavailable: ${local.reason}${local.kind === 'displays_asleep' || local.kind === 'screen_saver' ? ' (informational: handoffs wait, nothing is lost)' : ''}`
        : 'available (session unlocked, Chrome running)');
    }
    if (locked) add('Locked-Mac review', `${locked.value}: ${locked.note}`);
    if (cloud) {
      add('Cloud fallback', `${cloudInd.value}: ${cloud.reason}${cloud.last_check_at ? `; last check ${fmt(cloud.last_check_at)}` : ''}${cloud.last_review_at ? `; last review it recorded ${fmt(cloud.last_review_at)}` : ''}`);
    }
    add('Latest handoff', latestHandoff
      ? `${latestHandoff.event_id}: ${String(latestHandoff.state).replace(/_/g, ' ')}${latestHandoff.submitted_at ? ` (${fmt(latestHandoff.submitted_at)})` : ''}`
      : null);
    if (blocker) add('Blocking reason', blocker);

    return {
      status: status[0],
      label: status[1],
      tone: status[2],
      review: reviewReason({ active, awaiting, claim, a, c, rv, handoffProblem, fmt }),
      indicators: [
        { name: 'Claude Code', ...claude },
        { name: 'Handoff', ...handoff },
        { name: 'Autonomy', ...autonomy },
        ...(locked ? [{ name: 'Locked-Mac review', ...locked }] : []),
        ...(cloudInd ? [{ name: 'Polling fallback', ...cloudInd }] : []),
      ],
      cycles: `${a.cycles_completed || 0} automatic cycle${a.cycles_completed === 1 ? '' : 's'} completed`,
      assignment,
      attention,
      attentionTone: status[2] === 'err' || handoff.tone === 'err' ? 'err' : 'warn',
      pending: pending.length,
      details,
    };
  }

  const HOLDER = { scheduled_task: 'the ChatGPT scheduled task', conversation: 'a ChatGPT conversation' };

  /// Why the ChatGPT review is where it is, from the Bridge's own records
  /// (lifecycle, handoff claims, the decision lifecycle's blocker text,
  /// the correction record). Warning tone only when the user must act.
  function reviewReason({ active, awaiting, claim, a, c, rv, handoffProblem, fmt }) {
    const why = a.next_cycle_blocked_because || '';
    if (active && active.lifecycle === 'finalizing') {
      return { state: 'finalizing', tone: 'neutral', text: `Claude Code has finished ${short(active.id)}; the Bridge is collecting its evidence. Review starts after that.` };
    }
    if (active) {
      return { state: 'running', tone: 'neutral', text: `Claude Code is still running ${short(active.id)}; review starts after it finishes and the Bridge finalizes its evidence.` };
    }
    if (awaiting && claim) {
      return { state: 'claimed', tone: 'neutral', text: `${short(awaiting.execution_id)} is being reviewed by ${HOLDER[claim.holder] || 'the conversation (local handoff)'} since ${fmt(claim.claimed_at)}; that reviewer owns the handoff.` };
    }
    if (awaiting && handoffProblem) {
      return { state: 'handoff_problem', tone: 'warn', text: `${short(awaiting.execution_id)} awaits review, but ${handoffProblem}` };
    }
    if (awaiting) {
      return { state: 'awaiting', tone: 'neutral', text: `${short(awaiting.execution_id)} is finished and awaits ChatGPT's review.` };
    }
    if (/user decision/.test(why)) {
      return { state: 'decision', tone: 'warn', text: `Waiting for your decision: ${why}.` };
    }
    if (c && !c.successor) {
      return { state: 'correction', tone: 'neutral', text: `ChatGPT marked ${short(c.predecessor)} as needing correction; a corrective cycle comes next.` };
    }
    if (rv && rv.status && rv.status !== 'not reviewed') {
      const met = rv.acceptance_met === true ? ', acceptance met' : rv.acceptance_met === false ? ', acceptance not met' : '';
      return { state: 'reviewed', tone: 'neutral', text: `Last review: ${short(rv.execution)} ${String(rv.status).replace(/_/g, ' ')}${met}.` };
    }
    return { state: 'none', tone: 'neutral', text: 'No review is pending.' };
  }

  /// The MCP connection in plain words: a past rejected token followed by
  /// a success is history, not a current problem. [waiting]: a review is
  /// waiting on ChatGPT, so failing authentication blocks it.
  function mcpAuth(auth, waiting, ago) {
    const a = auth || {};
    const n = a.rejected_since_last_success || 0;
    const ok = a.last_authenticated_at;
    const last = ok ? `last success ${ago(ok)}${a.last_authenticated_client ? ` (${a.last_authenticated_client})` : ''}` : 'no success since the bridge started';
    const fail = a.last_rejected_at ? `latest rejection ${ago(a.last_rejected_at)}${a.last_rejected_reason ? ` (${String(a.last_rejected_reason).replace(/_/g, ' ')})` : ''}` : null;
    if (!ok && !a.last_rejected_at) {
      return { state: 'none', tone: 'neutral', label: 'no request since bridge start', note: 'ChatGPT has not called a tool since the bridge started; normal until it next does.' };
    }
    if (n === 0) {
      return { state: 'healthy', tone: 'ok', label: `connected · ${last}`, note: fail ? `An earlier rejection (${fail}) was followed by a successful request; not a current problem.` : 'Healthy.' };
    }
    if (n > 0 && waiting) {
      return { state: 'blocking', tone: 'err', label: `${n} rejected · ${last}`, note: `Authentication is failing while a review waits on ChatGPT (${fail}). Reconnect the plugin in ChatGPT → Settings → Plugins.` };
    }
    if (!ok) {
      return { state: 'unavailable', tone: 'warn', label: `${n} rejected · ${last}`, note: `No authenticated request since the bridge started (${fail}). Reconnect the plugin in ChatGPT if this continues.` };
    }
    if (n === 1) {
      return { state: 'one_rejection', tone: 'neutral', label: `1 rejected · ${last}`, note: `One rejected request (${fail}) after the last success; ChatGPT normally refreshes its token and retries. A problem only if it repeats.` };
    }
    return { state: 'repeated', tone: 'warn', label: `${n} rejected · ${last}`, note: `Repeated rejections since the last success (${fail}); reconnect the plugin in ChatGPT if they continue.` };
  }

  return { classify, benign, mcpAuth };
})();

if (typeof module !== 'undefined') module.exports = MonitorStatus;
