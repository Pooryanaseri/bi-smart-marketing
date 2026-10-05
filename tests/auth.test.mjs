// Real login (Supabase Auth): token verification and the email-code flow.
// Runs against tests/support/mock-gotrue.mjs, which signs ES256 tokens and
// takes seller_id / seller_role from our real custom_access_token_hook.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createSign, generateKeyPairSync, randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { logout, refresh, sendCode, verifyCode, jwks } from '../src/lib/gotrue.mjs';
import { DEV_ISSUER, signHs256, verifyAccessToken } from '../src/lib/session-tokens.mjs';
import { startMockGoTrue } from './support/mock-gotrue.mjs';

const A = seedUuid('seller:negarin');
const OWNER_A = seedUuid('user:negarin:owner');
const STAFF_A = seedUuid('user:negarin:staff');
const NOBODY = randomUUID();                       // a Supabase user with no membership
const SECRET = 'x'.repeat(40);
let auth;
let keys;

before(async () => {
  auth = await startMockGoTrue({
    databaseUrl: process.env.DATABASE_URL,
    users: { 'owner@negarin.test': OWNER_A, 'staff@negarin.test': STAFF_A, 'stranger@example.test': NOBODY },
  });
  keys = await jwks(auth.config);
});
after(() => auth.close());

const verify = (token, extra = {}) => verifyAccessToken(token, { jwks: keys, issuer: auth.config.issuer, ...extra });

async function loginAs(email) {
  assert.equal((await sendCode(auth.config, email)).ok, true);
  const s = await verifyCode(auth.config, email, auth.state.lastCode.get(email));
  assert.equal(s.ok, true, JSON.stringify(s));
  return s;
}

// ---- token verification -------------------------------------------------------

test('a Supabase ES256 token carries seller and role from seller_members', async () => {
  const owner = verify((await loginAs('owner@negarin.test')).accessToken);
  assert.deepEqual([owner.sub, owner.seller_id, owner.seller_role], [OWNER_A, A, 'owner']);
  const staff = verify((await loginAs('staff@negarin.test')).accessToken);
  assert.deepEqual([staff.sub, staff.seller_id, staff.seller_role], [STAFF_A, A, 'staff']);
});

test('tampered, foreign, expired or unsigned tokens are refused', async () => {
  const { accessToken } = await loginAs('owner@negarin.test');
  const [h, p, s] = accessToken.split('.');
  const payload = JSON.parse(Buffer.from(p, 'base64url').toString());
  const forged = Buffer.from(JSON.stringify({ ...payload, seller_id: seedUuid('seller:arian') })).toString('base64url');
  assert.equal(verify(`${h}.${forged}.${s}`), null, 'changed seller_id');
  assert.equal(verify(accessToken, { issuer: 'https://other.supabase.co/auth/v1' }), null, 'other project');
  assert.equal(verify(accessToken, { now: payload.exp + 120 }), null, 'expired');
  assert.equal(verify(accessToken, { jwks: [] }), null, 'unknown key');
  const none = Buffer.from(JSON.stringify({ alg: 'none', typ: 'JWT' })).toString('base64url');
  assert.equal(verify(`${none}.${p}.`), null, 'alg none');
  // another key pair with the same kid
  const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
  const sig = createSign('sha256').update(`${h}.${p}`).sign({ key: privateKey, dsaEncoding: 'ieee-p1363' }).toString('base64url');
  assert.equal(verify(`${h}.${p}.${sig}`), null, 'signed by someone else');
});

