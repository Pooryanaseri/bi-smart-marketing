// Regression tests for the independent security and database reviews
// (migration 20261005000008_security_hardening). One block per finding.
// Everything runs inside rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { buildDataset, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const owner = ownerOf;
const staff = { sub: seedUuid('user:negarin:staff'), role: 'authenticated', seller_id: A, seller_role: 'staff' };
const C = buildDataset().expectations.campaigns;
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const newCampaign = async (o = {}) => (await q1(
  `INSERT INTO public.campaigns (name, objective, audience, message, channel, budget, incentive_type, calendar_event_id)
   VALUES ($1, 'winback', $2, $3, 'sms', $4, $5, $6) RETURNING id`,
  [o.name ?? 'آزمون امنیت', o.audience ?? { segments: ['At Risk', 'Churned'] },
   o.message ?? 'سلام، مجموعه جدید رسیده است.', o.budget ?? null, o.incentive ?? 'none', o.event ?? null])).id;

// ---------------------------------------------------------------- C-01 ------
test('C-01: outbox and job functions are not callable by end users', async () => {
  const fns = [
    'public.claim_outbox_batch(integer,timestamptz,integer)',
    'public.report_send_result(uuid,boolean,text,text,text,timestamptz)',
    'public.refresh_product_affinity_rules(date)',
    'app.submit_campaign_at(uuid,date)',
    'app.dispatch_campaign_at(uuid,timestamptz)',
    'app.measure_campaign_at(uuid,date)',
  ];
  for (const f of fns) {
    const r = await q1(`SELECT has_function_privilege('authenticated', $1, 'EXECUTE') AS auth,
                               has_function_privilege('anon', $1, 'EXECUTE') AS anon,
                               has_function_privilege('app_worker', $1, 'EXECUTE') AS worker`, [f]);
    assert.deepEqual(r, { auth: false, anon: false, worker: true }, f);
  }
});

test('C-01: a worker for seller B cannot report on seller A\'s outbox message', async () => {
  // its own message of A (rolled back): the test does not depend on what the database already holds
  await asClaims(db, owner(A), async () => {
    const campaign = await newCampaign();
    await asRole(db, 'app_worker', async () => {
      await db.query("SELECT app.submit_campaign_at($1, '2026-10-01')", [campaign]);
      await db.query("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z')", [campaign]);
    });
    const { id } = await q1('SELECT id FROM public.campaign_logs WHERE campaign_id = $1 LIMIT 1', [campaign]);
    assert.ok(id, 'A has a message in the outbox');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(B))]);
    await asRole(db, 'app_worker', () =>
      expectSqlError(db, "SELECT public.report_send_result($1, true, 'kavenegar', '900000001')", [id], 'P0002'));
  });
});

test('C-01: a lease that expires on the last attempt is dead-lettered, not re-sent', async () => {
  await asClaims(db, owner(A), async () => {
    const id = await newCampaign();
    await asRole(db, 'app_worker', async () => {
      await db.query("SELECT app.submit_campaign_at($1, '2026-10-01')", [id]);
      await db.query("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z')", [id]);
    });
    const { id: logId } = await q1("SELECT id FROM public.campaign_logs WHERE campaign_id = $1 AND status = 'queued' LIMIT 1", [id]);
    await asRole(db, 'app_worker', () => db.query("SELECT * FROM public.claim_outbox_batch(500, '2026-10-01T07:01:00Z')"));
    // simulate a worker that crashed on its third attempt
    await asRole(db, 'app_definer', () =>
      db.query("UPDATE public.campaign_logs SET attempts = 3, next_attempt_at = '2026-10-01T07:02:00Z' WHERE id = $1", [logId]));
    const claimed = await asRole(db, 'app_worker', async () =>
      (await db.query("SELECT log_id FROM public.claim_outbox_batch(500, '2026-10-01T08:00:00Z')")).rows.map((r) => r.log_id));
    assert.ok(!claimed.includes(logId), 'must not be handed to the provider again');
    const row = await q1('SELECT status, last_error FROM public.campaign_logs WHERE id = $1', [logId]);
    assert.equal(row.status, 'failed');
    assert.match(row.last_error, /lease expired after max attempts/);
  });
});

