// Migration 0143: no automated discount or credit for a price-insensitive customer (band «low»); value-add instead.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const w = (sql, params) => asRole(db, 'app_worker', async () => (await db.query(sql, params)).rows[0].r);
const JOB = { sub: '00000000-0000-0000-0000-00000000a0bc', role: 'authenticated', seller_id: A };

async function campaign(incentive, pct) {
  return (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days,
      incentive_type, incentive_discount_pct, expected_uplift_pct)
    VALUES ('آزمون حاشیه', 'winback', '{"segments": []}', 'سلام، کالاهای تازه رسیده؛ خوشحال می‌شویم سری بزنید.', 'sms', 20, 14, $1, $2, 5) RETURNING id`,
  [incentive, pct])).id;
}

test('a discount campaign leaves price-insensitive customers out of both groups; a plain message keeps them', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const low = (await db.query("SELECT customer_id FROM public.price_sensitivity($1::date) WHERE band = 'low'", [SEED_ANCHOR])).rows.map((r) => r.customer_id);
    assert.ok(low.length > 0, 'precondition: low-sensitivity customers in the seed');
    const disc = await campaign('discount', 10);
    await w('SELECT app.submit_campaign_at($1, $2::date) AS r', [disc, SEED_ANCHOR]);
    const a = (await db.query('SELECT customer_id, group_name, exclusion_reason FROM public.campaign_assignments WHERE campaign_id = $1', [disc])).rows;
    const lowRows = a.filter((r) => low.includes(r.customer_id));
    assert.ok(lowRows.length > 0);
    // earlier exclusions (consent, holdout…) keep their own reason; no low customer is in either group
    assert.ok(lowRows.every((r) => r.group_name === 'excluded'));
    assert.ok(lowRows.some((r) => r.exclusion_reason === 'price_insensitive'));
    assert.ok(a.filter((r) => r.exclusion_reason === 'price_insensitive').every((r) => low.includes(r.customer_id)), 'only the low band');
    const plain = await campaign('none', 0);
    await w('SELECT app.submit_campaign_at($1, $2::date) AS r', [plain, SEED_ANCHOR]);
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.campaign_assignments WHERE campaign_id = $1 AND exclusion_reason = 'price_insensitive'", [plain])).n, 0);
  });
});

test('the birthday greeting goes to a price-insensitive customer without the owner\'s discount', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const low = (await db.query(`SELECT p.customer_id FROM public.price_sensitivity($1::date) p JOIN public.customers c ON c.id = p.customer_id
      WHERE p.band = 'low' AND c.consent_sms AND NOT c.archived_for_marketing AND coalesce(c.phone, '') <> '' AND c.sms_undeliverable_at IS NULL
      ORDER BY 1`, [SEED_ANCHOR])).rows.map((r) => r.customer_id);
    const c = await asRole(db, 'none', async () => (await q1("SELECT id FROM unnest($1::uuid[]) id WHERE NOT app.in_global_holdout($2, id) AND NOT app.is_fatigued($2, id, app.day_start('2026-10-14')) LIMIT 1", [low, A])).id);
    await asRole(db, 'none', async () => {
      await db.query('UPDATE public.messaging_settings SET birthday_enabled = true, birthday_discount_pct = 10 WHERE seller_id = $1', [A]);
      await db.query("UPDATE public.customers SET birth_date = '1990-10-14' WHERE id = $1", [c]);
    });
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
    await asRole(db, 'app_worker', () => db.query("SELECT public.queue_birthday_suggestions('2026-10-14'::date)"));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const s = await q1("SELECT recommended_incentive, reason_metadata_json AS m FROM public.smart_suggestions WHERE suggestion_type = 'birthday' AND customer_id = $1", [c]);
    assert.ok(s, 'the greeting is queued');
    assert.equal(s.recommended_incentive, 'none');
    assert.equal(s.m.discount, undefined);
    assert.match(s.m.margin_guardrail, /price-insensitive/);
  });
});
