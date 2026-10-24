// Migration 0114: the SMS panel's credit and how long it lasts; a worker started every few minutes by an outside timer.
// Rolled-back transactions on the dev database; providers with a mocked fetch.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { httpProvider, kavenegarProvider } from '../scripts/lib/sms-providers.mjs';
import { tickMinutes } from '../scripts/worker.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0e1', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const state = () => asRole(db, 'none', async () => (await q1('SELECT app.sms_credit_state(now()) AS s')).s);
/** readings as the hourly check would have recorded them: [days ago, credit] */
const readings = (rows) => asRole(db, 'none', async () => {
  await db.query('DELETE FROM public.sms_credit_checks');
  for (const [d, c] of rows) {
    await db.query("INSERT INTO public.sms_credit_checks (provider, credit_toman, checked_at) VALUES ('kavenegar', $1, now() - $2::numeric * interval '1 day')", [c, d]);
  }
});

test('Kavenegar: the credit in toman from account/info; a failure never throws and never shows the key', async () => {
  let url;
  const ok = kavenegarProvider({ apiKey: 'SECRET-KEY', fetchImpl: async (u) => { url = String(u); return new Response('{"return":{"status":200},"entries":{"remaincredit":1234560}}'); } });
  assert.deepEqual(await ok.balance(), { ok: true, creditToman: 123456 });
  assert.match(url, /\/account\/info\.json$/);
  const down = kavenegarProvider({ apiKey: 'SECRET-KEY', fetchImpl: async () => { throw new Error('connect ECONNREFUSED https://api.kavenegar.com/v1/SECRET-KEY'); } });
  const r = await down.balance();
  assert.equal(r.ok, false);
  assert.doesNotMatch(r.error, /SECRET/);
  const bad = kavenegarProvider({ apiKey: 'k', fetchImpl: async () => new Response('{"return":{"status":401}}', { status: 401 }) });
  assert.equal((await bad.balance()).ok, false);
});

test('an http panel tells its credit only when its balance endpoint is configured', async () => {
  const base = { url: 'https://panel.example.ir/send', bodyTemplate: '{"to":"{to}","m":"{text}"}', idPath: 'id' };
  assert.equal(typeof httpProvider(base).balance, 'undefined');
  const p = httpProvider({ ...base, balanceUrl: 'https://panel.example.ir/credit', balancePath: 'data.credit', balanceUnit: 'toman',
    authHeader: 'apikey', authValue: 'v', fetchImpl: async (_u, init) => { assert.equal(init.headers.apikey, 'v'); return new Response('{"data":{"credit":50000}}'); } });
  assert.deepEqual(await p.balance(), { ok: true, creditToman: 50000 });
});

test('days left from the last 7 days\' drops; a top-up is not spend; the levels', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // 100,000 a day for 6 days, a top-up of 1,000,000 in between: 50,000 left = half a day
    await readings([[6, 700000], [5, 600000], [4, 500000], [3, 1500000], [2, 1400000], [1, 1300000], [0, 50000 + 1200000 - 1200000]]);
    let s = await state();
    assert.equal(Number(s.credit_toman), 50000);
    assert.ok(Math.abs(Number(s.daily_spend_toman) - (100000 * 4 + 1250000) / 6) < 1, 'only drops count');
    assert.equal(s.level, 'critical');
    await readings([[7.5, 9000000], [6, 1100000], [0, 500000]]);   // 100,000 a day over the window: 5 days
    s = await state();
    assert.equal(s.level, 'warn');
    await readings([[6, 5000000], [0, 4400000]]);                  // 100,000 a day: 44 days
    assert.equal((await state()).level, 'ok');
    await readings([[0, 15000]]);                                  // no history: a small credit is still a warning
    assert.equal((await state()).level, 'warn');
    await asRole(db, 'none', () => db.query("INSERT INTO public.sms_credit_checks (provider, error) VALUES ('kavenegar', 'kavenegar: unreachable')"));
    assert.equal((await state()).level, 'warn', 'a credit that cannot be read is a warning');
    await asRole(db, 'none', () => db.query('DELETE FROM public.sms_credit_checks'));
    assert.equal((await state()).level, 'unknown');
  });
});

test('the store\'s health shows it when it sends messages; only the worker records; the owner\'s page reads it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await readings([[6, 700000], [0, 100000]]);
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    const st = (await q1('SELECT public.system_status() AS s')).s;
    assert.equal(st.sms_credit.level, 'critical');
    const c = st.health.checks.find((x) => x.check === 'sms_credit');
    assert.equal(c.status, 'critical');
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = false, owner_notify_enabled = false WHERE seller_id = $1', [A]));
    assert.equal((await q1('SELECT public.system_status() AS s')).s.health.checks.find((x) => x.check === 'sms_credit').status, 'ok',
      'a store that sends nothing is not alarmed');
    await expectSqlError(db, "SELECT public.record_sms_credit('kavenegar', 1000, NULL)", [], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
    await asRole(db, 'app_worker', () => db.query("SELECT public.record_sms_credit('kavenegar', 1000, NULL)"));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await expectSqlError(db, 'SELECT count(*) FROM public.sms_credit_checks', [], '42501');
  });
});

test('a worker started every 10 minutes is stopped only after 35 silent minutes', async () => {
  assert.equal(tickMinutes({ WORKER_TICK_MINUTES: '10' }, true), 10);
  assert.equal(tickMinutes({ WORKER_TICK_MINUTES: '10' }, false), 1, 'the long-running worker ticks every minute');
  assert.equal(tickMinutes({ WORKER_TICK_MINUTES: 'x' }, true), 1);
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query(`INSERT INTO public.scheduler_runs (job, slot, status, finished_at, note)
      VALUES ('_worker', 'heartbeat', 'succeeded', now() - interval '20 minutes', 'tick:10')
      ON CONFLICT (job, slot) DO UPDATE SET finished_at = EXCLUDED.finished_at, note = EXCLUDED.note, status = 'succeeded'`));
    const st = (await q1('SELECT public.system_status() AS s')).s;
    assert.equal(st.worker_stale_after, 35);
    assert.equal(st.health.checks.find((x) => x.check === 'minutes_since_scheduler').status, 'ok', '20 minutes is two intervals');
    await asRole(db, 'none', () => db.query("UPDATE public.scheduler_runs SET note = 'tick:1' WHERE job = '_worker'"));
    assert.equal((await q1('SELECT public.system_status() AS s')).s.health.checks.find((x) => x.check === 'minutes_since_scheduler').status, 'critical');
  });
});
