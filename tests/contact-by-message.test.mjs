// Migration 0155: the five regulars reached by a ready personal message when calling is hard.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { messageLinks, messageScript } from '../src/modules/calls/index.ts';
import { asClaims, client, expectSqlError, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('the message: personal, true facts only, opened ready in SMS or WhatsApp', () => {
  const t = messageScript('مریم احمدی', 'پوشاک نگارین', 'شال و روسری');
  assert.match(t, /^سلام مریم عزیز، از پوشاک نگارین پیام می‌دهم/);
  assert.ok(!/تخفیف|فقط امروز|آخرین/.test(t), 'no discount, no deadline');
  const l = messageLinks('۰۹۱۲۳۴۵۶۷۸۹', t);
  assert.equal(l.whatsapp.split('?')[0], 'https://wa.me/989123456789');
  assert.equal(l.sms.split('?')[0], 'sms:09123456789');
  assert.equal(decodeURIComponent(l.sms.split('body=')[1]), t);
  for (const ph of ['+989123456789', '00989123456789', '989123456789', '9123456789']) {
    const x = messageLinks(ph, 'x');
    assert.deepEqual([x.sms.split('?')[0], x.whatsapp.split('?')[0]], ['sms:09123456789', 'https://wa.me/989123456789'], ph);
  }
});

test('«پیام فرستادم» is recorded, starts the cool-down, and counts apart from calls; an answer the same day still records', async () => {
  await asClaims(db, tenant(A), async () => {
    const c = (await db.query("SELECT customer_id FROM public.call_list('2026-10-01', 5) LIMIT 1")).rows[0]?.customer_id
      ?? (await db.query('SELECT id AS customer_id FROM public.customers WHERE erased_at IS NULL LIMIT 1')).rows[0].customer_id;
    const before = (await db.query('SELECT public.call_results(30) AS r')).rows[0].r;
    await db.query("SELECT public.record_call($1, 'messaged', NULL, $2)", [c, `msg:${c}:2026-10-01`]);
    await db.query("SELECT public.record_call($1, 'will_buy', NULL, $2)", [c, `call:${c}:2026-10-01`]);
    await db.query("SELECT public.record_call($1, 'messaged', NULL, $2)", [c, `msg:${c}:2026-10-01`]);   // a double tap: one record
    const r = (await db.query('SELECT public.call_results(30) AS r')).rows[0].r;
    assert.equal(r.messages - (before.messages ?? 0), 1);
    assert.equal(r.calls - before.calls, 1);
    assert.ok(r.reached >= 1);
    assert.ok(!(await db.query("SELECT customer_id FROM public.call_list(current_date, 20)")).rows.some((x) => x.customer_id === c), 'cool-down');
    await expectSqlError(db, "SELECT public.record_call($1, 'texted', NULL, 'k-12345678')", [c], '22023');
  });
});
