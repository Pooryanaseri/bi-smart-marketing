// Migration 0099: numbers that do not receive SMS are marked from delivery reports, left out of both campaign groups and
// of suggestions; the opt-out keyword and the service line. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { renderMessage } from '../src/lib/opt-out-token.mjs';
import { optOutKeyword } from '../src/lib/sms.mjs';
import { providerFromEnv } from '../scripts/lib/sms-providers.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const mark = (id) => asRole(db, 'none', () => q1('SELECT sms_undeliverable_at, sms_undeliverable_reason AS reason FROM public.customers WHERE id = $1', [id]));

/** n sent messages to one customer, reported through the provider id */
let batch = 0;
async function sent(n) {
  const tag = `reach-${batch++}`;
  return asRole(db, 'none', async () => {
    const c = await q1(`INSERT INTO public.campaigns (seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days)
      VALUES ($1, 'آزمون تحویل', 'winback', '{"segments":["At Risk"]}', 'سلام', 'sms', 20, 7) RETURNING id`, [A]);
    const cu = await q1("SELECT id FROM public.customers WHERE seller_id = $1 AND consent_sms AND coalesce(phone, '') <> '' ORDER BY id LIMIT 1", [A]);
    const ids = [];
    for (let i = 0; i < n; i++) {
      await db.query(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, sent_at, idempotency_key, provider, provider_message_id)
        VALUES ($1, $2, $3, 'sent', now() - make_interval(days => $4), now() - make_interval(days => $4), $5, 'test', $5)`, [A, c.id, cu.id, n - i, `${tag}-${i}`]);
      ids.push(`${tag}-${i}`);
    }
    return { customer: cu.id, ids };
  });
}
const receipt = (id, delivered, reason = null) => asRole(db, 'app_public_actions', async () =>
  (await q1("SELECT public.record_delivery_status('test', $1, $2, now(), $3) AS s", [id, delivered, reason])).s);

test('a "blocked" receipt marks the number at once; a new phone number clears it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await sent(1);
    assert.equal(await receipt(s.ids[0], false, 'blocked'), 'failed');
    const m = await mark(s.customer);
    assert.equal(m.reason, 'blocked');
    assert.equal((await asRole(db, 'none', () => q1('SELECT last_error FROM public.campaign_logs WHERE provider_message_id = $1', [s.ids[0]]))).last_error, 'provider reported undelivered (blocked)');
    await asRole(db, 'none', () => db.query("UPDATE public.customers SET phone = '09120000999' WHERE id = $1", [s.customer]));
    assert.equal((await mark(s.customer)).sms_undeliverable_at, null);
  });
});

test('three undelivered in a row without a reason: repeated failure; a delivered one in between does not count', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await sent(4);
    await receipt(s.ids[0], false);
    await receipt(s.ids[1], true);
    await receipt(s.ids[2], false);
    await receipt(s.ids[3], false);
    assert.equal((await mark(s.customer)).sms_undeliverable_at, null, 'the delivered one breaks the run');
    const t = await sent(3);
    for (const id of t.ids) await receipt(id, false, 'something-else');
    assert.equal((await mark(t.customer)).reason, 'repeated_failure', 'an unknown reason counts as none');
  });
});

test('left out of both campaign groups before the split, and out of suggestions', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const all = (await asRole(db, 'none', () => db.query("SELECT id FROM public.customers WHERE seller_id = $1 AND consent_sms AND NOT archived_for_marketing AND coalesce(phone, '') <> ''", [A]))).rows.map((r) => r.id);
    await asRole(db, 'none', () => db.query("UPDATE public.customers SET sms_undeliverable_at = now(), sms_undeliverable_reason = 'blocked' WHERE id = ANY($1)", [all]));
    const id = (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days)
      VALUES ('آزمون رسیدن', 'winback', '{"segments":["At Risk","Churned","Opportunity","VIP","New"]}', 'سلام، مجموعه جدید رسیده است.', 'sms', 20, 7) RETURNING id`)).id;
    await asRole(db, 'app_worker', () => db.query("SELECT app.submit_campaign_at($1, $2::date)", [id, SEED_ANCHOR]));
    const g = await asRole(db, 'none', async () => (await q1(`SELECT count(*) FILTER (WHERE group_name <> 'excluded')::int AS split,
        count(*) FILTER (WHERE exclusion_reason = 'sms_undeliverable')::int AS undeliverable
      FROM public.campaign_assignments WHERE campaign_id = $1`, [id])));
    assert.equal(g.split, 0, 'nobody in test or control');
    assert.ok(g.undeliverable > 0, 'excluded with its reason');
    const src = (await q1("SELECT pg_get_functiondef('public.generate_suggestions(date)'::regprocedure) AS s")).s;
    assert.equal(src.match(/app\.sms_undeliverable\(/g).length, 6, 'every suggestion audience checks it');
  });
});

