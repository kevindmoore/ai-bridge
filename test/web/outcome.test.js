// Unit tests for the Review & Next Action summary and status semantics.
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const O = require('../../web/monitor/outcome.js');
const P = require('../../web/monitor/progress.js');

const base = { lifecycle: 'completed', review: 'not_reviewed', tests: { latest_cases: { passed: 89, failed: 0, skipped: 9 } }, files: 7, engineering: { total: 15, completed: 0 } };

test('a clean exit is not acceptance', () => {
  const o = O.summarize(base);
  assert.strictEqual(o.label, 'Awaiting review');
  assert.match(o.next, /independent ChatGPT review/);
  assert.ok(!/accepted/i.test(o.facts.map((f) => f[1]).join(' ')));
});

test('a correction request keeps the work and names the issues', () => {
  const o = O.summarize({ ...base, review: 'needs_correction', decision: { acceptance_met: false, open_issues: ['a', 'b'] } });
  assert.strictEqual(o.label, 'Needs correction');
  assert.match(o.next, /ChatGPT must produce the proposal/);
  const f = Object.fromEntries(o.facts);
  assert.match(f['Work performed'], /89 passed.*7 files changed/);
  assert.strictEqual(f['Corrections'], '2 open issues');
  assert.strictEqual(f['Independent review'], 'Needs correction');
  assert.strictEqual(O.issuesTitle(2), 'Independent review found two issues requiring attention.');
  assert.strictEqual(O.issuesTitle(1), 'Independent review found one issue requiring attention.');
});

test('accepted work needs authorization for the next assignment', () => {
  const o = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: true }, continuation: { state: 'not_proposed', blocked_because: 'no plan' } });
  assert.strictEqual(o.label, 'Accepted');
  assert.match(o.next, /Blocked: no plan/);
  const a = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: true }, continuation: { state: 'authorized' } });
  assert.match(a.next, /authorized/);
});

test('running and cancelled runs have their own next action', () => {
  assert.match(O.summarize({ ...base, lifecycle: 'running', review: 'not_finished' }).next, /in progress/);
  assert.match(O.summarize({ ...base, ownerCancelled: true }).next, /explicit authorization/);
});

test('a criterion is Failed or Verified only on evidence about it', () => {
  const rejected = { bridge: { state: 'not_checkable' }, review: { state: 'not_met' } };
  assert.deepStrictEqual(P.criterionStatus(rejected, true), ['Not independently verified', 'neutral']);
  assert.deepStrictEqual(P.criterionStatus({ bridge: { state: 'failed' }, review: { state: 'not_met' } }, true), ['Failed', 'failed']);
  assert.deepStrictEqual(P.criterionStatus({ bridge: { state: 'verified' }, review: { state: 'awaiting' } }, true), ['Verified', 'completed']);
  assert.deepStrictEqual(P.criterionStatus({ bridge: { state: 'not_checkable' }, review: { state: 'accepted' } }, true), ['Verified', 'completed']);
  assert.deepStrictEqual(P.criterionStatus({ bridge: { state: 'pending' } }, true), ['Incomplete', 'info']);
});

test('a review asking for corrections is not a failed step', () => {
  assert.strictEqual(P.stateOf({ id: 'review', state: 'failed' }), 'needs_correction');
  assert.strictEqual(P.stateOf({ id: 'tests', state: 'failed' }), 'failed');
  const p = { structure: 'milestones', completed: 7, total: 8, failed: 1, blocked: 0, milestones: [{ id: 'review', state: 'failed' }] };
  assert.strictEqual(P.headline(p), '7 of 8 milestones completed');
});

test('no verdict, cancelled and accepted-with-issues are described consistently', () => {
  const nv = O.summarize({ ...base, review: 'reviewed', decision: {} });
  assert.strictEqual(nv.label, 'Reviewed');
  assert.match(nv.next, /without an acceptance verdict/);
  assert.strictEqual(Object.fromEntries(nv.facts)['Independent review'], 'Reviewed');
  const c = O.summarize({ ...base, lifecycle: 'cancelled' });
  assert.match(c.next, /cancelled/);
  assert.notStrictEqual(c.label, 'Awaiting review');
  const a = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: true, open_issues: ['x'] } });
  assert.match(Object.fromEntries(a.facts)['Corrections'], /1 issue noted with the acceptance/);
});