// ---------------------------------------------------------------- F1 --------
test('F1: SECURITY DEFINER functions are owned by a role that cannot bypass RLS', async () => {
  const { rows } = await db.query(`
    SELECT p.oid::regprocedure::text AS fn, r.rolname, r.rolsuper, r.rolbypassrls
    FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE p.prosecdef AND n.nspname IN ('public', 'app')`);
  // These intentionally run as the system owner:
  //  - auth hook and signed public links work without a tenant claim
  //  - claimed_membership_role reads seller_members without recursing into its RLS
  //    (no arguments: it only answers for the caller's own claims)
  //  - log_consent_event appends history on behalf of writers without INSERT rights
  // Public birthday links resolve one opaque token without an authenticated seller.
  const systemPaths = ['birthday_link(uuid,integer,integer,integer)', 'birthday_unsubscribe(uuid)', 'custom_access_token_hook(jsonb)', 'opt_out_by_log(uuid)',
    'record_delivery_status(text,text,boolean,timestamp with time zone,text)',
    'app.claimed_membership_role()', 'app.log_consent_event()',
    // audit triggers append on behalf of every writer; tenants cannot call them directly
    'app.audit_append(uuid,text,text,uuid,jsonb,jsonb)', 'app.audit_row()', 'app.pos_guard_phone()', // write trigger guards number ownership across ingestion paths
    // jobs list active sellers before they have a seller claim (id + name only, app_worker only)
    'job_active_sellers()',
    // internal benchmark: aggregates across sellers, stores no seller-level row, app_worker only (PDF §16)
    'refresh_market_stats(date,integer)',
    // shop order webhook (0055): no seller claim yet; only an ENABLED connection, returns kind/version
    // (never a secret), and only queues the signed body for the seller's own worker
    'shop_integration_for_webhook(uuid)', 'receive_shop_event(uuid,text,jsonb,integer)',
    // a message's short link (0095): no seller claim; the code finds one sent message, sets its click once, returns
    // only the store's public destination URL
    'record_click(text,timestamp with time zone,boolean)',
    // the post-purchase question's page (0100): by its code only; one answer, or the customer's own SMS opt-out
    'feedback_page(text)', 'submit_feedback(text,integer,text,timestamp with time zone)', 'opt_out_by_feedback(text)',
    // the Bale bot's webhook (0101): /start <code> links one customer's chat (their consent); «لغو» unlinks the chat
    'bale_link(text,text)', 'bale_unlink(text)',
    // 0163: which active member of an active store a linked chat belongs to (ids, role and the store's name only), so the
    // webhook can work as that member under RLS; app_public_actions only, never a tenant
    'bale_member(text)',
    // 0164: the shop computer's printer agent sends a receipt before any claim: a live agent of an active store and the
    // SHA-256 of its token; it only stores the receipt as pending (a person records it); app_public_actions only
    'receive_printed_receipt(uuid,text,text,boolean,timestamp with time zone,text)',
    // the local email login (0115): before any claim exists; app_public_actions only; codes and tokens arrive hashed,
    // and only the HMAC of the right code (≤ 5 tries, 10 minutes) or a live refresh token yields a session
    'local_auth_request_code(text,text,text,text)', 'local_auth_verify_code(text,text,text,integer)',
    'local_auth_refresh(text,text,integer)', 'local_auth_logout(text)',
    'local_password_request(text,text,text,text)', 'local_password_set(text,text,text,text)',
    'local_password_lookup(text,text,text)', 'local_password_start(uuid,text,text,text,text,text,text)',
    'local_password_confirm(text,text,text)', 'local_password_session_live(uuid,uuid)',
    'app.password_revoke_on_user_change()', 'app.password_provision(uuid,text)', 'local_password_change(uuid,text,text)', 'local_password_signup(text,text,text,text,text,text,text)', 'team_invite_password(text,text,text)', 'operator_set_support_password(uuid,text,text)', 'reset_managed_password(uuid,text)',
    // the owner's team (0115): the claimed owner of the claimed store only; reads local_users, which no app role may
    'team_members()', 'team_invite(text,text)', 'team_set_status(uuid,text)',
    // signup (0116): before any claim, app_public_actions only, the same limits as the login
    'local_signup_request(text,text,text,text,text)', 'local_signup_request_v2(text,text,text,text,text,text)',
    // the gateway's return (0116): no session; the payment is found by the gateway's ticket and confirmed only after
    // the server verified that amount with the gateway; app_public_actions only
    'billing_payment_by_authority(text)', 'billing_confirm(text,text,boolean)',
    // the app's operator (0119): global price list, discount codes and a cross-store billing overview, behind
    // platform_operators (app.is_operator); billing_price reads the codes, which no app role may
    'app.is_operator()', 'app.billing_price(text,integer,text)', 'operator_billing_state()', 'operator_set_plan(text,text,bigint,boolean)',
    'operator_set_duration(integer,numeric,boolean)', 'operator_save_coupon(text,numeric,integer,timestamp with time zone,integer[],boolean,text)',
    // the digital receipt and gift links (0130): by a random 10-character code only, app_public_actions only; the
    // receipt shows one invoice and its friend link, the gift claim needs the HMAC of an SMS code (≤ 5 tries,
    // 10 minutes, rate-limited per number, address and link) and credits only that store's profit-gated gift
    'receipt_page(text)', 'opt_out_by_receipt(text)', 'gift_page(text)', 'gift_request_code(text,text,text,text)',
    'claim_gift(text,text,text,text,text,boolean)',
    // pre-order (0135): by its code only, app_public_actions only; shows one item and its real counts, and keeps one
    // reservation per number (no customer record, no payment), 10 an hour per address
    'preorder_page(text)', 'reserve_preorder(text,text,text,integer,boolean,text)',
    // the storefront (0153): by its code only while the owner keeps it on, app_public_actions only; shows active
    // products with price and in/out of stock (no counts), and turns «می‌خواهم» into one inquiry of that store
    // (a prospect by number; the SMS tick only a request the owner confirms), 10 an hour per address
    'hub_visit(text,uuid,uuid,boolean,text)', 'storefront_page(text)', 'storefront_request(text,uuid,text,text,boolean,text)',
    // the demo login (0156): app_public_actions only, behind the operator's access code in the app; claims only for a
    // member of an active sample store (sellers.is_demo), whose claims name a sample store
    'demo_login_claims(uuid)',
    // the customer's own page (0137): by its random code only, app_public_actions only; that customer's wallet, points,
    // last purchases and friend link, and their own SMS opt-out
    'customer_page(text)', 'opt_out_by_page(text)',
    // stores bring stores (0138): the new store's owner names the page or code they came from; resolving it reads
    // that one code in another store's table (only its seller id is used); the reward trigger adds one month to the
    // two subscriptions on the referred store's first payment, once
    'record_store_referral(text,text)', 'app.reward_store_referral()',
    // the operator's guarantee terms per plan (0139), like the price: behind app.is_operator, audited
    'operator_set_guarantee(text,integer,integer,numeric)',
    // the operator's tier terms (support, success fee rate and cap) and waiving a store's due fee with a reason (0178):
    // behind app.is_operator, audited
    'operator_set_plan_terms(text,text,numeric,numeric)', 'operator_waive_fee(uuid,text)',
    // the store's size for its price (0180): only the claimed store's own count of valid invoices (no seller argument);
    // the operator's size bands, behind app.is_operator, audited
    'app.store_size()', 'operator_set_size_band(text,integer,numeric)',
    // 0181: how many item lines count as one invoice, behind app.is_operator, audited
    'operator_set_lines_per_invoice(numeric)',
    // 0182: the same figure per trade, behind app.is_operator, audited
    'operator_set_industry_lines(text,numeric)',
    // 0184: whether the signed-in supporter may enter data — only that user's own membership of the claimed store and
    // the store's plan (read by the per-table write guard, which must see the membership whatever role is writing)
    'app.support_may_enter_data()',
    // 0187: the supporter's desk — the signed-in user's own active support memberships (names of those stores only),
    // and moving the user's own default store among the user's own active memberships (before any store claim fits)
    'my_support_stores()', 'switch_store(uuid)',
    // Supervisory reads and replies span stores. Role membership is checked inside the functions.
    // The background scan accepts no arguments and returns no store data. Only app_worker can run it.
    // Dedicated staff directory: live cross-store role checks, login timestamp for self only,
    // and two trigger-only guards (no direct execute grant).
    'kimia_team_board()', 'kimia_team_change(text,jsonb)', 'kimia_team_login()',
    'app.kimia_identity_guard()', 'app.kimia_member_guard()',
    'support_role_live()', 'support_overview(boolean)', 'support_manage(text,jsonb)', 'support_scan()',
    'support_pending_subscriptions()', 'support_activate_subscription(uuid)',
    // 0190: the goal guarantee — the claimed store's own ended goals, judged once; extends that store's subscription as
    // billing_confirm does (owner or the nightly worker); the operator's months and reach rate, behind app.is_operator
    'goal_guarantee_settle(date)', 'operator_goal_kpi()', 'operator_set_goal_guarantee(integer)',
    // 0194: the goal thresholds, one global row: each reader returns a number of the operator's settings and nothing of a
    // store; changing them is behind app.is_operator, audited
    'app.gs_margin_pct()', 'app.gs_coverage()', 'app.gs_fail_share()', 'app.gs_start_day()', 'app.gs_urgent_days()', 'app.gs_decision_days()',
    'operator_set_goal_settings(jsonb)',
    // 0195: the server's own error log (no store's data): written only by app_public_actions with masked text, read
    // by the health-check worker and the operator (behind app.is_operator); the table has no app-role access at all
    'record_app_error(text,text,text,text,text)', 'app_errors_recent(integer)', 'operator_app_errors(integer)',
    // 0196: three more readers of the same global goal thresholds (numbers only)
    'app.gs_gap_days()', 'app.gs_cash_over_share()', 'app.gs_new_store_down()',
    // 0197: a success card's public page, by its code only (app_public_actions; the snapshot of percentages the owner chose
    // to share, nothing else of the store)
    'success_card_page(text)',
    // 0198: the operator makes and lists stores across tenants, behind app.is_operator, audited in operator_audit
    'operator_select_owned(uuid)', 'operator_apply_term(uuid,integer,timestamp with time zone)', 'operator_create_store(jsonb)', 'operator_stores(text)', 'operator_set_support(uuid,text)', 'operator_extend_trial(uuid,integer)'];
  assert.ok(rows.length >= 14);
  for (const r of rows) {
    // The private team directory, journals and follow-ups grant no app role direct access.
    // These cross-store entry points must have the directory's owner, an empty search path,
    // a verified identity and an authenticated-only grant. Exercise actual scope in
    // growth-coaching-db and support-portfolio-db, including revocation and forged stores.
    // Scheduled coaching may only return a count or a yes/no reminder to the worker.
    // The private journal has no direct app_definer grants.
    if (['job_growth_pulse()', 'job_growth_due()'].includes(r.fn)) {
      const {rows:[guard]}=await db.query(`SELECT p.proowner=(SELECT relowner FROM pg_class WHERE oid='app.growth_journal'::regclass)
        AND p.proconfig @> ARRAY['search_path=""']
        AND p.prorettype = CASE WHEN p.proname='job_growth_due' THEN 'boolean'::regtype ELSE 'integer'::regtype END
        AND has_function_privilege('app_worker',p.oid,'EXECUTE')
        AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE')
        AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
        AND NOT has_function_privilege('app_public_actions',p.oid,'EXECUTE')
        AS ok FROM pg_proc p WHERE oid=$1::regprocedure`,[r.fn]);
      assert.equal(guard.ok,true,r.fn);
      continue;
    }
    // The membership trigger enforces a global limit across stores. Never expose it as an RPC.
    if (r.fn==='app.capacity_guard()') {
      const {rows:[guard]}=await db.query(`SELECT p.proowner=(SELECT relowner FROM pg_class WHERE oid='app.kimia_team'::regclass)
        AND p.proconfig @> ARRAY['search_path=""'] AND p.prorettype='trigger'::regtype
        AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE')
        AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
        AND NOT has_function_privilege('app_public_actions',p.oid,'EXECUTE')
        AS ok FROM pg_proc p WHERE oid=$1::regprocedure`,[r.fn]);
      assert.equal(guard.ok,true,r.fn);
      continue;
    }
    if (['app.manage_capacity(uuid,integer)','app.capacity_list()','app.coach_sample(uuid,integer,integer,boolean)','app.pilot_evidence(uuid[],date)',
         'store_classification(uuid,jsonb)','owner_growth_pulse()','growth_read(text)','growth_write(text,integer,jsonb)','growth_team(uuid,boolean)',
         // Only the private directory owner may read assignments across tenants. Both entry
         // points also enforce live assignment, explicit consent and team scope (growth-strategy).
         'coach_cases(text)','coach_case_change(text,uuid,text,uuid,integer)',
         'support_portfolio(date)','support_followup_change(text,date,text,uuid)',
         'kimia_store_visit(text,uuid)','kimia_store_visit_history()','app.kimia_monitor_scope()','kimia_monitor_service()'].includes(r.fn)) {
      const {rows:[guard]}=await db.query(`SELECT p.proowner=(SELECT relowner FROM pg_class WHERE oid='app.kimia_team'::regclass)
        AND p.proconfig @> ARRAY['search_path=""']
        AND has_function_privilege('authenticated',p.oid,'EXECUTE')
        AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
        AND NOT has_function_privilege('app_public_actions',p.oid,'EXECUTE')
        AS ok FROM pg_proc p WHERE oid=$1::regprocedure`,[r.fn]);
      assert.equal(guard.ok,true,r.fn);
      continue;
    }
    if (systemPaths.includes(r.fn)) continue;
    assert.deepEqual([r.rolname, r.rolsuper, r.rolbypassrls], ['app_definer', false, false], r.fn);
  }
});

