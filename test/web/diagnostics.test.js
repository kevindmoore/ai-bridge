// Unit tests for the warning explanations and engineering progress text
// (node --test).
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const S = require('../../web/monitor/status.js');
const G = require('../../web/monitor/engineering.js');

const ago = (t) => `${t} ago`;

test('7. MCP: history is not a current problem; repeats and blocking are', () => {
  const healthy = S.mcpAuth({ last_authenticated_at: '2m', last_authenticated_client: 'ChatGPT', rejected_since_last_success: 0, last_rejected_at: '3h', last_rejected_reason: 'expired_token' }, false, ago);
  assert.strictEqual(healthy.state, 'healthy');
  assert.strictEqual(healthy.tone, 'ok');
  assert.match(healthy.label, /connected · last success 2m ago \(ChatGPT\)/);
  assert.match(healthy.note, /earlier rejection \(latest rejection 3h ago \(expired token\)\) was followed by a successful request; not a current problem/);

  const one = S.mcpAuth({ last_authenticated_at: '1h', rejected_since_last_success: 1, last_rejected_at: '5m', last_rejected_reason: 'expired_token' }, false, ago);
  assert.deepStrictEqual([one.state, one.tone], ['one_rejection', 'neutral']);
  assert.match(one.note, /normally refreshes its token and retries/);

  const repeated = S.mcpAuth({ last_authenticated_at: '1h', rejected_since_last_success: 4, last_rejected_at: '1m' }, false, ago);
  assert.deepStrictEqual([repeated.state, repeated.tone], ['repeated', 'warn']);

  const blocking = S.mcpAuth({ last_authenticated_at: '1h', rejected_since_last_success: 1, last_rejected_at: '1m' }, true, ago);
  assert.deepStrictEqual([blocking.state, blocking.tone], ['blocking', 'err']);
  assert.match(blocking.note, /while a review waits on ChatGPT/);

  const unavailable = S.mcpAuth({ rejected_since_last_success: 2, last_rejected_at: '1m' }, false, ago);
  assert.deepStrictEqual([unavailable.state, unavailable.tone], ['unavailable', 'warn']);

  const none = S.mcpAuth({}, false, ago);
  assert.deepStrictEqual([none.state, none.tone], ['none', 'neutral']);
});

const handoffOk = { enabled: true, agent_running: true, latest: null };
function classify(over = {}) {
  const p = {
    id: 'p',
    active_execution: null,
    executions: [{ id: 'exec_a', state: 'completed' }],
    automation: { state: 'enabled' },
    autonomy: { enabled: true, cycles_completed: 3, last_review: { execution: 'exec_a', status: 'reviewed', acceptance_met: true }, ...(over.autonomy || {}) },
    ...(over.p || {}),
  };
  const o = { chatgpt_handoff: over.handoff || handoffOk, awaiting_review: over.awaiting || [], projects: [p] };
  return S.classify(o, p, (t) => t);
}

test('8. ChatGPT review: each reason explained from the Bridge records', () => {
  const run = classify({ p: { active_execution: 'exec_b', active: { id: 'exec_b', lifecycle: 'running' } } });
  assert.deepStrictEqual([run.review.state, run.review.tone], ['running', 'neutral']);
  assert.match(run.review.text, /still running exec_b/);

  const fin = classify({ p: { active_execution: 'exec_b', active: { id: 'exec_b', lifecycle: 'finalizing' } } });
  assert.strictEqual(fin.review.state, 'finalizing');
  assert.match(fin.review.text, /collecting its evidence/);

  const claim = { execution_id: 'exec_a', holder: 'scheduled_task', generation: 2, claimed_at: 't9' };
  const claimed = classify({
    awaiting: [{ project_id: 'p', execution_id: 'exec_a' }],
    handoff: { ...handoffOk, cloud: { status: 'available', reason: 'ok', active_claims: [claim] } },
  });
  assert.strictEqual(claimed.review.state, 'claimed');
  assert.match(claimed.review.text, /the ChatGPT scheduled task since t9; that reviewer owns the handoff/);

  const decision = classify({ autonomy: { next_cycle_blocked_because: 'user decision dec-x is pending (protected_operation): authorize plan p' } });
  assert.deepStrictEqual([decision.review.state, decision.review.tone], ['decision', 'warn']);

  const correction = classify({ autonomy: { correction: { predecessor: 'exec_a', successor: null } } });
  assert.deepStrictEqual([correction.review.state, correction.review.tone], ['correction', 'neutral']);

  const awaiting = classify({ awaiting: [{ project_id: 'p', execution_id: 'exec_a' }] });
  assert.deepStrictEqual([awaiting.review.state, awaiting.review.tone], ['awaiting', 'neutral']);

  // A review that recorded user_decision_required but whose decision the
  // lifecycle resolved raises nothing (no blocker text): not "decision".
  const resolved = classify({ autonomy: { next_cycle_blocked_because: null, last_review: { execution: 'exec_a', status: 'reviewed', acceptance_met: true } } });
  assert.strictEqual(resolved.review.state, 'reviewed');
});

