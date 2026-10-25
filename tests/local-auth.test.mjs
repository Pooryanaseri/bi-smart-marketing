// Migration 0115: the email login without Supabase (AUTH_PROVIDER=local) — the SMTP client against a fake server on
// 127.0.0.1, the pure helpers, and the database flows as app_public_actions (rolled back).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import net from 'node:net';
import { seedUuid } from '../scripts/seed.mjs';
import { parseArgs } from '../scripts/users-add.mjs';
import { envChecks } from '../scripts/deploy-check.mjs';
import { buildMessage, parseSmtpUrl, sendMail } from '../src/lib/smtp.mjs';
import { accessTokenFor, authProvider, codeHmac, emailKey, ipKey, LOCAL_ISSUER, loginEmail, newCode, newRefreshToken, tokenHash } from '../src/lib/local-auth.mjs';
import { verifyAccessToken } from '../src/lib/session-tokens.mjs';
import { asClaims, client, expectSqlError, ownerOf } from './helpers.mjs';

const ENV = { JWT_SECRET: 'x'.repeat(40) };
const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

/** A fake SMTP server: records the commands and the message; STARTTLS not offered (localhost is allowed plain). */
function fakeSmtp({ authOk = true, host = '127.0.0.1' } = {}) {
  const seen = { lines: [], data: '' };
  const server = net.createServer((s) => {
    let inData = false, buf = '';
    s.write('220 fake ESMTP\r\n');
    s.on('data', (d) => {
      buf += d.toString('utf8');
      let n;
      while ((n = buf.indexOf('\r\n')) >= 0) {
        const line = buf.slice(0, n); buf = buf.slice(n + 2);
        if (inData) {
          if (line === '.') { inData = false; s.write('250 queued\r\n'); } else seen.data += `${line}\r\n`;
          continue;
        }
        seen.lines.push(line);
        if (line.startsWith('EHLO')) s.write('250-fake\r\n250 AUTH PLAIN\r\n');
        else if (line.startsWith('AUTH')) s.write(authOk ? '235 ok\r\n' : '535 bad credentials\r\n');
        else if (line.startsWith('MAIL') || line.startsWith('RCPT')) s.write('250 ok\r\n');
        else if (line === 'DATA') { inData = true; s.write('354 go\r\n'); }
        else if (line === 'QUIT') { s.write('221 bye\r\n'); s.end(); }
      }
    });
  });
  return new Promise((resolve) => server.listen(0, host, () => resolve({ seen, port: server.address().port, close: () => server.close() })));
}

test('SMTP: one UTF-8 message to the fake server, password in AUTH PLAIN only, never in an error', async () => {
  const srv = await fakeSmtp();
  try {
    const r = await sendMail({ url: `smtp://u%40x:p%3Ass@127.0.0.1:${srv.port}`, from: 'no-reply@shop.ir', to: 'a@b.ir', subject: 'کد ورود: ۱۲۳', text: 'سلام\n.خط با نقطه' });
    assert.deepEqual(r, { ok: true });
    assert.equal(srv.seen.lines[0], 'EHLO localhost');
    assert.equal(Buffer.from(srv.seen.lines[1].split(' ')[2], 'base64').toString(), '\0u@x\0p:ss');
    assert.deepEqual(srv.seen.lines.slice(2, 5), ['MAIL FROM:<no-reply@shop.ir>', 'RCPT TO:<a@b.ir>', 'DATA']);
    const body = srv.seen.data.split('\r\n\r\n')[1].replace(/\r\n/g, '');
    assert.equal(Buffer.from(body, 'base64').toString(), 'سلام\n.خط با نقطه');
    assert.match(srv.seen.data, /^Subject: =\?UTF-8\?B\?/m);
  } finally { srv.close(); }
  const bad = await fakeSmtp({ authOk: false });
  try {
    const r = await sendMail({ url: `smtp://u:SECRETPASS@127.0.0.1:${bad.port}`, from: 'no-reply@shop.ir', to: 'a@b.ir', subject: 's', text: 't' });
    assert.equal(r.ok, false);
    assert.match(r.error, /535/);
    assert.doesNotMatch(r.error, /SECRETPASS/);
  } finally { bad.close(); }
});