test('F1: inside workflow functions RLS still scopes data to the caller\'s seller', async () => {
  await asClaims(db, tenant(A), async () => {
    const r = await q1(`SELECT count(DISTINCT seller_id)::int AS sellers, bool_and(seller_id = $1) AS only_a
                        FROM public.customers`, [A]);
    assert.deepEqual(r, { sellers: 1, only_a: true });
    const rfm = await q1("SELECT count(DISTINCT seller_id)::int AS n FROM public.customer_rfm('2026-10-01')");
    assert.equal(rfm.n, 1);
  }, 'app_definer');
  await asClaims(db, { sub: '00000000-0000-4000-8000-000000000009', role: 'authenticated' }, async () => {
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.customers')).n, 0, 'no claim, no rows');
  }, 'app_definer');
});

// ---------------------------------------------------------------- H-01 ------
test('H-01: staff cannot change messaging settings; owners can, within platform bounds', async () => {
  await asClaims(db, staff, async () => {
    const r = await db.query('UPDATE public.messaging_settings SET bulk_audience_threshold = 900, messaging_enabled = false');
    assert.equal(r.rowCount, 0, 'staff update matches no row');
    await expectSqlError(db, "INSERT INTO public.messaging_settings (seller_id) VALUES ($1)", [A], '42501');
  });
  await asClaims(db, owner(A), async () => {
    assert.equal((await db.query('UPDATE public.messaging_settings SET bulk_audience_threshold = 900')).rowCount, 1);
    await expectSqlError(db, 'UPDATE public.messaging_settings SET bulk_audience_threshold = 1000000', [], '23514');
    await expectSqlError(db, 'UPDATE public.messaging_settings SET high_risk_threshold = 100', [], '23514');
    await expectSqlError(db, 'UPDATE public.messaging_settings SET large_discount_pct = 45, max_discount_pct = 50', [], '23514');
  });
});

