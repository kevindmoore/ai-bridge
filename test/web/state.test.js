// Unit tests for the dashboard's pure logic (node --test; no dependencies).
'use strict';
const test = require('node:test');
const assert = require('node:assert');
const M = require('../../web/monitor/state.js');

const overview = (active, executions) => ({
  projects: [{ id: 'p', active_execution: active, executions }],
});
const ex = (id, created) => ({ id, created_at: created });

test('repeated and out-of-order SSE events are accepted once', () => {
  const f = M.seqFilter();
  assert.deepStrictEqual([100, 100, 200, 150, 200, 300].map((s) => f.accept(s)),
    [true, false, true, false, false, true]);
  f.reset();
  assert.strictEqual(f.accept(100), true);
});

test('stale responses are ignored after a newer request or a switch', () => {
  const g = M.requestGuard();
  const a = g.begin('results');
  const b = g.begin('results');
  assert.strictEqual(g.isCurrent('results', a), false);
  assert.strictEqual(g.isCurrent('results', b), true);
  const c = g.begin('files');
  g.invalidateAll(); // execution switched
  assert.strictEqual(g.isCurrent('files', c), false);
});

test('follows a new execution of the selected project', () => {
  const o = overview('new', [ex('new', '2026-10-22T20:00'), ex('old', '2026-10-22T18:00')]);
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: 'old', follow: true, pinned: false }), 'new');
});

test('a manually pinned historical execution is kept', () => {
  const o = overview('new', [ex('new', '2026-10-22T20:00'), ex('old', '2026-10-22T18:00')]);
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: 'old', follow: true, pinned: true }), null);
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: 'old', follow: false, pinned: false }), null);
  assert.strictEqual(M.newerActive(o, 'p', 'old'), 'new');
});

test('never switches projects; picks newest when nothing selected', () => {
  const o = { projects: [{ id: 'p', active_execution: null, executions: [ex('a', '2')] },
    { id: 'q', active_execution: 'qq', executions: [ex('qq', '3')] }] };
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: 'a', follow: true, pinned: false }), null);
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: null, follow: true, pinned: false }), 'a');
});

test('completed executions: a newer finished run is followed, same run is stable', () => {
  const o = overview(null, [ex('b', '2026-10-22T21:00'), ex('a', '2026-10-22T20:00')]);
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: 'a', follow: true, pinned: false }), 'b');
  assert.strictEqual(M.nextExecution({ overview: o, projectId: 'p', current: 'b', follow: true, pinned: false }), null);
});

test('search matches every term across tool, file, command, message and error', () => {
  const t = M.searchText({ title: 'Running Flutter tests', tool: 'Bash', target: 'flutter test test/a_test.dart', detail: 'Some tests failed', agent: 'Explore' });
  assert.ok(M.matches(t, 'bash a_test'));
  assert.ok(M.matches(t, 'FAILED'));
  assert.ok(!M.matches(t, 'b_test'));
  assert.ok(M.matches(t, ''));
});

test('search stays fast with thousands of events', () => {
  const texts = Array.from({ length: 5000 }, (_, i) => M.searchText({ title: `Event ${i}`, target: `lib/file_${i}.dart`, detail: 'x'.repeat(200) }));
  const t0 = process.hrtime.bigint();
  const hits = texts.filter((t) => M.matches(t, 'file_4999'));
  const ms = Number(process.hrtime.bigint() - t0) / 1e6;
  assert.strictEqual(hits.length, 1);
  assert.ok(ms < 50, `search took ${ms} ms`);
});

test('only changed summary sections re-render', () => {
  const sig = {};
  const sections = { a: (s) => s.a, b: (s) => s.b };
  assert.deepStrictEqual(M.changedSections(sig, { a: 1, b: 1 }, sections), ['a', 'b']);
  assert.deepStrictEqual(M.changedSections(sig, { a: 1, b: 1 }, sections), []);
  assert.deepStrictEqual(M.changedSections(sig, { a: 1, b: 2 }, sections), ['b']);
});

test('preferences survive a broken storage', () => {
  const p = M.prefs({ getItem() { throw new Error('denied'); }, setItem() { throw new Error('denied'); } });
  assert.strictEqual(p.read('tab', 'files'), 'files');
  p.write('tab', 'x'); // must not throw
});
