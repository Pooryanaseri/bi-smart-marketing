import test from 'node:test';
import assert from 'node:assert/strict';
import { assess, diagnose } from '../src/modules/support/diagnosis.ts';
import { readFinding, priority } from '../src/modules/support/finding.ts';
import { client, asClaims, ownerOf } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const previous = {
  n: 20,
  days: 12,
  sales: 1000,
  identified: 20,
  buyers: 12,
  repeat: 5,
  top: 330,
  margin: 22,
};
const current = { ...previous, sales: 700, repeat: 2, top: 400, margin: 15 };
test('without usable sales history a diagnosis remains manual', () => {
  assert.equal(assess(previous, current, false).level, 'empty');
  for (const partial of [{ n: 9 }, { days: 3 }, { sales: 0 }])
    assert.deepEqual(assess({ ...previous, ...partial }, current, true), { level: 'limited', alerts: [] });
});
test('warnings are evidence, not saved findings; avoid missing costs and unidentified buyers', () => {
  assert.deepEqual(
    assess(previous, current, true).alerts.map((a) => a.topic),
    ['sales', 'basket', 'margin', 'return', 'risk'],
  );
  assert.deepEqual(
    assess(previous, { ...current, identified: 14, margin: null }, true).alerts.map((a) => a.topic),
    ['sales', 'basket'],
  );
  assert.deepEqual(assess(previous, previous, true).alerts, []);
});
test('introduction is optional and cannot become a priority', () => {
  const f = new FormData();
  f.set('kind', 'intro');
  assert.throws(() => readFinding(f));
  f.set('detail', 'معرفی');
  const body = readFinding(f);
  assert.equal(priority([{ body }], '2026-12-29'), null);
});
test('real store query allows an empty period without requesting any invoice', async () => {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(seedUuid('seller:negarin')), async () => {
      assert.equal((await diagnose(db, '1900-01-01')).level, 'empty');
      await diagnose(db, '2026-12-29');
    });
  } finally {
    await db.end();
  }
});