test('H-01: staff cannot start sending; the owner can', async () => {
  await asClaims(db, owner(A), async () => {
    const id = await newCampaign();
    await db.query('SELECT public.submit_campaign($1)', [id]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(staff)]);
    await expectSqlError(db, 'SELECT public.dispatch_campaign($1)', [id], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(owner(A))]);
    const r = (await db.query('SELECT public.dispatch_campaign($1) AS r', [id])).rows[0].r;
    assert.ok(['dispatched', 'reason'].some((k) => k in r), 'owner reaches the dispatch logic');
  });
});

// ---------------------------------------------------------------- M-01 ------
test('M-01: user-callable workflow functions take no time argument', async () => {
  const { rows } = await db.query(`
    SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
      AND p.proname IN ('submit_campaign', 'dispatch_campaign', 'measure_campaign', 'decide_campaign',
                        'reopen_campaign', 'claim_outbox_batch', 'report_send_result')`);
  const sig = Object.fromEntries(rows.map((r) => [r.proname, r.args]));
  assert.deepEqual(sig, {
    submit_campaign: 'p_campaign_id uuid',
    dispatch_campaign: 'p_campaign_id uuid',
    measure_campaign: 'p_campaign_id uuid',
    decide_campaign: 'p_campaign_id uuid, p_approve boolean, p_note text',
    reopen_campaign: 'p_campaign_id uuid',
  });
});

