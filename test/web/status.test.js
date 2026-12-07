// Unit tests for the Development Automation summary (node --test).
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const S = require('../../web/monitor/status.js');

const OBJ = 'Resolve Search test failures and simplify the review queue';
const handoffOk = { enabled: true, agent_running: true, latest: { project_id: 'p', event_id: 'evt-exec_a', execution_id: 'exec_a', state: 'continued' } };

/// A project overview; [over] replaces parts of it.
function view(over = {}) {
  const p = {
    id: 'p',
    active_execution: null,
    executions: [{ id: 'exec_a', state: 'completed' }],
    automation: { state: 'enabled', planned: null, planned_objective: null },
    autonomy: { enabled: true, enabled_at: 't0', cycles_completed: 5, next_cycle_blocked_because: null, last_review: { execution: 'exec_a', status: 'reviewed', acceptance_met: true } },
    ...over.p,
  };
  p.automation = { ...{ state: 'enabled' }, ...(over.automation || {}) };
  p.autonomy = { ...{ enabled: true, enabled_at: 't0', cycles_completed: 5, last_review: { execution: 'exec_a', status: 'reviewed', acceptance_met: true } }, ...(over.autonomy || {}) };
  const o = { chatgpt_handoff: over.handoff || handoffOk, awaiting_review: over.awaiting || [], projects: [p] };
  return S.classify(o, p);
}
const ind = (r) => Object.fromEntries(r.indicators.map((i) => [i.name, `${i.value}/${i.tone}`]));
const text = (r) => JSON.stringify(r);

test('1. autonomous execution running', () => {
  const r = view({
    p: { active_execution: 'exec_b', active: { id: 'exec_b', objective: OBJ, launch_authority: 'autonomous' } },
    autonomy: { next_cycle_blocked_because: 'exec_a already has a successor' },
  });
  assert.strictEqual(r.label, 'Running');
  assert.strictEqual(r.tone, 'run');
  assert.deepStrictEqual(ind(r), { 'Claude Code': 'Running/run', Handoff: 'Active/ok', Autonomy: 'Enabled/ok' });
  assert.deepStrictEqual(r.assignment, { heading: 'Current assignment', title: OBJ, meta: 'Cycle 6 · Autonomous execution', empty: false });
  assert.strictEqual(r.attention, null);
  assert.strictEqual(r.cycles, '5 automatic cycles completed');
});

test('2. corrective execution running is a normal running state', () => {
  const r = view({
    p: { active_execution: 'exec_b', active: { id: 'exec_b', objective: OBJ, launch_authority: 'autonomous_correction' } },
    autonomy: {
      next_cycle_blocked_because: 'exec_a already has a successor',
      correction: { predecessor: 'exec_a', successor: 'exec_b', successor_state: 'running', objective: OBJ, resolution: 'in progress', problems: ['x', 'y', 'z'] },
    },
  });
  assert.strictEqual(r.label, 'Running');
  assert.strictEqual(r.assignment.meta, 'Cycle 6 · Corrective execution');
  assert.strictEqual(r.attention, null);
  assert.ok(!r.indicators.some((i) => ['warn', 'err'].includes(i.tone)));
});

test('3. a predecessor with a running successor is never "Blocked"', () => {
  const r = view({
    p: { active_execution: 'exec_b' },
    autonomy: { next_cycle_blocked_because: 'exec_a already has a successor', correction: { predecessor: 'exec_a', successor: 'exec_b', successor_state: 'running', objective: OBJ, resolution: 'in progress' } },
  });
  assert.ok(!/blocked/i.test(text(r)), text(r));
  assert.strictEqual(r.assignment.title, OBJ, 'title from the correction when the server has no active objective');
  // Also between the successor's start and the next overview.
  const idle = view({ autonomy: { next_cycle_blocked_because: 'exec_a already has a successor' } });
  assert.strictEqual(idle.label, 'Idle');
  assert.ok(!/blocking/i.test(text(idle)));
});