test('SMTP: a remote server without STARTTLS gets no password; bad addresses and URLs are refused', async () => {
  assert.deepEqual(parseSmtpUrl('smtps://a:b@mail.x.ir'), { host: 'mail.x.ir', port: 465, implicitTls: true, user: 'a', pass: 'b' });
  assert.equal(parseSmtpUrl('smtp://mail.x.ir').port, 587);
  assert.throws(() => parseSmtpUrl('http://mail.x.ir'));
  assert.throws(() => buildMessage({ from: 'a@b.ir', to: 'x@y.ir\r\nBcc: z@w.ir', subject: 's', text: 't' }));
  // 127.0.0.2 is not "localhost" to the client: plain smtp:// must upgrade first, and this server cannot
  const srv = await fakeSmtp({ host: '127.0.0.2' });
  try {
    const r = await sendMail({ url: `smtp://u:SECRETPASS@127.0.0.2:${srv.port}`, from: 'a@b.ir', to: 'c@d.ir', subject: 's', text: 't' });
    assert.equal(r.ok, false);
    assert.match(r.error, /STARTTLS/);
    assert.ok(!srv.seen.lines.some((l) => l.startsWith('AUTH') || l.startsWith('MAIL')));
  } finally { srv.close(); }
  const down = await sendMail({ url: 'smtp://u:SECRETPASS@127.0.0.1:1', from: 'a@b.ir', to: 'c@d.ir', subject: 's', text: 't' });
  assert.equal(down.ok, false);
  assert.doesNotMatch(down.error, /SECRETPASS/);
});

test('helpers: provider choice, 6-digit codes, keyed hashes, tokens only with a store and the local issuer', () => {
  assert.equal(authProvider({ AUTH_PROVIDER: 'local' }), 'local');
  assert.equal(authProvider({ SUPABASE_URL: 'https://x.supabase.co', SUPABASE_ANON_KEY: 'k' }), 'supabase');
  assert.equal(authProvider({}), null);
  for (let i = 0; i < 50; i++) assert.match(newCode(), /^\d{6}$/);
  assert.match(codeHmac('a@b.ir', '123456', ENV), /^[0-9a-f]{64}$/);
  assert.notEqual(codeHmac('a@b.ir', '123456', ENV), codeHmac('a@b.ir', '123456', { JWT_SECRET: 'y'.repeat(40) }));
  assert.notEqual(emailKey('a@b.ir', ENV), codeHmac('a@b.ir', '', ENV));
  assert.equal(ipKey(null, ENV), null);
  assert.throws(() => codeHmac('a@b.ir', '1', { JWT_SECRET: 'short' }), /32/);
  assert.match(newRefreshToken(), /^[A-Za-z0-9_-]{43}$/);
  assert.match(tokenHash('t'), /^[0-9a-f]{64}$/);
  const user = seedUuid('user:local:test');
  assert.equal(accessTokenFor(user, { role: 'authenticated' }, ENV), null);
  const t = accessTokenFor(user, { seller_id: A, seller_role: 'owner' }, ENV);
  assert.deepEqual(verifyAccessToken(t, { jwtSecret: ENV.JWT_SECRET, issuer: LOCAL_ISSUER })?.seller_id, A);
  assert.equal(verifyAccessToken(t, { jwtSecret: ENV.JWT_SECRET, issuer: 'https://x.supabase.co/auth/v1' }), null);
  assert.match(loginEmail('123456').text, /۱۰ دقیقه/);
});