test('a prepared correction is inspected rather than described as still missing', () => {
  const prepared = O.summarize({ ...base, review: 'needs_correction', decision: { acceptance_met: false }, continuation: { state: 'proposed', planned: { status: 'planned' } } });
  assert.match(prepared.next, /Inspect the complete correction proposal/);
  const launched = O.summarize({ ...base, review: 'needs_correction', decision: { acceptance_met: false }, continuation: { state: 'launched', successor: 'exec_next' } });
  assert.match(launched.next, /successor exec_next was launched/);
});


test('negative adoption is separate from defective engineering', () => {
  const rejected = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: false }, outcome: 'valid_rejected_experiment' });
  assert.equal(rejected.label, 'Experiment evaluated and rejected');
  assert.equal(Object.fromEntries(rejected.facts)['Functional improvement'], 'Not demonstrated');
  assert.match(Object.fromEntries(rejected.facts)['Independent review'], /Investigation accepted/);
  const unknown = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: false } });
  assert.doesNotMatch(unknown.label, /correction/);
  assert.match(unknown.next, /classification/);
});

test('current policy gates and historical successor state take precedence', () => {
  const accepted = { ...base, review: 'reviewed', decision: { acceptance_met: true } };
  for (const gate of ['owner_judgment', 'protected_operation', 'owner_recovery']) {
    assert.match(O.summarize({ ...accepted, continuation: { blocked_by: gate, blocked_because: 'Exact protected target' } }).next, /Waiting for owner decision.*Exact protected target/);
  }
  assert.match(O.summarize({ ...accepted, continuation: { blocked_by: 'assignment_approval', blocked_because: 'exact proposal' } }).next, /Approve proposed/);
  assert.match(O.summarize({ ...accepted, automation: 'paused' }).next, /paused/);
  assert.match(O.summarize({ ...accepted, automation: 'stopped' }).next, /stopped/);
  assert.match(O.summarize({ ...accepted, postReview: { state: 'goal_completed' } }).next, /Completed development objective/);
  assert.match(O.summarize({ ...accepted, successor: { id: 'older-next', lifecycle: 'completed' } }).next, /older-next is completed/);
  assert.match(O.summarize({ ...accepted, successor: { id: 'live-next', lifecycle: 'running' } }).next, /Running authorized successor live-next/);
  assert.match(O.summarize({ ...accepted, historical: true }).next, /Historical execution/);
});

test('evidence stays incomplete and acceptance never invents product improvement', () => {
  const a = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: true } });
  assert.match(Object.fromEntries(a.facts)['Evidence completeness'], /Missing or incomplete/);
  assert.match(Object.fromEntries(a.facts)['Functional improvement'], /Not separately recorded/);
  const live = O.summarize({ ...base, lifecycle: 'running', decision: { acceptance_met: true, open_issues: ['stale'] } });
  assert.match(Object.fromEntries(live.facts)['Independent review'], /Pending/);
  assert.match(Object.fromEntries(live.facts)['Milestone acceptance'], /Pending/);
});


test('queued and held successors never claim to be running', () => {
  const o = O.summarize({ ...base, review: 'reviewed', decision: { acceptance_met: true }, automation: 'paused', successor: { id: 'held-next', lifecycle: 'queued', held_reason: 'Owner-authorized effort changed' } });
  assert.match(o.next, /queued and held: Owner-authorized effort changed/);
  assert.match(o.next, /Automation is paused/);
  assert.doesNotMatch(o.next, /Running authorized/);
});


test('historical failed checks remain visible without becoming current unresolved defects', () => {
  const o=O.summarize({...base,review:'reviewed',decision:{acceptance_met:true},verification:{evidence_finalized:true,checks_passed:11,checks_failed:12,checks_unknown:2},errors:{active_unresolved:0,unverified:1,corrected_and_verified:12}});
  const f=Object.fromEntries(o.facts);
  assert.match(f['Evidence completeness'],/12 failed.*Failure history is separate/);
  assert.equal(f['Current evidence issues'],'0 unresolved; 1 unverified; 12 corrected and verified (history)');
  assert.equal(o.label,'Accepted');
});
