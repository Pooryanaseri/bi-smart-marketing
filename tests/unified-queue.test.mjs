import { test } from 'node:test';
import assert from 'node:assert/strict';
import { queueGroups } from '../src/modules/support/queue.ts';
test('keep each commitment once, avoid marketing to a person already due, never merge unknowns', () => {
  const row = (kind, id, customer = 'a') => ({ kind, id, customer, due: '2026-01-01' });
  const groups = queueGroups([
    row('return', 'a'),
    row('manual', '1'),
    row('lead', '1'),
    row('visit', 'v'),
    row('manual', '2', null),
    row('manual', '3', null),
    row('return', 'b', 'b'),
  ]);
  assert.deepEqual(
    groups.map((g) => g.map((x) => x.kind)),
    [['visit', 'lead'], ['manual'], ['manual'], ['return']],
  );
});
