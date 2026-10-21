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
