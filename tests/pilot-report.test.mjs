// The pilot report (scripts/pilot-report.mjs): what blocks a store, in plain Persian, from counts only.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { markdown, pilotVerdict, storeFrom } from '../scripts/pilot-report.mjs';

const base = { name: 'فروشگاه', weeks: 3, sub: 'trial', products: 20, costMissing: 0, customers: 50, consenting: 20, invoices30: 45, identifiedPct: 70,
  daysSinceSale: 1, proposed: 6, decided: 4, done: 3, measured: 1, measuredValue: 820000, daysSinceUse: 2 };

test('a store that meets the bar has no ✗; each shortfall says what to do', () => {
  assert.ok(pilotVerdict(base).every((v) => v.ok !== false));
  const weak = pilotVerdict({ ...base, invoices30: 12, identifiedPct: 20, costMissing: 4, decided: 0, measured: 0, daysSinceUse: 15 });
  const bad = weak.filter((v) => v.ok === false);
  assert.equal(bad.length, 5);
  assert.ok(bad.every((v) => v.todo));
  assert.match(bad[0].text, /۱۲ فاکتور/);
  // no findings yet with little data is expected, not a failure
  assert.equal(pilotVerdict({ ...base, proposed: 0, decided: 0 }).find((v) => /پیشنهادی ساخته نشده/.test(v.text)).ok, null);
  // a measured loss is shown as such
  assert.equal(pilotVerdict({ ...base, measuredValue: -5000 }).find((v) => /ارزش سنجیده/.test(v.text)).ok, false);
});

test('rows become numbers; the Markdown names each store and its week', () => {
  const s = storeFrom({ name: 'الف', created_at: new Date(Date.now() - 15 * 86_400_000), sub: 'trial', products: '3', cost_missing: '1', customers: '9',
    consenting: '2', n30: '10', id30: '4', last_sale: null, proposed: '0', decided: '0', done: '0', measured: '0', measured_value: '0', last_use: null });
  assert.deepEqual([s.weeks, s.identifiedPct, s.daysSinceSale, s.daysSinceUse], [2, 40, null, null]);
  const md = markdown([s], new Date('2026-10-24'));
  assert.match(md, /## الف/);
  assert.match(md, /هفته ۳ از ۸/);
  assert.match(md, /دوره رایگان/);
});
