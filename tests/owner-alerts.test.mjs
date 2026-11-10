// Migration 0071: an SMS to the owner when the store's status turns red. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { ownerAlertText } from '../scripts/jobs/health-check.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('alert text: plain words, a link to /status, nothing about customers', () => {
  assert.equal(ownerAlertText(['minutes_since_scheduler', 'messages_stuck_sending'], 'https://shop.example.ir/'),
    'هشدار سامانه: کارهای خودکار متوقف شده‌اند، پیام‌ها در ارسال گیر کرده‌اند.\nچه باید کرد: https://shop.example.ir/status');
});

test('claim: critical problems once per day each, a failed SMS is retried, silent in quiet hours or when switched off; worker only', async () => {
  await asClaims(db, JOB, async () => {
    const at = '2026-10-22T06:30:00Z';      // 10:00 in Tehran
    const night = '2026-10-22T20:00:00Z';   // 23:30 in Tehran: quiet hours
    const claim = (t) => asRole(db, 'app_worker', () => db.query('SELECT * FROM public.claim_owner_alert($1::timestamptz)', [t])).then((r) => r.rows[0]);
    await asRole(db, 'none', async () => {
      await db.query("UPDATE public.messaging_settings SET owner_notify_enabled = false, owner_notify_phone = '09120000000' WHERE seller_id = $1", [A]);
      // a failed job of this store an hour earlier: job_failures_24h is critical
      await db.query(`INSERT INTO public.job_runs (seller_id, job_type, idempotency_key, status, started_at) VALUES ($1, 'market_basket', $2, 'failed', $3::timestamptz - interval '1 hour')`,
        [A, `t-${randomUUID()}`, at]);
    });
    assert.equal(await claim(at), undefined, 'owner notifications switched off');
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET owner_notify_enabled = true WHERE seller_id = $1', [A]));
    assert.equal(await claim(night), undefined, 'never in quiet hours');
    const c = await claim(at);
    assert.ok(c.checks.includes('job_failures_24h'), JSON.stringify(c));
    assert.equal(c.phone, '09120000000');
    assert.equal(c.notification_ids.length, c.checks.length, 'one row per problem');
    assert.match(c.idempotency_key, /^owner-alert:2026-10-22:/);
    assert.equal(await claim(at), undefined, 'the same problems: not again today');
    // the SMS failed: tried again on the next hourly check (at most 3 attempts)
    await asRole(db, 'app_worker', async () => {
      for (const id of c.notification_ids) await db.query("SELECT public.record_owner_notification($1, 'متن', false, 'sandbox', NULL, 'timeout')", [id]);
    });
    const again = await claim(at);
    assert.deepEqual(again.checks, c.checks);
    const row = await asRole(db, 'none', () => q1("SELECT kind, attempts, status FROM public.owner_notifications WHERE id = $1", [c.notification_ids[0]]));
    assert.deepEqual(row, { kind: 'alert', attempts: 2, status: 'sending' });
    // a person cannot claim alerts, and the owner reads them in the history
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await expectSqlError(db, 'SELECT * FROM public.claim_owner_alert(now())', [], '42501');
    assert.ok(Number((await q1("SELECT count(*) AS n FROM public.owner_notifications WHERE kind = 'alert'")).n) >= 1);
  });
});

