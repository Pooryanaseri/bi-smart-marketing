// Migration 0134: «همکار فروش» — a partner's gift link; commission is a share of the net profit of the customers it
// brought (never of sales), payouts are the owner's. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const pub = async (sql, params) => { await claims({}); try { return await asRole(db, 'app_public_actions', () => q1(sql, params)); } finally { await claims(ownerOf(A)); } };
const hex = (s) => createHash('sha256').update(s).digest('hex');

test('a partner link: the gift gate applies, people claim it, commission is the share of their net profit', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = (await q1("SELECT public.create_partner_link('پیج مد سارا', '09121112233', 10, 50000, 14, 90) AS r")).r;
    assert.equal(r.created, true);
    const huge = (await q1("SELECT public.create_partner_link('بزرگ', NULL, 10, 999999999, 14, 90) AS r")).r;
    assert.equal(huge.created, false, 'gift above the profit gate');
    await expectSqlError(db, "SELECT public.create_partner_link('x y', NULL, 80, 50000, 14, 90)", [], '22023');

    const phone = '09351119999';
    await pub('SELECT public.gift_request_code($1, $2, $3, NULL)', [r.code, hex(`p:${phone}`), hex(`c:${phone}:111111`)]);
    const c = (await pub('SELECT public.claim_gift($1, $2, $3, $4, NULL, false) AS r', [r.code, phone, hex(`p:${phone}`), hex(`c:${phone}:111111`)])).r;
    assert.equal(c.status, 'gifted');
    const cust = (await asRole(db, 'none', () => q1("SELECT id, acquisition_source FROM public.customers WHERE seller_id = $1 AND phone_norm = '+989351119999'", [A])));
    assert.equal(cust.acquisition_source, 'پیج مد سارا');
    await asRole(db, 'none', () => db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'PT-1', 'completed', 1000000, 400000, now() + interval '1 minute')`, [A, cust.id]));

    const [p] = (await q1('SELECT public.partner_report() AS r')).r.filter((x) => x.code === r.code);
    assert.deepEqual([p.people, p.buyers, Number(p.net_profit), Number(p.commission), Number(p.paid)], [1, 1, 400000, 40000, 0]);
    const story = (await q1('SELECT public.gift_report(90) AS r')).r.links;
    assert.ok(!story.some((l) => l.code === r.code), 'partners are not listed as story links');

    await q1("SELECT public.record_partner_payout($1, 40000, 'کارت به کارت', 'payout:test:1')", [r.id]);
    await q1("SELECT public.record_partner_payout($1, 40000, 'دوباره', 'payout:test:1')", [r.id]);
    const [p2] = (await q1('SELECT public.partner_report() AS r')).r.filter((x) => x.code === r.code);
    assert.equal(Number(p2.paid), 40000, 'once per key');
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, "SELECT public.create_partner_link('کارمند', NULL, 10, 50000, 14, 90)", [], '42501'));
});