// ---------------------------------------------------------------- F3 --------
test('F3: budget and success KPI are frozen after submission; budget is enforced', async () => {
  await asClaims(db, owner(A), async () => {
    const id = await newCampaign();
    await db.query('SELECT public.submit_campaign($1)', [id]);
    await expectSqlError(db, 'UPDATE public.campaigns SET budget = 999999999 WHERE id = $1', [id], '42501');
    await expectSqlError(db, "UPDATE public.campaigns SET success_kpi = 'revenue' WHERE id = $1", [id], '42501');
    const tight = await newCampaign({ budget: 100 });
    const r = (await db.query('SELECT public.submit_campaign($1) AS r', [tight])).rows[0].r;
    assert.deepEqual([r.accepted, r.reason], [false, 'over_budget']);
  });
});

// ---------------------------------------------------------------- F10 -------
test('F10: tenants cannot write the job ledger or the derived rules', async () => {
  await asClaims(db, owner(A), async () => {
    await expectSqlError(db, 'DELETE FROM public.job_runs', [], '42501');
    await expectSqlError(db,
      "INSERT INTO public.job_runs (job_type, idempotency_key, status) VALUES ('x', 'x', 'succeeded')", [], '42501');
    await expectSqlError(db, 'UPDATE public.product_affinity_rules SET lift = 99', [], '42501');
  });
});