test('users:add arguments and deploy-check for the local login', () => {
  assert.deepEqual(parseArgs(['--email', 'Owner@Shop.ir', '--new-seller', 'فروشگاه']), { email: 'owner@shop.ir', phone: undefined, role: 'owner', seller: undefined, newSeller: 'فروشگاه' });
  assert.equal(parseArgs(['--phone', '۰۹۱۲۱۲۳۴۵۶۷', '--new-seller', 'ف']).phone, '+989121234567');
  assert.match(parseArgs(['--phone', '123', '--new-seller', 'ف']).error, /mobile/);
  assert.match(parseArgs(['--email', 'a@b.ir']).error, /exactly one/);
  assert.match(parseArgs(['--email', 'a@b.ir', '--seller', 'x']).error, /uuid/);
  assert.match(parseArgs(['--email', 'a@b.ir', '--seller', A, '--role', 'admin']).error, /role/);
  const texts = (env) => envChecks(env, { worker: false }).filter((c) => !c.ok).map((c) => c.text.split(' ')[0]);
  const base = { APP_BASE_URL: 'https://app.shop.ir', OPT_OUT_SECRET: 'o'.repeat(32), RUNTIME_DATABASE_URL: 'postgres://app_runtime@h/db' };
  const req = (env) => envChecks(env, { worker: false }).filter((c) => !c.ok && c.required).map((c) => c.text.split(' ')[0]);
  assert.deepEqual(req({ ...base, AUTH_PROVIDER: 'local' }), ['JWT_SECRET', 'راهی']);
  assert.deepEqual(req({ ...base, AUTH_PROVIDER: 'local', JWT_SECRET: 'j'.repeat(32), SMTP_URL: 'smtps://u:p@mail.shop.ir', MAIL_FROM: 'no-reply@shop.ir' }), []);
  assert.deepEqual(req({ ...base, AUTH_PROVIDER: 'local', JWT_SECRET: 'j'.repeat(32), SMS_PROVIDER: 'kavenegar' }), []);
  assert.deepEqual(texts(base), ['SUPABASE_URL']);
});

/** A local user with an active membership in A, inserted as the admin inside the test transaction. */
async function localUser(email, role = 'staff') {
  const id = (await q1('INSERT INTO public.local_users (email) VALUES ($1) RETURNING id', [email])).id;
  await db.query("INSERT INTO public.seller_members (seller_id, user_id, role, status) VALUES ($1, $2, $3, 'active')", [A, id, role]);
  return id;
}
async function asPublic(fn) {
  await db.query('BEGIN');
  try { return await fn(); } finally { await db.query('ROLLBACK'); }
}
const pub = async (sql, params) => {
  await db.query('SET LOCAL ROLE app_public_actions');
  try { return await q1(sql, params); } finally { await db.query('RESET ROLE'); }
};
const H = (s) => tokenHash(s);   // any 64-hex value stands in for an HMAC here

test('login codes: unknown emails are quiet, limits per email and IP, 5 wrong tries end the code', async () => {
  await asPublic(async () => {
    const user = await localUser('kasra@test.ir');
    const req = (email, code, ip = 'ip1') => pub('SELECT public.local_auth_request_code($1, $2, $3, $4) AS s', [H(`e:${email.trim().toLowerCase()}`), email, H(code), H(ip)]);
    const verify = (email, code, refresh = newRefreshToken()) => pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', [email, H(code), H(refresh)]);
    assert.equal((await req('nobody@test.ir', 'c0')).s, 'quiet');
    assert.equal((await req('kasra@test.ir', 'c1')).s, 'send');
    assert.equal((await req('Kasra@Test.ir ', 'c2')).s, 'send');          // case and spaces do not matter
    assert.equal((await verify('kasra@test.ir', 'c1')).r.ok, false);      // the newer code replaced it
    for (let i = 0; i < 4; i++) assert.equal((await req('kasra@test.ir', `c${3 + i}`)).s, i < 3 ? 'send' : 'rate');   // 5 an hour
    // 5 wrong tries, then even the right code is refused
    for (let i = 0; i < 5; i++) assert.equal((await verify('kasra@test.ir', 'wrong')).r.ok, false);
    assert.equal((await verify('kasra@test.ir', 'c5')).r.ok, false);
    // IP limit: 30 an hour from one address, any email
    for (let i = 0; i < 30; i++) await req(`p${i}@test.ir`, 'x', 'ip2');
    assert.equal((await req('other@test.ir', 'x', 'ip2')).s, 'rate');
    // the app role reads none of the tables
    await db.query('SET LOCAL ROLE app_public_actions');
    await expectSqlError(db, 'SELECT * FROM public.local_login_codes', [], '42501');
    await db.query('RESET ROLE');
    assert.ok(user);
  });
});

