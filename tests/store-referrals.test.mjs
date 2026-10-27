// Migration 0138: stores bring stores — a new store names where it came from; on its first payment both stores get
// one free month, once. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { tokenHash } from '../src/lib/local-auth.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const H = (s) => tokenHash(s);
async function as(role, claims, fn) {
  await db.query(`SET LOCAL ROLE ${role}`);
  if (claims) await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
  try { return await fn(); } finally { await db.query('RESET ROLE'); await db.query("SELECT set_config('request.jwt.claims', '', true)"); }
}
const pub = (sql, params) => as('app_public_actions', null, () => q1(sql, params));
async function signUp(email, store) {
  await pub('SELECT public.local_signup_request($1, $2, $3, $4, $5)', [H(`e:${email}`), email, store, H('123456'), H(`ip:${email}`)]);
  const v = (await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', [email, H('123456'), H(`r:${email}`)])).r;
  return { sub: v.user_id, role: 'authenticated', seller_id: v.claims.seller_id, seller_role: 'owner' };
}

test('a referral is recorded once, from a store code or a public page; the first payment gives both stores a month', async () => {
  await db.query('BEGIN');
  try {
    const refCode = (await q1('SELECT ref_code FROM public.sellers WHERE id = $1', [A])).ref_code;
    const joined0 = (await as('authenticated', ownerOf(A), () => q1('SELECT public.store_referral_status() AS r'))).r;
    const owner = await signUp('newshop@test.ir', 'فروشگاه تازه');
    const call = (k, c) => as('authenticated', owner, () => q1('SELECT public.record_store_referral($1, $2) AS s', [k, c])).then((r) => r.s);
    assert.equal(await call('s', 'ZZZZZZZZZZ'), 'unknown');
    assert.equal(await call('x', refCode), 'invalid');
    const own = (await q1('SELECT ref_code FROM public.sellers WHERE id = $1', [owner.seller_id])).ref_code;
    assert.equal(await call('s', own), 'self');
    assert.equal(await call('s', refCode), 'recorded');
    assert.equal(await call('s', refCode), 'already');
    const st = await as('authenticated', ownerOf(A), () => q1('SELECT public.store_referral_status() AS r')).then((r) => r.r);
    assert.equal(st.joined, joined0.joined + 1);
    assert.equal(st.rewarded, joined0.rewarded);

    const before = await q1('SELECT coalesce((SELECT greatest(now(), trial_ends_at, coalesce(paid_until, now())) FROM public.subscriptions WHERE seller_id = $1), now()) AS t', [A]);
    await db.query("UPDATE public.billing_plans SET monthly_toman = 490000, active = true WHERE key = 'standard'");
    const pay = (await as('authenticated', owner, () => q1("SELECT public.billing_start('standard', 3, 'sandbox', 'ref-pay-0001') AS r"))).r;
    await as('authenticated', owner, () => q1("SELECT public.billing_set_authority($1, 'sandbox_rrrrrrrrrrrr')", [pay.id]));
    assert.equal((await pub("SELECT public.billing_confirm('sandbox_rrrrrrrrrrrr', 'REF-9', true) AS r")).r.status, 'paid');
    const ref = await q1(`SELECT paid_until >= $2::timestamptz + interval '1 month' - interval '1 minute' AS ok FROM public.subscriptions WHERE seller_id = $1`, [A, before.t]);
    assert.equal(ref.ok, true, 'the referrer got one month');
    const nw = await q1(`SELECT paid_until = trial_ends_at + interval '1 month' + interval '3 months' AS ok FROM public.subscriptions WHERE seller_id = $1`, [owner.seller_id]);
    assert.equal(nw.ok, true, 'the new store: its 3 paid months on top of the free one');
    assert.equal((await q1('SELECT rewarded_at IS NOT NULL AS r FROM public.store_referrals WHERE referred_seller_id = $1', [owner.seller_id])).r, true);
    // a second payment gives nothing more
    const until = (await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A])).paid_until;
    const p2 = (await as('authenticated', owner, () => q1("SELECT public.billing_start('standard', 3, 'sandbox', 'ref-pay-0002') AS r"))).r;
    await as('authenticated', owner, () => q1("SELECT public.billing_set_authority($1, 'sandbox_ssssssssssss')", [p2.id]));
    await pub("SELECT public.billing_confirm('sandbox_ssssssssssss', 'REF-10', true) AS r");
    assert.equal((await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A])).paid_until.getTime(), until.getTime());
    // too late once paid
    const other = await signUp('late@test.ir', 'فروشگاه دیگر');
    await db.query("UPDATE public.sellers SET created_at = now() - interval '3 days' WHERE id = $1", [other.seller_id]);
    assert.equal(await as('authenticated', other, () => q1("SELECT public.record_store_referral('s', $1) AS s", [refCode])).then((r) => r.s), 'too_late');
  } finally {
    await db.query('ROLLBACK');
  }
});