test('expected states are neutral; indicators explain themselves', () => {
  const r = classify({ handoff: { ...handoffOk, local: { available: true }, cloud: { status: 'unavailable', reason: 'no scheduled-task check for 818 min', active_claims: [] } } });
  const cloud = r.indicators.find((i) => i.name === 'Polling fallback');
  assert.deepStrictEqual([cloud.value, cloud.tone], ['Fallback unavailable', 'neutral']);
  assert.match(cloud.note, /Not needed now: the local handoff works/);
  const handoff = r.indicators.find((i) => i.name === 'Handoff');
  assert.deepStrictEqual([handoff.value, handoff.tone], ['Active', 'ok']);
  assert.match(handoff.note, /sent to your ChatGPT conversation for review automatically/);
  for (const i of r.indicators) assert.ok(i.note, `${i.name} has a note`);
});

test('engineering text: milestone counts, real evaluation counts or unavailable', () => {
  assert.strictEqual(G.headline({ completed: 3, total: 8, failed: 1, blocked: 0 }), '3 of 8 steps verified by evidence · 1 failed');
  assert.strictEqual(G.headline(null), 'Engineering evidence unavailable');
  const ev = G.evaluation({ available: true, completed: 137, total: 204, groups: { answer: 94, sourceMaterial: 43 }, group_by: 'trace.presentation', basis: 'b' });
  assert.strictEqual(ev.title, '137 / 204 completed');
  assert.deepStrictEqual(ev.lines.slice(0, 2), ['answer: 94', 'sourceMaterial: 43']);
  const none = G.evaluation({ available: false, total: 204, reason: 'No traces.jsonl written during this execution yet.' });
  assert.strictEqual(none.title, 'Evaluation progress unavailable');
  assert.strictEqual(G.evaluation(null), null);
  assert.match(G.remaining({ remaining_criteria: ['1', '6'] }), /2 not yet independently accepted \(1, 6\)/);
  for (const t of [ev.title, ...ev.lines, G.headline({ completed: 1, total: 3 })]) assert.ok(!t.includes('%'), t);
});

test('engineering text: counts by state, current milestone, next, last event', () => {
  const P = require('../../web/monitor/progress.js');
  const g = {
    completed: 2, total: 9,
    counts: { completed: 2, pending: 3, review_pending: 3, in_progress: 1, unavailable: 0 },
    current_phase: 'Search improvements', current_basis: 'order',
    next: { title: 'Focused tests', state: 'pending' },
    last_event: { kind: 'edit', target: 'lib/a.dart', at: 't1' },
  };
  assert.strictEqual(G.breakdown(g), '2 verified · 1 in progress · 3 pending · 3 review pending');
  assert.strictEqual(G.current(g), 'Search improvements (next in the assignment; no evidence for it yet)');
  assert.strictEqual(G.current({ ...g, current_basis: 'evidence' }), 'Search improvements');
  assert.strictEqual(G.next(g, P.STATE), 'Focused tests — Pending');
  assert.strictEqual(G.next({ next: null }, P.STATE), 'No other pending milestone');
  assert.strictEqual(G.lastEvent(g), 'Edited: lib/a.dart (t1)');
  assert.strictEqual(G.lastEvent({}), 'None yet');
  // Waiting states are not warnings; an unaccepted review is.
  assert.deepStrictEqual(P.STATE.review_pending, ['Awaiting review', 'unknown']);
  assert.deepStrictEqual(P.STATE.awaiting_verification, ['Awaiting verification', 'info']);
  assert.deepStrictEqual(P.STATE.not_accepted, ['Not independently verified', 'neutral']);
});

const Dl = require('../../web/monitor/delivery.js');

test('delivery: GitHub and a fetch are not receipt; confirmation or a review is', () => {
  const st = (o) => ({ stages: Object.entries(o).map(([id, state]) => ({ id, state })) });
  assert.strictEqual(Dl.received(st({ published: 'done', fetched: 'done', delivered: 'waiting', review: 'pending' })), 'Not confirmed as received by ChatGPT yet');
  assert.match(Dl.received(st({ delivered: 'done', review: 'pending' })), /message is confirmed in your conversation/);
  assert.match(Dl.received(st({ delivered: 'waiting', review: 'accepted' })), /a review is recorded/);
  assert.deepStrictEqual(Dl.label({ state: 'mac_only' }), ['This Mac only', 'unknown']);
  assert.deepStrictEqual(Dl.label({ state: 'done' }), ['Done', 'completed']);
});

test('delivery: cancellation and recovery states are named, never generic', () => {
  assert.deepStrictEqual(Dl.label({ state: 'owner_recovery_required' }), ['Cancelled — awaiting owner decision', 'warn']);
  assert.deepStrictEqual(Dl.label({ state: 'ready' }), ['Proposed and authorized, ready', 'warn']);
  assert.deepStrictEqual(Dl.label({ state: 'blocked_protected' }), ['Blocked: protected operation', 'warn']);
  assert.deepStrictEqual(Dl.label({ state: 'owner_judgment' }), ['Awaiting owner decision', 'warn']);
  assert.deepStrictEqual(Dl.label({ state: 'owner_approval_required' }), ['Owner approval required', 'warn']);
  assert.deepStrictEqual(Dl.label({ state: 'delivered' }), ['Delivered', 'completed']);
  assert.deepStrictEqual(Dl.label({ state: 'unconfirmed' }), ['Delivery unconfirmed', 'warn']);
});

test('engineering headline counts evidence-unavailable separately', () => {
  assert.strictEqual(
    G.headline({ completed: 2, total: 15, failed: 0, blocked: 0, unavailable: 13 }),
    '2 of 15 steps verified by evidence · 13 evidence unavailable',
  );
});