test('a right code gives a session with the store claims; refresh rotates; a reused token ends the session', async () => {
  await asPublic(async () => {
    const user = await localUser('shirin@test.ir', 'owner');
    await pub('SELECT public.local_auth_request_code($1, $2, $3, NULL)', [H('e:shirin'), 'shirin@test.ir', H('111111')]);
    const t1 = newRefreshToken();
    const v = (await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['shirin@test.ir', H('111111'), H(t1)])).r;
    assert.equal(v.ok, true);
    assert.equal(v.user_id, user);
    assert.equal(v.claims.seller_id, A);
    assert.equal(v.claims.seller_role, 'owner');
    // the code is single use
    assert.equal((await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['shirin@test.ir', H('111111'), H(newRefreshToken())])).r.ok, false);
    const refresh = (old, next) => pub('SELECT public.local_auth_refresh($1, $2) AS r', [H(old), H(next)]);
    const t2 = newRefreshToken();
    assert.equal((await refresh(t1, t2)).r.ok, true);
    // a parallel request with the old token right after: told to wait, the session lives on
    assert.equal((await refresh(t1, newRefreshToken())).r.busy, true);
    const t3 = newRefreshToken();
    assert.equal((await refresh(t2, t3)).r.ok, true);
    // later, the old token again: a copy exists somewhere; the whole family ends
    await db.query("UPDATE public.local_sessions SET revoked_at = revoked_at - interval '1 minute' WHERE revoked_at IS NOT NULL");
    assert.equal((await refresh(t1, newRefreshToken())).r.reused, true);
    assert.equal((await refresh(t3, newRefreshToken())).r.ok, false);
    // logout ends a fresh session
    await pub('SELECT public.local_auth_request_code($1, $2, $3, NULL)', [H('e:shirin2'), 'shirin@test.ir', H('222222')]);
    const t4 = newRefreshToken();
    assert.equal((await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['shirin@test.ir', H('222222'), H(t4)])).r.ok, true);
    await pub('SELECT public.local_auth_logout($1)', [H(t4)]);
    const r = (await refresh(t4, newRefreshToken())).r;
    assert.equal(r.ok, false);
  });
});

test('team: owner only, cannot remove or demote themself, a removed member is logged out at once', async () => {
  await db.query('BEGIN');
  let staff, me;
  try {
    me = await localUser('owner-local@test.ir', 'owner');
    staff = await localUser('staff-local@test.ir');
    await db.query("INSERT INTO public.local_sessions (user_id, family, token_hash, expires_at) VALUES ($1, gen_random_uuid(), $2, now() + interval '1 day')", [staff, H('live')]);
    await db.query('SAVEPOINT s');
    const owner = { sub: me, role: 'authenticated', seller_id: A, seller_role: 'owner' };
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(owner)]);
    const list = (await db.query('SELECT * FROM public.team_members()')).rows;
    assert.ok(list.some((m) => m.email === 'staff-local@test.ir' && m.role === 'staff' && m.status === 'active' && !m.is_me));
    assert.ok(list.some((m) => m.user_id === me && m.is_me));
    await expectSqlError(db, 'SELECT public.team_set_status($1, $2)', [me, 'revoked'], '22023');
    await expectSqlError(db, 'SELECT public.team_invite($1, $2)', ['owner-local@test.ir', 'staff'], '22023');
    await expectSqlError(db, 'SELECT public.team_invite($1, $2)', ['not-an-email', 'staff'], '22023');
    await expectSqlError(db, 'SELECT public.team_invite($1, $2)', ['x@test.ir', 'admin'], '22023');
    const invited = (await q1("SELECT public.team_invite('New.Person@test.ir', 'staff') AS id")).id;
    assert.ok((await db.query('SELECT 1 FROM public.team_members() WHERE user_id = $1 AND email = $2', [invited, 'new.person@test.ir'])).rowCount);
    await db.query('SELECT public.team_set_status($1, $2)', [staff, 'revoked']);
    await db.query('RESET ROLE');
    assert.equal((await q1('SELECT status FROM public.seller_members WHERE seller_id = $1 AND user_id = $2', [A, staff])).status, 'revoked');
    assert.ok((await q1('SELECT revoked_at FROM public.local_sessions WHERE token_hash = $1', [H('live')])).revoked_at);
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.audit_log WHERE action IN ('team.invited', 'team.revoked') AND entity_id IN ($1, $2)", [invited, staff])).n, 2);
  } finally { await db.query('ROLLBACK'); }
  // staff (seeded) cannot see or change the team
  await asClaims(db, { ...ownerOf(A), seller_role: undefined, sub: seedUuid('user:negarin:staff') }, async () => {
    await expectSqlError(db, 'SELECT * FROM public.team_members()', [], '42501');
    await expectSqlError(db, "SELECT public.team_invite('z@test.ir', 'owner')", [], '42501');
  });
});