test('only the owner clears a mark; reachability counts by reason; another store sees none', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await sent(1);
    await receipt(s.ids[0], false, 'invalid_number');
    const r = (await q1('SELECT public.sms_reachability() AS r')).r;
    assert.ok(r.invalid_number >= 1 && r.undeliverable >= r.invalid_number && r.consented >= r.undeliverable);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, 'SELECT public.clear_sms_undeliverable($1)', [s.customer], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await q1('SELECT public.clear_sms_undeliverable($1) AS ok', [s.customer])).ok, false);
    assert.equal((await q1('SELECT public.sms_reachability() AS r')).r.invalid_number, 0);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.equal((await q1('SELECT public.clear_sms_undeliverable($1) AS ok', [s.customer])).ok, true);
    assert.equal((await mark(s.customer)).sms_undeliverable_at, null);
  });
  assert.equal((await q1("SELECT has_function_privilege('authenticated', 'public.record_delivery_status(text,text,boolean,timestamptz,text)', 'EXECUTE') AS x")).x, false);
});

test('the opt-out keyword follows the link; owner messages use the service line', async () => {
  const t = renderMessage('سلام', { baseUrl: 'https://bi.example', logId: '11111111-2222-4333-8444-555555555555',
    secret: 'test-opt-out-secret-0123456789abcdef-xyz', optOutKeyword: 'لغو۱۱' });
  assert.match(t.split('\n')[1], /\/u\/\S+ یا ارسال «لغو۱۱»$/);
  assert.equal(optOutKeyword({ SMS_OPT_OUT_KEYWORD: ' لغو۱۱ ' }), 'لغو۱۱');
  assert.equal(optOutKeyword({}), null);
  assert.equal(optOutKeyword({ SMS_OPT_OUT_KEYWORD: 'x'.repeat(21) }), null);
  const env = { SMS_PROVIDER: 'http', SMS_HTTP_URL: 'http://localhost:1/x', SMS_HTTP_BODY_TEMPLATE: '{"to":"{to}","text":"{text}","line":"{from}"}',
    SMS_HTTP_ID_PATH: 'id', SMS_HTTP_SENDER: '3000123', SMS_SERVICE_SENDER: '2000456' };
  const lines = {};
  for (const purpose of ['marketing', 'service']) {
    const fetchImpl = async (_url, init) => { lines[purpose] = JSON.parse(init.body).line; return new Response('{"id":"1"}', { status: 200 }); };
    await providerFromEnv(env, { purpose, fetchImpl }).send({ to: '09120000000', text: 'x', idempotencyKey: `k-${purpose}` });
  }
  assert.deepEqual(lines, { marketing: '3000123', service: '2000456' });
  const noService = {};
  await providerFromEnv({ ...env, SMS_SERVICE_SENDER: '' }, { purpose: 'service', fetchImpl: async (_u, init) => { noService.line = JSON.parse(init.body).line; return new Response('{"id":"1"}'); } })
    .send({ to: '09120000000', text: 'x', idempotencyKey: 'k3' });
  assert.equal(noService.line, '3000123', 'no service line set: the usual line');
});
