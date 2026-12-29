import { provisionCoach } from './helpers.mjs';
import { legacyBillingTransaction } from './legacy-billing.mjs';
// Migration 0138: stores bring stores — a new store names where it came from; on its first payment both stores get
// one free month, once. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { tokenHash } from '../src/lib/local-auth.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { client } from './helpers.mjs';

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
  const verifier='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
  assert.equal((await q1('SELECT public.local_password_signup(NULL,$1,$2,$3,$4,$5,$6) AS s',[email,store,'other',verifier,H(email),H(email+'ip')])).s,'ok');
  const lookup=(await pub('SELECT public.local_password_lookup($1,$2,NULL) AS r',[email,H(email)])).r;
  const v=(await pub('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[lookup.user_id,verifier,H(email+'refresh')])).r;
  return { sub: v.user_id, role: 'authenticated', seller_id: v.claims.seller_id, seller_role: 'owner' };
}

test('a legacy referral cannot extend either subscription after retirement', async () => {
  return legacyBillingTransaction(db,async()=> {
    const refCode = (await q1('SELECT ref_code FROM public.sellers WHERE id = $1', [A])).ref_code;
    const owner = await signUp('newshop@test.ir', 'فروشگاه تازه');
    const call = (k, c) => as('authenticated', owner, () => q1('SELECT public.record_store_referral($1, $2) AS s', [k, c])).then((r) => r.s);
    assert.equal(await call('s',refCode),'retired');
    await db.query("INSERT INTO public.store_referrals(seller_id,referred_seller_id,source) VALUES ($1,$2,'s')",[A,owner.seller_id]);
    const baseline = await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id=$1',[A]);
    await db.query("UPDATE public.billing_plans SET monthly_toman = 490000, active = true WHERE key = 'standard'");
    const pay = (await as('authenticated', owner, () => q1("SELECT public.billing_start('standard', 3, 'sandbox', 'ref-pay-0001') AS r"))).r;
    await as('authenticated', owner, () => q1("SELECT public.billing_set_authority($1, 'sandbox_rrrrrrrrrrrr')", [pay.id]));
    assert.equal((await pub("SELECT public.billing_confirm('sandbox_rrrrrrrrrrrr', 'REF-9', true) AS r")).r.status, 'paid');
    const supporter = (await as('authenticated', owner, () => provisionCoach(db,'09120000987').then(id=>({id:id})))).id;
    await as('authenticated', { ...owner, sub: supporter, seller_role: 'support' },
      () => q1('SELECT public.support_activate_subscription($1)', [pay.id]));
    assert.deepEqual(await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id=$1',[A]),baseline);
    assert.equal((await q1("SELECT paid_until=trial_ends_at+interval '3 months' AS ok FROM public.subscriptions WHERE seller_id=$1",[owner.seller_id])).ok,true);
    assert.equal((await q1('SELECT rewarded_at FROM public.store_referrals WHERE referred_seller_id=$1',[owner.seller_id])).rewarded_at,null);
  });
});
