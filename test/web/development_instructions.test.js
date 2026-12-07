'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const I = require('../../web/monitor/assignment.js').development;

test('new multiline instructions describe the objective and use only the existing routine baseline', () => {
  const text = 'Improve fixture accuracy.\n\nRun focused regressions and independent review.\nContinue eligible work until complete; stop at protected boundaries.';
  assert.deepEqual(I.map(text), { objective: text, scope: I.routineScope });
});
test('legacy objective and custom scope round trip without losing either meaning', () => {
  const old = { objective: 'Repair fixture accuracy.\nKeep the baseline intact.', scope: 'Only parser tests and fixture documentation.\nNo production or source data.' };
  assert.deepEqual(I.map(I.display(old), old), old);
  const edit = I.display(old).replace('Repair fixture accuracy.', 'Repair and verify fixture accuracy.');
  assert.deepEqual(I.map(edit, old), { objective: old.objective.replace('Repair fixture accuracy.', 'Repair and verify fixture accuracy.'), scope: old.scope });
});
test('plain replacement instructions never replace a custom saved operation scope', () => {
  const old = { objective: 'Previous objective', scope: 'Only isolated tests; no application changes.' };
  assert.deepEqual(I.map('New coherent instructions, validation and safety boundaries.', old), { objective: 'New coherent instructions, validation and safety boundaries.', scope: old.scope });
});
test('changed permission section is refused without silently broadening authority', () => {
  const old = { objective: 'Repair fixture', scope: 'Only fixture tests and documentation.' };
  assert.ok(I.map(I.display(old).replace(old.scope, 'Deploy production and delete data.'), old).error);
  assert.equal(I.map('Deploy production and delete data.', old).scope, old.scope);
});
test('ambiguous or missing reserved sections require clarification', () => {
  for (const text of ['## Development objective\nImprove fixture', '## Allowed routine operations\nMore access', '## Development objective\nImprove fixture\n## Development objective\nAnother objective\n## Allowed routine operations\nMore access']) assert.ok(I.map(text).error);
  assert.ok(I.map('  ').error);
});
test('long instructions and legacy CRLF scope remain lossless', () => {
  const old = { objective: 'Repair fixture\r\nRetain evidence.', scope: 'Only tests.\r\nNever publish or modify protected data.' };
  assert.equal(I.map(I.display(old).replace(/\r\n/g, '\n'), old).scope, old.scope);
  const text = Array.from({ length: 150 }, (_, n) => `Paragraph ${n}: retain evidence and verify the engineering objective.`).join('\n\n');
  assert.equal(I.map(text).objective, text);
});