test('4. finished and awaiting ChatGPT review', () => {
  const r = view({
    awaiting: [{ execution_id: 'exec_a', project_id: 'p' }],
    autonomy: { next_cycle_blocked_because: 'exec_a has not been independently reviewed (set_review_status reviewed or needs_correction)', last_review: { execution: 'exec_a', status: 'not reviewed' } },
  });
  assert.strictEqual(r.label, 'Awaiting Review');
  assert.strictEqual(r.tone, 'neutral');
  assert.strictEqual(r.attention, null);
});

test('5. idle with autonomy enabled; an existing successor is not a problem', () => {
  const r = view({ autonomy: { next_cycle_blocked_because: 'exec_a already has a successor (exec_b)' } });
  assert.strictEqual(r.label, 'Idle');
  assert.strictEqual(r.tone, 'neutral');
  assert.strictEqual(r.attention, null);
  assert.deepStrictEqual(r.assignment, { heading: 'Current assignment', title: 'No assigned task', meta: '', empty: true });
});

test('6. paused', () => {
  const r = view({ automation: { state: 'paused', reason: 'by you' } });
  assert.strictEqual(r.label, 'Paused');
  assert.strictEqual(r.tone, 'neutral');
});

test('7. stopped is shown in red with the reason', () => {
  const r = view({ automation: { state: 'stopped', reason: 'dashboard' }, p: { active_execution: 'exec_b' } });
  assert.strictEqual(r.label, 'Stopped');
  assert.strictEqual(r.tone, 'err');
  assert.match(r.attention, /stopped \(dashboard\)/);
});

test('8. handoff agent not running: error indicator, action required when a review waits', () => {
  const down = { enabled: true, agent_running: false, latest: null };
  const running = view({ handoff: down, p: { active_execution: 'exec_b' } });
  assert.strictEqual(running.label, 'Running');
  assert.strictEqual(ind(running).Handoff, 'Error/err');
  assert.match(running.attention, /handoff agent is not running/);
  const waiting = view({ handoff: down, awaiting: [{ execution_id: 'exec_a', project_id: 'p' }] });
  assert.strictEqual(waiting.label, 'Action Required');
  const failed = view({ handoff: { enabled: true, agent_running: true, latest: { project_id: 'p', execution_id: 'exec_a', state: 'failed', error: 'tab not found' } } });
  assert.strictEqual(ind(failed).Handoff, 'Error/err');
  assert.match(failed.attention, /failed: tab not found/);
  assert.strictEqual(ind(view({ handoff: { enabled: false } })).Handoff, 'Inactive/neutral');
});

test('9. a genuine continuation blocker requires action, with the reason in details', () => {
  const why = 'the review of exec_a says a user decision is required (protected operation, architecture or domain interpretation)';
  const r = view({ autonomy: { next_cycle_blocked_because: why } });
  assert.strictEqual(r.label, 'Action Required');
  assert.strictEqual(r.tone, 'warn');
  assert.match(r.attention, /user decision is required/);
  assert.deepStrictEqual(r.details.find(([k]) => k === 'Blocking reason'), ['Blocking reason', why]);
});

test('10. open issues are counted exactly (in details only)', () => {
  const r = view({ autonomy: { open_issues: 8, correction: { predecessor: 'exec_a', successor: null, problems: 8 } } });
  assert.deepStrictEqual(r.details.find(([k]) => k.startsWith('Open issues')), ['Open issues (latest finished execution)', '8']);
  assert.strictEqual(r.attention, null, 'open issues alone are not shown as a warning');
});

test('11. no assigned task, and a planned next assignment', () => {
  assert.strictEqual(view({ autonomy: { enabled: false } }).assignment.title, 'No assigned task');
  const r = view({ automation: { planned: 'planned', planned_objective: OBJ } });
  assert.deepStrictEqual(r.assignment, { heading: 'Next assignment', title: OBJ, meta: 'Planned, not started', empty: false });
});

test('the assignment description is never repeated in the details', () => {
  const r = view({
    p: { active_execution: 'exec_b', active: { id: 'exec_b', objective: OBJ, launch_authority: 'autonomous' } },
    automation: { planned: 'launched', planned_objective: OBJ },
  });
  assert.ok(!r.details.some(([, v]) => v.includes(OBJ)));
});

