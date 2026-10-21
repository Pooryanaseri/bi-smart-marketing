// Migration 0059: the calendar is the owner's in the database too; the owner's digest is retried (3 a day at most).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c7', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('calendar: staff can read but not add, change or delete; the owner can', async () => {
  await asClaims(db, tenant(A), async () => {
    const n = (await q1('SELECT count(*)::int AS n FROM public.events_calendar')).n;
    assert.ok(n > 0, 'staff read the calendar');
    await expectSqlError(db, "INSERT INTO public.events_calendar (title, event_date, type) VALUES ('کارمند', '2026-12-01', 'other')", [], '42501');
    assert.equal((await db.query("UPDATE public.events_calendar SET title = 'تغییر'")).rowCount, 0);
    assert.equal((await db.query('DELETE FROM public.events_calendar')).rowCount, 0);
  });
  await asClaims(db, ownerOf(A), async () => {
    const id = (await q1("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('مالک', '2026-12-01', 'other') RETURNING id")).id;
    assert.equal((await db.query('UPDATE public.events_calendar SET event_date = event_date + 1 WHERE id = $1', [id])).rowCount, 1);
    assert.equal((await db.query('DELETE FROM public.events_calendar WHERE id = $1', [id])).rowCount, 1);
  });
});

test('owner digest: a failed send is retried the same day (same key), at most 3 attempts; a sent one never again', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const worker = async (sql, p) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
      try { return (await asRole(db, 'app_worker', () => db.query(sql, p))).rows; }
      finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
    };
    const c = (await q1('SELECT id FROM public.customers ORDER BY code LIMIT 1')).id;
    await asRole(db, 'none', () => db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status, idempotency_key, expires_at)
      VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'medium', 'sms', 'empathetic', 'none', 'pending_approval', 'notify-retry-1', now() + interval '1 day')`, [A, c]));
    await db.query("UPDATE public.messaging_settings SET owner_notify_enabled = true, owner_notify_phone = '+989121234567' WHERE seller_id = $1", [A]);
    const claim = async () => (await worker('SELECT * FROM public.claim_owner_digest($1::date)', [SEED_ANCHOR]))[0] ?? null;
    const fail = (id) => worker('SELECT public.record_owner_notification($1, $2, false, $3, NULL, $4)', [id, 'متن', 'sandbox', 'provider down']);
    const first = await claim();
    assert.ok(first);
    assert.equal(await claim(), null, 'while it is being sent: not again');
    await fail(first.notification_id);
    const second = await claim();
    assert.deepEqual([second.notification_id, second.idempotency_key], [first.notification_id, first.idempotency_key], 'same row, same key');
    await fail(second.notification_id);
    const third = await claim();
    assert.ok(third);
    await fail(third.notification_id);
    assert.equal(await claim(), null, 'three attempts a day at most');
    const row = await q1('SELECT attempts, status FROM public.owner_notifications WHERE id = $1', [first.notification_id]);
    assert.deepEqual([row.attempts, row.status], [3, 'failed']);
    // a stuck "sending" (worker crashed) is retried after 30 minutes; a sent one never
    await asRole(db, 'none', () => db.query("UPDATE public.owner_notifications SET attempts = 1, status = 'sending', claimed_at = now() - interval '31 minutes' WHERE id = $1", [first.notification_id]));
    const again = await claim();
    assert.equal(again.notification_id, first.notification_id);
    await worker('SELECT public.record_owner_notification($1, $2, true, $3, $4, NULL)', [again.notification_id, 'متن', 'sandbox', 'sbx-9']);
    assert.equal(await claim(), null, 'sent: never twice');
  });
});