test('HS256 (legacy secret) works only with the secret; dev tokens only when allowed', () => {
  const claims = { sub: OWNER_A, role: 'authenticated', aud: 'authenticated', seller_id: A, seller_role: 'owner' };
  const legacy = signHs256(claims, SECRET);
  assert.equal(verifyAccessToken(legacy, { jwtSecret: SECRET }).seller_id, A);
  assert.equal(verifyAccessToken(legacy, { jwtSecret: 'y'.repeat(40) }), null);
  assert.equal(verifyAccessToken(legacy, {}), null, 'no secret configured');
  const dev = signHs256({ ...claims, iss: DEV_ISSUER }, SECRET);
  assert.equal(verifyAccessToken(dev, { jwtSecret: SECRET }), null, 'dev token refused by default (production)');
  assert.equal(verifyAccessToken(dev, { jwtSecret: SECRET, allowDevIssuer: true }).sub, OWNER_A);
  assert.equal(verifyAccessToken(signHs256({ ...claims, aud: 'anon' }, SECRET), { jwtSecret: SECRET }), null, 'wrong audience');
  assert.equal(verifyAccessToken(signHs256({ ...claims, seller_role: 'admin' }, SECRET), { jwtSecret: SECRET }), null, 'unknown role');
});

test('forged tokens with random key ids do not make the app refetch keys every time', async () => {
  let calls = 0;
  const orig = globalThis.fetch;
  globalThis.fetch = (...a) => { if (String(a[0]).includes('jwks.json')) calls++; return orig(...a); };
  try {
    await jwks(auth.config);                                  // warm cache
    calls = 0;
    for (let i = 0; i < 20; i++) await jwks(auth.config, { forKid: 'forged-' + i });
    assert.ok(calls <= 1, `refetched ${calls} times`);
  } finally {
    globalThis.fetch = orig;
  }
});

test('RS256 signing keys are accepted too', () => {
  const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const jwk = { ...publicKey.export({ format: 'jwk' }), kid: 'rsa-1', alg: 'RS256' };
  const now = Math.floor(Date.now() / 1000);
  const h = Buffer.from(JSON.stringify({ alg: 'RS256', typ: 'JWT', kid: 'rsa-1' })).toString('base64url');
  const p = Buffer.from(JSON.stringify({ sub: OWNER_A, role: 'authenticated', aud: 'authenticated', seller_id: A,
    iss: 'https://p.supabase.co/auth/v1', iat: now, exp: now + 60 })).toString('base64url');
  const s = createSign('sha256').update(`${h}.${p}`).sign(privateKey).toString('base64url');
  assert.equal(verifyAccessToken(`${h}.${p}.${s}`, { jwks: [jwk], issuer: 'https://p.supabase.co/auth/v1' }).seller_id, A);
});

// ---- email code flow ----------------------------------------------------------

test('unknown emails get the same answer and no account is created', async () => {
  const r = await sendCode(auth.config, 'nobody@example.test');
  assert.equal(r.ok, true);
  assert.equal(auth.state.lastCode.has('nobody@example.test'), false);
});

test('a wrong or reused code is refused', async () => {
  await sendCode(auth.config, 'owner@negarin.test');
  const code = auth.state.lastCode.get('owner@negarin.test');
  const wrong = code === '000000' ? '111111' : '000000';
  assert.equal((await verifyCode(auth.config, 'owner@negarin.test', wrong)).ok, false);
  assert.equal((await verifyCode(auth.config, 'owner@negarin.test', code)).ok, true);
  assert.equal((await verifyCode(auth.config, 'owner@negarin.test', code)).ok, false, 'single use');
});

test('a user without an active membership gets a token the app refuses', async () => {
  const s = await loginAs('stranger@example.test');
  assert.equal(verify(s.accessToken), null);
});

test('refresh rotates the pair; logout revokes the session', async () => {
  const first = await loginAs('owner@negarin.test');
  const second = await refresh(auth.config, first.refreshToken);
  assert.equal(second.ok, true);
  assert.equal(verify(second.accessToken).seller_id, A);
  assert.equal((await refresh(auth.config, first.refreshToken)).ok, false, 'old refresh token is used up');
  assert.equal((await logout(auth.config, second.accessToken)).ok, true);
  assert.equal((await refresh(auth.config, second.refreshToken)).ok, false, 'revoked by logout');
});

test('too many code requests are rate limited', async () => {
  let last;
  for (let i = 0; i < 6; i++) last = await sendCode(auth.config, 'staff@negarin.test');
  assert.equal(last.rateLimited, true);
});