test('phone login (0120): identifiers, the SMS code, and the database by number', async () => {
  const { loginIdentifier, normalizePhone, sendLoginCode, displayIdentifier } = await import('../src/lib/local-auth.mjs');
  assert.deepEqual(loginIdentifier(' ۰۹۱۲ ۱۲۳ ۴۵۶۷ '), { kind: 'phone', value: '+989121234567' });
  assert.deepEqual(loginIdentifier('Ali@Shop.IR'), { kind: 'email', value: 'ali@shop.ir' });
  assert.equal(loginIdentifier('12345'), null);
  assert.equal(normalizePhone('00989121234567'), '+989121234567');
  assert.equal(displayIdentifier('+989121234567'), '0912 123 4567');
  // the code by SMS through the provider (sandbox file here); refused in production without a real provider
  const { mkdtempSync, readFileSync } = await import('node:fs'); const { tmpdir } = await import('node:os'); const path = await import('node:path');
  const file = path.join(mkdtempSync(path.join(tmpdir(), 'sms-')), 'out.jsonl');
  assert.deepEqual(await sendLoginCode('+989121234567', '123456', { SMS_PROVIDER: 'sandbox', SANDBOX_OUTBOX_FILE: file }), { ok: true });
  const sent = JSON.parse(readFileSync(file, 'utf8').trim());
  assert.equal(sent.to, '09121234567');
  assert.match(sent.text, /123456/);
  assert.equal((await sendLoginCode('+989121234567', '1', { NODE_ENV: 'production', SMS_PROVIDER: 'sandbox' })).ok, false);

  await asPublic(async () => {
    // signup by phone and email: one account with both; the code is for the phone
    const s1 = await pub('SELECT public.local_signup_request_v2($1, $2, $3, $4, $5, NULL) AS s', [H('k:p1'), '09125550001', 'both@test.ir', 'لوازم خانگی', H('c1')]);
    assert.equal(s1.s, 'send');
    const u = await q1("SELECT id, email, phone FROM public.local_users WHERE phone = '+989125550001'");
    assert.equal(u.email, 'both@test.ir');
    const v = (await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['+989125550001', H('c1'), H('r1')])).r;
    assert.equal(v.ok, true);
    assert.equal(v.new_store, true);
    // later: log in by the email or by the number, same person
    await pub('SELECT public.local_auth_request_code($1, $2, $3, NULL)', [H('k:e1'), 'BOTH@test.ir', H('c2')]);
    assert.equal((await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['both@test.ir', H('c2'), H('r2')])).r.user_id, u.id);
    await pub('SELECT public.local_auth_request_code($1, $2, $3, NULL)', [H('k:p2'), '0912 555 0001', H('c3')]);
    assert.equal((await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['09125550001', H('c3'), H('r3')])).r.user_id, u.id);
    // an email someone else has is not taken over by a phone signup
    await pub('SELECT public.local_signup_request_v2($1, $2, $3, $4, $5, NULL)', [H('k:p3'), '09125550002', 'both@test.ir', 'فروشگاه دوم', H('c4')]);
    assert.equal((await q1("SELECT email FROM public.local_users WHERE phone = '+989125550002'")).email, null);
    await db.query('SET LOCAL ROLE app_public_actions');
    await expectSqlError(db, 'SELECT public.local_signup_request_v2($1, $2, $3, $4, $5, NULL)', [H('k:x'), '', '', 'ف ف', H('c')], '22023');
    await expectSqlError(db, 'SELECT public.local_signup_request_v2($1, $2, $3, $4, $5, NULL)', [H('k:x'), '0912', '', 'ف ف', H('c')], '22023');
    await db.query('RESET ROLE');
  });
});

test('team invite by mobile number (0120)', async () => {
  await db.query('BEGIN');
  try {
    const me = await localUser('owner-phone@test.ir', 'owner');
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: me, role: 'authenticated', seller_id: A, seller_role: 'owner' })]);
    const id = (await q1("SELECT public.team_invite('۰۹۱۲۵۵۵۰۰۰۹', 'staff') AS id")).id;
    assert.ok((await db.query("SELECT 1 FROM public.team_members() WHERE user_id = $1 AND email = '+989125550009'", [id])).rowCount);
    await expectSqlError(db, "SELECT public.team_invite('123', 'staff')", [], '22023');
  } finally { await db.query('ROLLBACK'); }
});
