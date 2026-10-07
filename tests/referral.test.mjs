// Migration 0031: referral engine (PDF §9, §3 Referral Logs, §18). Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
const key = () => `test-${randomUUID()}`;
const today = () => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
const plusDays = (d) => new Date(Date.parse(`${today()}T00:00:00Z`) + d * 86_400_000).toISOString().slice(0, 10);
const asWorker = async (fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  await db.query('SET LOCAL ROLE app_worker');
  const out = await fn();
  await db.query('SET LOCAL ROLE authenticated');
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return out;
};
const process = (asOf) => asWorker(() => r('SELECT public.process_referrals($1::date) AS r', [asOf]));
const newCustomer = async (extra = {}) => (await q1(
  `INSERT INTO public.customers (code, phone, email, consent_sms, consent_email) VALUES ($1, $2, $3, true, true) RETURNING id`,
  [`RF-${randomUUID().slice(0, 8)}`, extra.phone ?? null, extra.email ?? null])).id;
const invoice = async (customer, at, total, status = 'completed') => (await q1(
  `INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
   VALUES ($1, $2, $3, $4::numeric, $4::numeric, $4::numeric * 0.3, $5::timestamptz) RETURNING id`,
  [customer, `RF-${randomUUID().slice(0, 8)}`, status, total, at])).id;
/** an eligible referrer: two completed orders, satisfied, SMS consent */
async function referrer() {
  const c = await newCustomer({ phone: `+98912${String(Math.floor(Math.random() * 1e7)).padStart(7, '0')}` });
  await invoice(c, `${SEED_ANCHOR}T08:00:00Z`, 1_000_000);
  await invoice(c, `${plusDays(-3)}T08:00:00Z`, 1_000_000);
  return c;
}
const walletOf = async (c) => Number((await q1('SELECT balance FROM public.wallet_accounts WHERE customer_id = $1', [c]))?.balance ?? 0);

test('invite: only eligible, satisfied customers with consent; never a new one; owner only; code is stable', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const fresh = await newCustomer();
    await invoice(fresh, `${SEED_ANCHOR}T08:00:00Z`, 1_000_000);
    const no = await r('SELECT public.invite_referral($1, $2::date) AS r', [fresh, today()]);
    assert.equal(no.invited, false);
    assert.ok(no.reasons.includes('too_few_orders'), 'a new customer is never asked (PDF §9)');
    const unhappy = await referrer();
    await db.query("INSERT INTO public.customer_events (customer_id, event_type, occurred_at) VALUES ($1, 'complained', now() - interval '2 days')", [unhappy]);
    assert.ok((await r('SELECT public.invite_referral($1, $2::date) AS r', [unhappy, today()])).reasons.includes('unresolved_complaint'));
    const ok = await referrer();
    const inv = await r('SELECT public.invite_referral($1, $2::date) AS r', [ok, today()]);
    assert.equal(inv.invited, true, JSON.stringify(inv));
    assert.match(inv.referral_code, /^R[0-9A-F]{7}$/);
    const again = await r('SELECT public.invite_referral($1, $2::date) AS r', [ok, today()]);
    assert.deepEqual([again.invited, again.reason, again.referral_code], [false, 'already_invited', inv.referral_code]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, 'SELECT public.invite_referral($1, $2::date)', [ok, today()], '42501');
  });
});

