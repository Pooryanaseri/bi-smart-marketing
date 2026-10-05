// Supabase custom access token hook: the tenant and role come from
// seller_members, never from the client (GR-03); only staff/owner semantics.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const OWNER_A = seedUuid('user:negarin:owner');
const STAFF_A = seedUuid('user:negarin:staff');
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

async function hook(userId, extraClaims = {}) {
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE supabase_auth_admin');
    const event = { user_id: userId, claims: { sub: userId, role: 'authenticated', ...extraClaims } };
    return (await db.query('SELECT public.custom_access_token_hook($1::jsonb) AS e', [JSON.stringify(event)])).rows[0].e.claims;
  } finally {
    await db.query('ROLLBACK');
  }
}

test('hook adds seller_id and seller_role from the membership table', async () => {
  const owner = await hook(OWNER_A);
  assert.equal(owner.seller_id, A);
  assert.equal(owner.seller_role, 'owner');
  assert.equal(owner.sub, OWNER_A, 'existing claims are preserved');
  const staff = await hook(STAFF_A);
  assert.deepEqual([staff.seller_id, staff.seller_role], [A, 'staff']);
});

test('hook strips a tenant the client tried to smuggle in, for users without membership', async () => {
  const stranger = await hook('11111111-1111-4111-8111-111111111111', { seller_id: B, seller_role: 'owner' });
  assert.equal(stranger.seller_id, undefined);
  assert.equal(stranger.seller_role, undefined);
  const garbage = await hook('not-a-uuid');
  assert.equal(garbage.seller_id, undefined);
});

test('revoked memberships and suspended sellers grant no tenant', async () => {
  await db.query('BEGIN');
  try {
    await db.query("UPDATE public.seller_members SET status = 'revoked' WHERE user_id = $1", [STAFF_A]);
    await db.query("UPDATE public.sellers SET status = 'suspended' WHERE id = $1", [B]);
    await db.query('SET LOCAL ROLE supabase_auth_admin');
    const call = async (u) => (await db.query('SELECT public.custom_access_token_hook($1::jsonb) AS e',
      [JSON.stringify({ user_id: u, claims: {} })])).rows[0].e.claims;
    assert.equal((await call(STAFF_A)).seller_id, undefined);
    assert.equal((await call(seedUuid('user:arian:owner'))).seller_id, undefined);
    assert.equal((await call(OWNER_A)).seller_id, A);
  } finally {
    await db.query('ROLLBACK');
  }
});

test('only supabase_auth_admin may run the hook', async () => {
  await asClaims(db, tenant(A), () =>
    expectSqlError(db, "SELECT public.custom_access_token_hook('{}'::jsonb)", [], '42501'));
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE anon');
    await expectSqlError(db, "SELECT public.custom_access_token_hook('{}'::jsonb)", [], '42501');
  } finally {
    await db.query('ROLLBACK');
  }
});

test('members see only their own seller membership list', async () => {
  const r = await asClaims(db, tenant(A), () => db.query('SELECT DISTINCT seller_id FROM public.seller_members'));
  assert.deepEqual(r.rows.map((x) => x.seller_id), [A]);
});

test('staff cannot approve campaigns; only owners can (GR-07)', async () => {
  const staffClaims = { sub: STAFF_A, role: 'authenticated', seller_id: A, seller_role: 'staff' };
  await asClaims(db, staffClaims, async () => {
    const id = (await db.query(
      `INSERT INTO public.campaigns (name, objective, audience, message, channel, incentive_type)
       VALUES ('هدیه', 'winback', '{"segments":["At Risk"]}', 'یک هدیه کوچک کنار گذاشته‌ایم.', 'sms', 'gift') RETURNING id`)).rows[0].id;
    const sub = (await db.query("SELECT public.submit_campaign($1, '2026-10-01') AS r", [id])).rows[0].r;
    assert.equal(sub.status, 'pending_approval');
    await expectSqlError(db, 'SELECT public.decide_campaign($1, true)', [id], '42501');
  });
});
