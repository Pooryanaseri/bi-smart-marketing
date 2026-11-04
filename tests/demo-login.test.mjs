// Migration 0156 + /api/demo-login: one tap into a sample store, never into a real one.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { DEMO_ISSUER, signHs256, verifyAccessToken } from '../src/lib/session-tokens.mjs';
import { asRole, client, expectSqlError } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const OWNER = seedUuid('user:negarin:owner');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const claimsOf = (u) => asRole(db, 'app_public_actions', async () => (await db.query('SELECT public.demo_login_claims($1) AS c', [u])).rows[0].c, 'none');

test('a member of a sample store gets that store\'s claims; a real store never', async () => {
  await db.query('BEGIN');
  try {
    await db.query('RESET ROLE');
    await db.query('UPDATE public.sellers SET is_demo = true WHERE id = $1', [A]);
    const c = await claimsOf(OWNER);
    assert.equal(c.seller_id, A);
    assert.equal(c.seller_role, 'owner');
    await db.query('UPDATE public.sellers SET is_demo = false WHERE id = $1', [A]);
    assert.equal(await claimsOf(OWNER), null, 'a real store is never reached by the demo login');
    await db.query("UPDATE public.sellers SET is_demo = true, status = 'suspended' WHERE id = $1", [A]);
    assert.equal(await claimsOf(OWNER), null, 'nor a suspended sample store');
    assert.equal(await claimsOf('00000000-0000-0000-0000-000000000000'), null);
    for (const role of ['anon', 'authenticated']) {
      await asRole(db, role, () => expectSqlError(db, 'SELECT public.demo_login_claims($1)', [OWNER], '42501'), 'none');
    }
  } finally { await db.query('ROLLBACK'); }
});

test('a demo token is accepted only while the demo login is on', () => {
  const secret = 'x'.repeat(40), now = Math.floor(Date.now() / 1000);
  const t = signHs256({ sub: OWNER, seller_id: A, seller_role: 'owner', role: 'authenticated', aud: 'authenticated', iss: DEMO_ISSUER, iat: now, exp: now + 3600 }, secret);
  assert.equal(verifyAccessToken(t, { jwtSecret: secret, issuer: 'local-auth' }), null, 'off: refused');
  assert.equal(verifyAccessToken(t, { jwtSecret: secret, issuer: 'local-auth', allowDemoIssuer: true })?.seller_id, A);
  assert.equal(verifyAccessToken(t, { jwtSecret: 'y'.repeat(40), allowDemoIssuer: true }), null, 'another secret: refused');
});

test('the access code is compared forgivingly: quotes, spaces, Persian digits, case', async () => {
  const { normalizeCode } = await import('../src/lib/demo-code.mjs');
  const panel = normalizeCode('"Namayesh1405" ');
  for (const typed of ['namayesh1405', ' NAMAYESH۱۴۰۵', '«namayesh1405»', 'namayesh١٤٠٥']) assert.equal(normalizeCode(typed), panel, typed);
  assert.notEqual(normalizeCode('namayesh1406'), panel);
});
