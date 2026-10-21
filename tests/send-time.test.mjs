// Migration 0046: send-time optimization. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

/** a customer who bought at these Tehran local times (UTC+3:30) */
async function buyer(localTimes) {
  const c = (await q1("INSERT INTO public.customers (code, phone, consent_sms) VALUES ($1, '+989120000001', true) RETURNING id", [`ST-${randomUUID().slice(0, 8)}`])).id;
  for (const t of localTimes) {
    await db.query(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'completed', 500000, 500000, 150000, ($3::timestamp AT TIME ZONE 'Asia/Tehran'))`, [c, `ST-${randomUUID().slice(0, 8)}`, t]);
  }
  return c;
}
const pref = (c, now) => asRole(db, 'none', async () => (await q1('SELECT app.preferred_send_at($1, $2, $3::timestamptz) AS t', [A, c, now])).t);

test('the usual purchase hour later today, never on a later day; never in quiet hours; not without enough history', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const evening = await buyer(['2026-08-01 19:10', '2026-08-20 19:40', '2026-09-05 19:05', '2026-09-10 12:00']);
    // 10:30 Tehran -> 19:00 Tehran the same day = 15:30 UTC
    assert.equal((await pref(evening, '2026-10-01T07:00:00Z')).toISOString(), '2026-10-01T15:30:00.000Z');
    // 20:30 Tehran: the hour has passed -> send now, not tomorrow (a later day escaped the daily cap, 0058)
    assert.equal(await pref(evening, '2026-10-01T17:00:00Z'), null);
    const night = await buyer(['2026-08-01 23:10', '2026-08-20 23:40', '2026-09-05 23:05']);
    assert.equal(await pref(night, '2026-10-01T07:00:00Z'), null, 'the usual hour is in the quiet hours: send now instead');
    const few = await buyer(['2026-08-01 19:10', '2026-08-20 19:40']);
    assert.equal(await pref(few, '2026-10-01T07:00:00Z'), null, 'two purchases are not a habit');
  });
});

test('dispatch schedules queued messages for the preferred hour when the setting is on; the outbox waits for it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const evening = await buyer(['2026-08-01 19:10', '2026-08-20 19:40', '2026-09-05 19:05']);
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true, send_time_optimization = true WHERE seller_id = $1', [A]));
    const id = (await q1(`INSERT INTO public.campaigns (name, objective, audience, inclusion_rules, message, channel, control_group_pct, attribution_window_days, incentive_type)
      VALUES ('زمان ارسال', 'retention', '{"segments": []}', $1, 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', 'sms', 5, 14, 'none') RETURNING id`,
      [{ customer_ids: [evening] }])).id;
    const w = (sql, p) => asRole(db, 'app_worker', async () => (await q1(sql, p)).r);
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    // a single-customer campaign: force the customer into treatment for this test (rolled back)
    await asRole(db, 'none', () => db.query("UPDATE public.campaign_assignments SET group_name = 'treatment', exclusion_reason = NULL WHERE campaign_id = $1", [id]));
    const st = await q1('SELECT status FROM public.campaigns WHERE id = $1', [id]);
    if (st.status === 'pending_approval') await db.query("SELECT public.decide_campaign($1, true, 'بررسی شد')", [id]);
    const d = await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z') AS r", [id]);
    assert.equal(d.scheduled_for_preferred_hour, 1);
    const log = await q1('SELECT status, next_attempt_at FROM public.campaign_logs WHERE campaign_id = $1', [id]);
    assert.equal(log.next_attempt_at.toISOString(), '2026-10-01T15:30:00.000Z');
    const logId = (await q1('SELECT id FROM public.campaign_logs WHERE campaign_id = $1', [id])).id;
    const mine = async (now) => (await asRole(db, 'app_worker', () => db.query('SELECT log_id FROM public.claim_outbox_batch(50, $1::timestamptz)', [now]))).rows.some((r) => r.log_id === logId);
    assert.equal(await mine('2026-10-01T08:00:00Z'), false, 'not before 19:00 Tehran');
    assert.equal(await mine('2026-10-01T15:31:00Z'), true, 'sent at the preferred hour');
  });
});
