// Migration 0051: owner digest SMS. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { digestText } from '../scripts/jobs/notify-owner.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c7', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('digest text: counts in Persian digits and a link to /today, nothing about customers', () => {
  const t = digestText({ campaigns: 1, suggestions: 3, bundles: 0, corrections: 0, referrals: 0, held_back: 1 }, 'https://shop.example.ir/');
  assert.equal(t, '۵ مورد منتظر تصمیم شماست: ۱ کمپین، ۳ پیشنهاد، ۱ کمپین ارسال‌نشده.\nبررسی: https://shop.example.ir/today');
});

test('claim: off by default; on with a phone and something waiting -> once per day; the result is recorded; owner-only history', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const worker = async (sql, p) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
      try { return (await asRole(db, 'app_worker', () => db.query(sql, p))).rows; }
      finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
    };
    // something waits: one pending suggestion (fixture)
    const c = (await q1('SELECT id FROM public.customers ORDER BY code LIMIT 1')).id;
    await asRole(db, 'none', () => db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status, idempotency_key, expires_at)
      VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'medium', 'sms', 'empathetic', 'none', 'pending_approval', 'notify-test-1', now() + interval '1 day')`, [A, c]));
    assert.equal((await worker('SELECT * FROM public.claim_owner_digest($1::date)', [SEED_ANCHOR])).length, 0, 'off by default');
    await expectSqlError(db, 'UPDATE public.messaging_settings SET owner_notify_enabled = true WHERE seller_id = $1', [A], '23514');   // needs a phone
    await db.query("UPDATE public.messaging_settings SET owner_notify_enabled = true, owner_notify_phone = '+989121234567' WHERE seller_id = $1", [A]);
    const [claim] = await worker('SELECT * FROM public.claim_owner_digest($1::date)', [SEED_ANCHOR]);
    assert.equal(claim.phone, '+989121234567');
    assert.ok(Number(claim.summary.suggestions) >= 1);
    assert.equal((await worker('SELECT * FROM public.claim_owner_digest($1::date)', [SEED_ANCHOR])).length, 0, 'never twice a day');
    await worker('SELECT public.record_owner_notification($1, $2, true, $3, $4, NULL)', [claim.notification_id, 'متن', 'sandbox', 'sbx-1']);
    const row = await q1('SELECT status, provider_message_id, text FROM public.owner_notifications WHERE id = $1', [claim.notification_id]);
    assert.deepEqual([row.status, row.provider_message_id, row.text], ['sent', 'sbx-1', 'متن']);
    await expectSqlError(db, 'SELECT * FROM public.claim_owner_digest($1::date)', [SEED_ANCHOR], '42501');   // users cannot claim
  });
  await asClaims(db, tenant(A), async () => {
    assert.equal((await db.query('SELECT 1 FROM public.owner_notifications')).rowCount, 0, 'staff see no owner notifications');
  });
});
