// Migration 0102: a birthday greeting (no gift, no offer) for stores that turned it on, once a year, only for customers
// who may be messaged; executed as a measured campaign. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ignorePriceSensitivity, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0d5', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const queue = async (asOf) => { await claims(JOB); const n = await asRole(db, 'app_worker', async () => (await q1('SELECT public.queue_birthday_suggestions($1::date) AS n', [asOf])).n); await claims(ownerOf(A)); return n; };

/** two buyers with SMS consent: one born on 14 Oct, one on 29 Feb; the store's other birthdays cleared */
async function setup(enabled = true) {
  return asRole(db, 'none', async () => {
    await db.query('UPDATE public.messaging_settings SET birthday_enabled = $2 WHERE seller_id = $1', [A, enabled]);
    await db.query('UPDATE public.customers SET birth_date = NULL WHERE seller_id = $1', [A]);
    const rows = (await db.query(`SELECT c.id FROM public.customers c WHERE c.seller_id = $1 AND c.consent_sms AND NOT c.archived_for_marketing
      AND coalesce(c.phone, '') <> '' AND c.erased_at IS NULL AND NOT app.in_global_holdout($1, c.id)
      AND NOT app.is_fatigued($1, c.id, app.day_start('2026-10-14')) AND c.sms_undeliverable_at IS NULL
      AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.customer_id = c.id AND i.status = 'completed') ORDER BY c.id LIMIT 3`, [A])).rows;
    await db.query("UPDATE public.customers SET birth_date = '1990-10-14' WHERE id = $1", [rows[0].id]);
    await db.query("UPDATE public.customers SET birth_date = '1992-02-29' WHERE id = $1", [rows[1].id]);
    await db.query("UPDATE public.customers SET birth_date = '1985-10-14', consent_sms = false WHERE id = $1", [rows[2].id]);
    return rows.map((r) => r.id);
  });
}

test('only for stores that turned it on; once a year; only customers who may be messaged', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [born, leap, noConsent] = await setup(false);
    assert.equal(await queue('2026-10-14'), 0, 'off');
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET birthday_enabled = true WHERE seller_id = $1', [A]));
    assert.equal(await queue('2026-10-14'), 1);
    assert.equal(await queue('2026-10-14'), 0, 'a rerun adds nothing');
    const s = await q1("SELECT customer_id, status, recommended_incentive, risk_level, idempotency_key FROM public.smart_suggestions WHERE suggestion_type = 'birthday'");
    assert.deepEqual(s, { customer_id: born, status: 'approved', recommended_incentive: 'none', risk_level: 'low', idempotency_key: `birthday:${born}:2026` });
    assert.equal(await queue('2026-10-15'), 0, 'not his birthday');
    assert.equal(await queue('2027-02-28'), 1, '29 Feb celebrated on 28 Feb in a common year');
    assert.equal(await queue('2028-02-28'), 0, 'in a leap year: on the 29th');
    assert.equal(await queue('2028-02-29'), 1);
    void leap; void noConsent;
  });
});

test('the greeting goes out as a measured campaign without an incentive; its text has no offer or deadline', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await setup();
    await queue('2026-10-14');
    await claims(JOB);
    await asRole(db, 'app_worker', () => db.query("SELECT public.execute_suggestions('2026-10-14'::date, '2026-10-14T07:00:00Z'::timestamptz)"));
    await claims(ownerOf(A));
    const c = await q1(`SELECT c.objective, c.incentive_type, c.control_group_pct, c.message, c.name FROM public.campaigns c
      JOIN public.smart_suggestions s ON s.campaign_id = c.id WHERE s.suggestion_type = 'birthday'`);
    assert.equal(c.objective, 'retention');
    assert.equal(c.incentive_type, 'none');
    assert.equal(c.control_group_pct, 20);
    assert.match(c.message, /تولدتان مبارک/);
    assert.match(c.name, /تبریک تولد/);
    assert.doesNotMatch(c.message, /[0-9۰-۹]|تخفیف|هدیه|فقط|مهلت/, 'GR-05/GR-06');
  });
});

test('only the worker queues greetings', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.queue_birthday_suggestions(date)', 'EXECUTE') AS x", [role])).x, false, role);
  }
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.queue_birthday_suggestions($1::date)', ['2026-10-14'], '42501');
  });
});

test('the owner\'s discount: carried on the greeting, decided by the profit gate, never by Bale', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [born] = await setup();
    // the discount path itself; a price-insensitive customer gets the greeting only (0143, tests/margin-guardrail)
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A));
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET birthday_discount_pct = 10, bale_preferred = true WHERE seller_id = $1', [A]));
    await queue('2026-10-14');
    const s = await q1("SELECT recommended_incentive, reason_metadata_json -> 'discount' AS d FROM public.smart_suggestions WHERE suggestion_type = 'birthday'");
    assert.equal(s.recommended_incentive, 'discount');
    assert.equal(Number(s.d.discount_pct), 10);
    await claims(JOB);
    await asRole(db, 'app_worker', () => db.query("SELECT public.execute_suggestions('2026-10-14'::date, '2026-10-14T07:00:00Z'::timestamptz)"));
    await claims(ownerOf(A));
    const r = await q1(`SELECT s.status, s.decision_note, c.incentive_type, c.message, c.id AS campaign FROM public.smart_suggestions s
      LEFT JOIN public.campaigns c ON c.id = s.campaign_id WHERE s.suggestion_type = 'birthday'`);
    assert.equal(r.incentive_type, 'discount');
    assert.match(r.message, /تولدتان مبارک.*۱۰ درصد تخفیف.*۷ روز اعتبار/);
    if (r.status === 'cancelled') assert.match(r.decision_note, /campaign rejected/, 'the profit gate said no, with its reason');
    // a linked Bale chat does not take a birthday message
    await asRole(db, 'none', async () => {
      await db.query("UPDATE public.customers SET bale_chat_id = '4242', consent_bale = true WHERE id = $1", [born]);
      await db.query(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, idempotency_key)
        VALUES ($1, $2, $3, 'queued', now(), 'bday-bale')`, [A, r.campaign, born]);
    });
    const log = await asRole(db, 'none', () => q1("SELECT id FROM public.campaign_logs WHERE idempotency_key = 'bday-bale'"));
    await claims(JOB);
    const t = await asRole(db, 'app_worker', async () => (await db.query('SELECT * FROM public.message_bale_targets($1::uuid[])', [[log.id]])).rows);
    await claims(ownerOf(A));
    assert.equal(t.length, 0, 'birthday by SMS only');
  });
});