// ---------------------------------------------------------------- H-02 ------
test('H-02: normalisation defeats Unicode tricks', async () => {
  const n = async (t) => (await q1('SELECT app.normalize_message($1) AS t', [t])).t;
  assert.equal(await n('آخرين‌  فرصت'), 'آخرین فرصت');                 // Arabic yeh, ZWNJ, double space
  assert.equal(await n('عجـــله'), 'عجله');                                   // tatweel
  assert.equal(await n('ﻋﺠﻠﻪ'), 'عجله');                                      // presentation forms (NFKC)
  assert.equal(await n('فقط ۲ ساعت'), 'فقط 2 ساعت');                         // Persian digits
  assert.equal(await n('LAST Chance'), 'last chance');                 // NBSP + case
});

test('H-02: the reviewers\' bypass strings are all caught without a calendar event', async () => {
  const bypasses = [
    'فقط ۲ ساعت مونده!', 'فقط 2 ساعت باقی مانده', 'امروز آخرین روز است', 'فقط ۳ عدد باقی مانده',
    'Last chance! only today', 'فقط‌تا امروز', 'فقط  تا امروز', 'فقط تا امروز', 'آخرين فرصت',
    'عجـله کنید', 'ﻋﺠﻠﻪ کنید', '۵۰ نفر همین حالا این را می‌خرند', 'همین الان بخرید', 'موجودی رو به اتمام است',
    'only 3 left in stock', '12 people are viewing this', 'شمارش معکوس شروع شد',
  ];
  for (const m of bypasses) {
    const r = (await q1('SELECT public.validate_campaign_message($1, false) AS r', [m])).r;
    assert.ok(r, `not caught: ${m}`);
  }
});

test('H-02: scarcity and social proof are refused even with an event; ordinary text passes', async () => {
  const v = async (m, ev) => (await q1('SELECT public.validate_campaign_message($1, $2) AS r', [m, ev])).r;
  assert.equal(await v('فقط ۳ عدد باقی مانده', true), 'unverifiable_scarcity_claim');
  assert.equal(await v('۵۰ نفر همین حالا می‌خرند', true), 'fake_social_proof_or_timer');
  assert.equal(await v('آخرین فرصت حراج', true), null, 'a real event may back a deadline');
  for (const ok of [
    'سلام، مدتی است از شما خبری نداریم. مجموعه پاییزه نگارین رسیده است؛ هر وقت فرصت داشتید خوشحال می‌شویم سری بزنید.',
    'از همراهی شما سپاسگزاریم؛ برای خرید بعدی‌تان ۲۰٪ تخفیف در نظر گرفته‌ایم.',
    'سفارش شما ارسال شد و تا ۳ روز کاری می‌رسد.',
  ]) assert.equal(await v(ok, false), null, `false positive: ${ok}`);
});

test('H-02: a deadline backed by a real event still needs a human (deadline_claim)', async () => {
  await asClaims(db, owner(A), async () => {
    const ev = (await q1("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('حراج', '2027-01-15', 'promotion') RETURNING id")).id;
    const id = await newCampaign({ message: 'فقط تا پایان حراج زمستانه', event: ev });
    const r = (await db.query('SELECT public.submit_campaign($1) AS r', [id])).rows[0].r;
    assert.equal(r.status, 'pending_approval');
    assert.ok(r.approval_triggers.includes('deadline_claim'));
  });
});

// The seeded demo campaign still evaluates the same way after hardening.
test('demo cross-sell campaign keeps its deadline-claim approval path', async () => {
  const { message } = await q1('SELECT message FROM public.campaigns WHERE id = $1', [C['autumn-cross-sell'].id]);
  const claims = (await q1('SELECT app.message_claims($1) AS c', [message])).c;
  assert.deepEqual(claims, ['deadline']);
});