test('the invite text carries no claim, and each recipient gets their own code when it is sent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const msg = await r("SELECT app.suggestion_message('referral_invite', 0, 'نگارین', NULL) AS r");
    assert.ok(msg.includes('{referral_code}'));
    assert.deepEqual(await r('SELECT app.message_claims($1) AS r', [msg]), []);
    const c = await referrer();
    const code = (await r('SELECT public.invite_referral($1, $2::date) AS r', [c, today()])).referral_code;
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    await asWorker(() => db.query("SELECT public.execute_suggestions($1::date, now())", [today()]));
    const camp = await q1(`SELECT c.id, c.status, c.message FROM public.campaigns c JOIN public.smart_suggestions s ON s.campaign_id = c.id
      WHERE s.customer_id = $1 AND s.suggestion_type = 'referral_invite'`, [c]);
    assert.ok(camp, 'the invite became a campaign');
    assert.ok(camp.message.includes('{referral_code}'));
    const assigned = await q1('SELECT group_name FROM public.campaign_assignments WHERE campaign_id = $1 AND customer_id = $2', [camp.id, c]);
    assert.ok(['treatment', 'control'].includes(assigned.group_name));
    // deterministic check of the substitution: a whole audience, every recipient with its own code
    await asRole(db, 'none', () => db.query(
      "UPDATE public.customers SET referral_code = 'RT' || upper(substr(md5(id::text), 1, 6)) WHERE seller_id = $1 AND referral_code IS NULL AND erased_at IS NULL", [A]));
    const cid = (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days)
      VALUES ('کد آزمون', 'retention', '{"segments":["At Risk","Churned","VIP","Others","New","Opportunity"]}', $1, 'sms', 5, 7) RETURNING id`,
      [msg.replace('{referral_code}', '{referral_code}')])).id;
    assert.ok((await asWorker(() => r("SELECT app.submit_campaign_at($1, $2::date) AS r", [cid, today()]))).accepted);
    await asRole(db, 'none', () => db.query("UPDATE public.campaigns SET status = 'approved' WHERE id = $1 AND status = 'pending_approval'", [cid]));
    // a fixed daytime moment (quiet hours hold messages at night), on a day nothing else messages
    await asWorker(() => db.query("SELECT app.dispatch_campaign_at($1, '2026-10-04T07:00:00Z')", [cid]));
    const claimed = (await asWorker(() => db.query("SELECT * FROM public.claim_outbox_batch(500, '2026-10-04T07:05:00Z', 300)"))).rows
      .filter((x) => x.campaign_id === cid);
    assert.ok(claimed.length > 0, 'messages were claimed');
    const codes = new Map((await db.query('SELECT id, referral_code FROM public.customers WHERE id = ANY ($1)', [claimed.map((x) => x.customer_id)])).rows.map((x) => [x.id, x.referral_code]));
    for (const m of claimed) {
      assert.ok(!m.message.includes('{referral_code}'), 'placeholder never leaves the database');
      assert.ok(m.message.includes(codes.get(m.customer_id)), `own code for ${m.customer_id}`);
    }
    assert.ok(code);
  });
});

test('register: a clean referral credits the referee; fraud signals send it to review or reject it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const ref = await referrer();
    const code = (await r('SELECT public.invite_referral($1, $2::date) AS r', [ref, today()])).referral_code;
    const friend = await newCustomer();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);   // staff at sign-up
    const ok = await r('SELECT public.register_referral($1, $2, $3) AS r', [friend, code.toLowerCase(), key()]);
    assert.deepEqual([ok.status, ok.fraud_score], ['registered', 0]);
    assert.equal(await walletOf(friend), 50_000, 'first-purchase gift for the referee');
    assert.equal((await q1('SELECT referred_by_customer_id FROM public.customers WHERE id = $1', [friend])).referred_by_customer_id, ref);
    await expectSqlError(db, 'SELECT public.register_referral($1, $2, $3)', [ref, code, key()], '23514');          // self-referral
    await expectSqlError(db, 'SELECT public.register_referral($1, $2, $3)', [friend, code, key()], '23505');       // already referred
    // shared phone with some other customer: review, no credit until the owner decides
    const other = await newCustomer({ phone: '+989120000999' });
    const sus = await newCustomer({ phone: '+989120000999' });
    const rev = await r('SELECT public.register_referral($1, $2, $3) AS r', [sus, code, key()]);
    assert.equal(rev.status, 'review', JSON.stringify(rev));
    assert.equal(await walletOf(sus), 0);
    assert.ok(other);
    await expectSqlError(db, 'SELECT public.decide_referral($1, true, NULL)', [rev.referral_id], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.equal((await r('SELECT public.decide_referral($1, true, $2) AS r', [rev.referral_id, 'بررسی شد؛ خواهر و برادر'])).status, 'registered');
    assert.equal(await walletOf(sus), 50_000);
    // same phone as the referrer: blocked (and the referrer is flagged from now on)
    const refPhone = (await q1('SELECT phone FROM public.customers WHERE id = $1', [ref])).phone;
    const twin = await newCustomer({ phone: refPhone });
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    const bad = await r('SELECT public.register_referral($1, $2, $3) AS r', [twin, code, key()]);
    assert.equal(bad.status, 'rejected');
    assert.ok(bad.fraud_reasons.includes('same_phone_as_referrer'));
    assert.equal(await walletOf(twin), 0);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.ok((await r('SELECT app.referral_ineligibility($1, $2, $3::date) AS r', [A, ref, today()])).includes('fraud_flag'));
  });
});

test('lifecycle: qualifying first order -> held through the return window -> referrer rewarded once; refund reverses', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const ref = await referrer();
    const code = (await r('SELECT public.invite_referral($1, $2::date) AS r', [ref, today()])).referral_code;
    const friend = await newCustomer();
    const reg = await r('SELECT public.register_referral($1, $2, $3) AS r', [friend, code, key()]);
    await invoice(friend, new Date(Date.now() + 3_600_000).toISOString(), 300_000);   // below the minimum order: does not qualify
    const order = await invoice(friend, new Date(Date.now() + 7_200_000).toISOString(), 900_000);
    const p1 = await process(plusDays(2));
    assert.equal(p1.qualified, 1);
    let log = await q1('SELECT status, first_order_id FROM public.referral_logs WHERE id = $1', [reg.referral_id]);
    assert.deepEqual([log.status, log.first_order_id], ['qualified', order]);
    assert.equal((await q1('SELECT referral_id FROM public.invoices WHERE id = $1', [order])).referral_id, reg.referral_id);
    const before = await walletOf(ref);
    assert.equal((await process(plusDays(10))).rewarded, 0, 'held until the 14-day return window passes');
    const p2 = await process(plusDays(16));
    assert.equal(p2.rewarded, 1);
    assert.equal(await walletOf(ref), before + 100_000);
    assert.equal((await process(plusDays(17))).rewarded, 0, 'idempotent');
    // the first order is refunded after the release: what is left of the reward goes back
    await db.query("UPDATE public.invoices SET status = 'returned' WHERE id = $1", [order]);
    const p3 = await process(plusDays(18));
    assert.equal(p3.reversed, 1);
    log = await q1('SELECT status FROM public.referral_logs WHERE id = $1', [reg.referral_id]);
    assert.equal(log.status, 'reversed');
    assert.equal(await walletOf(ref), before);
    assert.deepEqual((await db.query('SELECT * FROM public.wallet_audit()')).rows, []);
  });
});

test('0041: a reward paid in points is taken back on a refund; a refund before release frees the invoice; whole points only', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query(`INSERT INTO public.referral_programs (seller_id, referrer_reward_type, referrer_reward)
      VALUES ($1, 'points', 500) ON CONFLICT (seller_id) DO UPDATE SET referrer_reward_type = 'points', referrer_reward = 500`, [A]));
    // 0.4 points used to round to 0 and abort the whole run
    await expectSqlError(db, "UPDATE public.referral_programs SET referrer_reward = 0.4 WHERE seller_id = $1", [A], '23514');
    const ref = await referrer();
    const code = (await r('SELECT public.invite_referral($1, $2::date) AS r', [ref, today()])).referral_code;
    const friend = await newCustomer();
    const reg = await r('SELECT public.register_referral($1, $2, $3) AS r', [friend, code, key()]);
    const points = async () => Number((await q1('SELECT points_balance FROM public.loyalty_accounts WHERE customer_id = $1', [ref]))?.points_balance ?? 0);
    // refund BEFORE release: back to registered, and the cancelled order no longer points at the referral
    const first = await invoice(friend, new Date(Date.now() + 3_600_000).toISOString(), 900_000);
    assert.equal((await process(plusDays(2))).qualified, 1);
    await db.query("UPDATE public.invoices SET status = 'cancelled' WHERE id = $1", [first]);
    await process(plusDays(3));
    assert.equal((await q1('SELECT status FROM public.referral_logs WHERE id = $1', [reg.referral_id])).status, 'registered');
    assert.equal((await q1('SELECT referral_id FROM public.invoices WHERE id = $1', [first])).referral_id, null);
    // a new qualifying order, released in points, then refunded: the points go back
    const order = await invoice(friend, new Date(Date.now() + 7_200_000).toISOString(), 900_000);
    await process(plusDays(4));
    assert.equal((await db.query('SELECT 1 FROM public.invoices WHERE referral_id = $1', [reg.referral_id])).rowCount, 1, 'one invoice per referral');
    const before = await points();
    assert.equal((await process(plusDays(20))).rewarded, 1);
    assert.equal(await points(), before + 500);
    await db.query("UPDATE public.invoices SET status = 'returned' WHERE id = $1", [order]);
    assert.equal((await process(plusDays(21))).reversed, 1);
    assert.equal(await points(), before, 'the 500 points are reversed');
    const rev = await q1("SELECT transaction_type, direction, points FROM public.loyalty_transactions WHERE idempotency_key = $1", [`referral:reverse:${reg.referral_id}`]);
    assert.deepEqual([rev.transaction_type, rev.direction, rev.points], ['reverse', -1, 500]);
  });
});

test('caps and expiry: a referrer past the yearly cap is not rewarded; a stale registration expires', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('INSERT INTO public.referral_programs (seller_id, max_rewards_per_year, hold_days) VALUES ($1, 1, 0) ON CONFLICT (seller_id) DO UPDATE SET max_rewards_per_year = 1, hold_days = 0', [A]);
    const ref = await referrer();
    const code = (await r('SELECT public.invite_referral($1, $2::date) AS r', [ref, today()])).referral_code;
    for (let i = 0; i < 2; i++) {
      const f = await newCustomer();
      await r('SELECT public.register_referral($1, $2, $3) AS r', [f, code, key()]);
      await invoice(f, new Date(Date.now() + 3_600_000 * (i + 1)).toISOString(), 900_000);
    }
    const p = await process(plusDays(2));
    assert.deepEqual([p.rewarded, p.capped], [1, 1]);
    const lazy = await newCustomer();
    await r('SELECT public.register_referral($1, $2, $3) AS r', [lazy, code, key()]);
    assert.ok((await process(plusDays(70))).expired >= 1);
    assert.equal((await q1('SELECT status FROM public.referral_logs WHERE referee_id = $1', [lazy])).status, 'expired');
  });
});

test('idempotent registration; KPIs; other sellers see nothing', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const ref = await referrer();
    const code = (await r('SELECT public.invite_referral($1, $2::date) AS r', [ref, today()])).referral_code;
    const f = await newCustomer();
    const k = key();
    const a1 = await r('SELECT public.register_referral($1, $2, $3) AS r', [f, code, k]);
    const a2 = await r('SELECT public.register_referral($1, $2, $3) AS r', [f, code, k]);
    assert.deepEqual([a2.duplicate, a2.referral_id], [true, a1.referral_id]);
    assert.equal(await walletOf(f), 50_000, 'credited once');
    const kpi = await r('SELECT public.kpi_summary($1::date, 30) AS r', [SEED_ANCHOR]);
    assert.ok(kpi.referral.registrations.value >= 1);
    assert.ok(Number(kpi.referral.reward_cost.value) >= 50_000);
    assert.equal(kpi.profit.referral_roi.definition.includes('not incremental'), true);
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.referral_logs WHERE seller_id = $1', [A])).n, 0);
  });
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.process_referrals(date)', 'EXECUTE') AS x", [role])).x, false);
  }
});
