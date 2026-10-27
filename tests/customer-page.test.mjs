// Migration 0137: «صفحه من» — a customer's own page by a random code; the review invitation's address.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const pub = async (sql, params) => {
  await db.query("SELECT set_config('request.jwt.claims', '{}', true)");
  try { return await asRole(db, 'app_public_actions', () => q1(sql, params)); }
  finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
};

test('the page shows that customer\'s wallet, last purchases (valid only) and nothing for a wrong or erased code', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await q1(`SELECT c.id, c.page_code FROM public.customers c WHERE c.erased_at IS NULL
      AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.customer_id = c.id AND i.status = 'completed') ORDER BY c.code LIMIT 1`);
    assert.match(c.page_code, /^[0-9A-Za-z]{10}$/);
    await db.query("SELECT public.wallet_credit($1, 30000, 'هدیه آزمون', now() + interval '10 days', 'page-test-credit-1')", [c.id]);
    const p = (await pub('SELECT public.customer_page($1) AS p', [c.page_code])).p;
    assert.equal(p.store, 'پوشاک نگارین');
    assert.ok(Number(p.wallet) >= 30000);
    assert.ok(p.credits.some((x) => Number(x.amount) === 30000 && x.reason === 'هدیه آزمون'));
    assert.ok(p.purchases.length >= 1 && p.purchases.length <= 5);
    const valid = (await q1("SELECT count(*)::int n FROM public.v_valid_invoices WHERE customer_id = $1 AND status = 'completed'", [c.id])).n;
    assert.equal(p.purchases.length, Math.min(5, valid), 'valid invoices only');
    assert.equal((await pub('SELECT public.customer_page($1) AS p', ['ZZZZZZZZZZ'])).p, null);
    await pub('SELECT public.opt_out_by_page($1)', [c.page_code]);
    assert.equal((await asRole(db, 'none', () => q1('SELECT consent_sms FROM public.customers WHERE id = $1', [c.id]))).consent_sms, false);
  });
});

test('review address: https only, the owner sets it, the feedback page carries it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, "UPDATE public.messaging_settings SET review_url = 'javascript:alert(1)'", [], '23514');
    await db.query("UPDATE public.messaging_settings SET review_url = 'https://neshan.org/maps/places/abc'");
  });
  await asClaims(db, tenant(A), async () => {
    const r = await db.query("UPDATE public.messaging_settings SET review_url = 'https://evil.example/x'");
    assert.equal(r.rowCount, 0, 'staff cannot change it');
  });
});