// 0172: an owner who linked only Bale is alerted too, in Bale first; SMS when Bale fails or is not linked
test('Bale-only owner: claimed with the chat; sent to Bale first, SMS when Bale fails', async () => {
  const { alertOwner } = await import('../scripts/jobs/health-check.mjs');
  const at = '2026-10-23T06:30:00Z';   // 10:00 in Tehran
  const sent = [];
  const fake = (name, ok) => ({ name, send: async (m) => { sent.push([name, m.chatId ?? m.to]); return ok ? { ok: true, providerMessageId: 'x' } : { ok: false, error: 'down' }; } });
  await db.query('BEGIN');
  try {
    await db.query(`UPDATE public.messaging_settings SET owner_notify_enabled = true, owner_notify_phone = NULL, owner_bale_chat_id = '123456789' WHERE seller_id = $1`, [A]);
    await db.query(`INSERT INTO public.job_runs (seller_id, job_type, idempotency_key, status, started_at) VALUES ($1, 'market_basket', $2, 'failed', $3::timestamptz - interval '1 hour')`,
      [A, `t-${randomUUID()}`, at]);
    await db.query('SAVEPOINT a');
    // the job's own transactions (BEGIN/COMMIT inside alertOwner) become savepoint-less statements here: run them on this client
    const tx = { query: (sql, p) => (/^(BEGIN|COMMIT|ROLLBACK)$/.test(sql) ? db.query(sql === 'BEGIN' ? 'SAVEPOINT j' : sql === 'COMMIT' ? 'RELEASE SAVEPOINT j' : 'ROLLBACK TO SAVEPOINT j') : db.query(sql, p)) };
    const r = await alertOwner(tx, A, at, { provider: fake('sms', true), baseUrl: 'https://shop.example.ir', bale: fake('bale', true) });
    assert.equal(r.sent, true);
    assert.equal(r.via, 'bale');
    assert.deepEqual(sent, [['bale', '123456789']], 'Bale only: no phone, no SMS');
    await db.query('RESET ROLE');   // the job's SET LOCAL ROLE app_worker outlives its savepoint
    const row = (await db.query(`SELECT status, provider FROM public.owner_notifications WHERE seller_id = $1 AND kind = 'alert' AND day = '2026-10-23'`, [A])).rows;
    assert.ok(row.length >= 1 && row.every((x) => x.status === 'sent' && x.provider === 'bale'), JSON.stringify(row));
    // with a phone as well and Bale down: SMS takes over (a later problem the same day)
    await db.query('ROLLBACK TO SAVEPOINT a');
    sent.length = 0;
    await db.query(`UPDATE public.messaging_settings SET owner_notify_phone = '09120000000' WHERE seller_id = $1`, [A]);
    const r2 = await alertOwner(tx, A, at, { provider: fake('sms', true), baseUrl: 'https://shop.example.ir', bale: fake('bale', false) });
    assert.equal(r2.via, 'sms');
    assert.deepEqual(sent, [['bale', '123456789'], ['sms', '09120000000']]);
  } finally {
    await db.query('ROLLBACK');
  }
});

// 0172: the scheduler stopped (the health check cannot alert then): the owner's frame says so on every page
test('worker_stopped_minutes: only once a running scheduler stopped; owner only', async () => {
  const { tenant } = await import('./helpers.mjs');
  const beat = (ago, note = 'tick:1') => asRole(db, 'none', () => db.query(`INSERT INTO public.scheduler_runs (job, slot, status, finished_at, note)
      VALUES ('_worker', 'heartbeat', 'succeeded', now() - $1::interval, $2)
      ON CONFLICT (job, slot) DO UPDATE SET finished_at = EXCLUDED.finished_at, note = EXCLUDED.note, status = 'succeeded'`, [ago, note]));
  const stopped = async () => (await q1('SELECT public.worker_stopped_minutes() AS m')).m;
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query("DELETE FROM public.scheduler_runs WHERE job = '_worker'"));
    assert.equal(await stopped(), null, 'never ran: the status page explains the set-up; no alarm on every page');
    await beat('5 minutes');
    assert.equal(await stopped(), null, 'running');
    await beat('3 hours');
    assert.equal(Number(await stopped()), 180);
    await beat('30 minutes', 'tick:10');
    assert.equal(await stopped(), null, 'a scheduler started every 10 minutes is stopped after 35');
  });
  await asClaims(db, tenant(A), async () => {
    await beat('3 hours');
    assert.equal(await stopped(), null, 'staff: the owner\'s concern');
  });
});
