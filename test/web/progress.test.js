// Unit tests for the dashboard's milestone progress text (node --test).
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const P = require('../../web/monitor/progress.js');

const fmt = (ms) => `${Math.round(ms / 60000)}m`;

test('progress is a milestone count, never a percentage', () => {
  const p = { structure: 'milestones', completed: 3, total: 8, failed: 1, blocked: 0 };
  assert.strictEqual(P.headline(p), '3 of 8 milestones completed · 1 failed');
  assert.strictEqual(P.headline({ structure: 'unavailable' }), 'Progress unavailable');
  assert.strictEqual(P.headline(null), 'Progress unavailable');
  for (const t of [
    P.headline(p),
    P.elapsed({ elapsed_ms: 90 * 60000, limit_minutes: 180 }, fmt),
    P.elapsed({ elapsed_ms: 179 * 60000, limit_minutes: 180, stopped: true }, fmt),
  ]) assert.ok(!t.includes('%'), t);
});

test('elapsed time is labelled as time against the limit', () => {
  assert.strictEqual(
    P.elapsed({ elapsed_ms: 90 * 60000, limit_minutes: 180 }, fmt),
    '90m elapsed of the 180-minute limit',
  );
  assert.strictEqual(P.elapsed({ elapsed_ms: null }, fmt), 'Not started');
});

test('failed tests are reported as failed', () => {
  const t = { runs: 3, passed: 1, failed: 2, unknown: 0, running: 0, unresolved_failures: 1,
    latest_cases: { passed: 40, failed: 2, skipped: 1, total: 43 } };
  assert.match(P.tests(t), /2 failed/);
  assert.match(P.tests(t), /1 failure\(s\) without a later verified pass/);
  assert.strictEqual(P.cases(t), 'Latest reported test run: 40 passed, 2 failed, 1 skipped (43 cases)');
  assert.strictEqual(P.cases({ latest_cases: null }), null);
});

test('a criterion is accepted only by the ChatGPT review', () => {
  const claimed = P.criterion({
    claude: { state: 'claimed' }, bridge: { state: 'verified' }, review: { state: 'awaiting' },
  });
  assert.strictEqual(claimed.accepted, false);
  assert.deepStrictEqual(claimed.claude[0], 'Claimed by Claude (unverified)');
  assert.deepStrictEqual(claimed.bridge[0], 'Verified by Bridge');
  assert.deepStrictEqual(claimed.review[0], 'Awaiting independent ChatGPT review');
  const accepted = P.criterion({
    claude: { state: 'not_reported' }, bridge: { state: 'not_checkable' }, review: { state: 'accepted' },
  });
  assert.strictEqual(accepted.accepted, true);
  const failed = P.criterion({
    claude: { state: 'claimed' }, bridge: { state: 'failed' }, review: { state: 'not_met' },
  });
  assert.strictEqual(failed.bridge[1], 'failed');
  assert.strictEqual(failed.accepted, false);
});