test('hybrid: display sleep is informational; cloud fallback, pending count and the review wait are shown', () => {
  const r = view({
    handoff: { ...handoffOk, local: { available: false, kind: 'displays_asleep', reason: 'the displays are asleep' }, cloud: { status: 'configured_unverified', reason: 'set up, but no scheduled-task check has reached the bridge yet', active_claims: [] } },
    awaiting: [{ project_id: 'p', execution_id: 'exec_a' }],
  });
  assert.strictEqual(r.label, 'Awaiting Review');
  assert.deepStrictEqual(ind(r), { 'Claude Code': 'Idle/neutral', Handoff: 'Waiting (displays asleep)/neutral', Autonomy: 'Enabled/ok', 'Polling fallback': 'Unverified/neutral' });
  assert.strictEqual(r.attention, null, 'display sleep is not a problem');
  const d = Object.fromEntries(r.details);
  assert.strictEqual(d['Completions awaiting review'], '1');
  assert.match(d['Autonomy waiting on a review'], /^yes: exec_a needs a recorded review/);
  assert.match(d['Local handoff'], /unavailable: the displays are asleep \(informational/);
  assert.match(d['Cloud fallback'], /^Unverified: set up/);
});

test('hybrid: a cloud review in progress, and a blocked fallback while the Mac is away', () => {
  const claim = { execution_id: 'exec_a', holder: 'scheduled_task', generation: 2, claimed_at: 't9' };
  const busy = view({
    handoff: { ...handoffOk, local: { available: true }, cloud: { status: 'available', reason: 'checks arrive', last_check_at: 't8', active_claims: [claim] } },
    awaiting: [{ project_id: 'p', execution_id: 'exec_a' }],
  });
  assert.strictEqual(ind(busy)['Polling fallback'], 'Available/ok');
  assert.strictEqual(ind(busy).Handoff, 'Active/ok');
  assert.strictEqual(Object.fromEntries(busy.details)['Review in progress'], 'exec_a by the scheduled task since t9 (claim generation 2; never expires)');
  const locked = { local: { available: false, kind: 'locked', reason: 'the screen is locked' }, cloud: { status: 'unavailable', reason: 'no scheduled-task check for 200 min', active_claims: [] } };
  const blocked = view({ handoff: { ...handoffOk, ...locked, locked_mac: { p: { subscribed: false, event_reviews: 0 } } }, awaiting: [{ project_id: 'p', execution_id: 'exec_a' }] });
  // An unavailable optional fallback is not "Blocked"; the real
  // limitation (nothing covers a locked Mac) stays visible.
  assert.strictEqual(ind(blocked)['Polling fallback'], 'Fallback unavailable/neutral');
  assert.strictEqual(ind(blocked)['Locked-Mac review'], 'Not covered/warn');
  assert.match(blocked.attention, /review of exec_a is waiting: the screen is locked, no MCP Events subscription covers this project and the polling fallback is unavailable \(no scheduled-task check for 200 min\)/);
  // With an MCP Events subscription the event still reaches ChatGPT Work.
  const covered = view({ handoff: { ...handoffOk, ...locked, locked_mac: { p: { subscribed: true, event_reviews: 3, expires_at: 'tx' } } }, awaiting: [{ project_id: 'p', execution_id: 'exec_a' }] });
  assert.strictEqual(covered.attention, null);
  assert.strictEqual(ind(covered)['Locked-Mac review'], 'MCP Events/ok');
  assert.match(covered.indicators.find((i) => i.name === 'Locked-Mac review').note, /3 reviews recorded by event-triggered tasks; the subscription must be renewed by tx/);
  const unproven = view({ handoff: { ...handoffOk, locked_mac: { p: { subscribed: true, event_reviews: 0 } } } });
  assert.strictEqual(ind(unproven)['Locked-Mac review'], 'Subscribed (unverified)/neutral');
  const idle = view({ handoff: { ...handoffOk, cloud: { status: 'unavailable', reason: 'x', active_claims: [] }, locked_mac: { p: { subscribed: false, event_reviews: 0 } } } });
  assert.strictEqual(idle.attention, null, 'nothing pending: no attention line');
  assert.strictEqual(ind(idle)['Locked-Mac review'], 'Not covered/neutral', 'the Mac is available now');
  assert.strictEqual(Object.fromEntries(idle.details)['Autonomy waiting on a review'], 'no');
});
