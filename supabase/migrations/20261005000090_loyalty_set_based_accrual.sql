-- =============================================================================
-- 20261005000090_loyalty_set_based_accrual
-- accrue_loyalty earned, reversed and expired points one invoice / one lot at
-- a time: four or five statements per row, each planned when the session first
-- ran it. On a first run after importing a store's history (or the first night
-- of a big store) the loyalty accounts table grows from empty to tens of
-- thousands of rows inside that one transaction; the cached plans, made for an
-- empty table, looked accounts up through an index on the seller only and
-- filtered every account each time. Measured on 50k customers / 300k invoices:
-- 22 s for the first 10k invoices, 69 s for 20k, 219 s for 40k (quadratic; the
-- full run did not finish in 50 minutes; the tier step scanned the ledger per account). While it ran, every audited write of
-- that store waited for it (the audit log takes a per-store lock until commit).
-- - Steps 1-3 are now one statement each: points for every invoice at once
--   (the tier each account had when the run started, as before), the running
--   balance per account by a window over purchase order (earn) or ledger order
--   (reverse, expire), then one balance update per account.
-- - "Was this invoice reversed?" (steps 2 and 4) was a NOT EXISTS against the
--   ledger, which the planner, still sizing the ledger as it was before this
--   run's points, ran as a scan of the whole ledger per row (4,275 accounts x
--   4,275 rows). It is now one sorted set built once per step
--   (app.loyalty_reversed_invoices, jsonb: a binary search per row).
-- - The accounts to lock are taken from an array of ids (= ANY), not a
--   semi-join the planner, sizing the accounts table at its last analysis (a
--   few rows), ran as a loop re-reading every candidate per account.
-- - The function plans generically (plan_cache_mode): with the store's id
--   the foreign-key check of every new ledger row picked the index on
--   (seller_id, tier) and filtered all accounts (4.4 ms a row); the generic
--   plan uses the (seller_id, id) key (0.02 ms).
-- - 50k customers / 300k invoices, first run: 2 min 56 s (287k points, 95k
--   lots expired); before: not finished after 50 min. 15k invoices with 146
--   returns: 29 s + 213 s before, 5 s + 10-16 s after, identical ledger.
-- - Same ledger, same balances, same counts (compared with the old function on
--   the seed stores and the large test store); step 4 (tiers) is unchanged.
--   Audit: one balance change per account and run instead of one per invoice;
--   every ledger row is still audited.
-- Down: the per-row function back (no data change).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA app TO app_definer;

-- The invoices whose points were reversed, as a jsonb object keyed by invoice id: `?` is a binary search, so a check
-- per ledger row costs the same however the planner sizes the ledger (0090).
CREATE OR REPLACE FUNCTION app.loyalty_reversed_invoices(p_seller uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT coalesce(jsonb_object_agg(substr(x.idempotency_key, 17), true), '{}'::jsonb)
  FROM public.loyalty_transactions x
  WHERE x.seller_id = p_seller AND x.idempotency_key LIKE 'reverse:invoice:%'
$function$;
REVOKE ALL ON FUNCTION app.loyalty_reversed_invoices(uuid) FROM PUBLIC;
ALTER FUNCTION app.loyalty_reversed_invoices(uuid) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.accrue_loyalty(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.loyalty_programs%ROWTYPE;
  v_day     timestamptz := app.day_start(p_as_of);
  v_store   text;
  r         record;
  v_reversed_ids jsonb;
  v_ids     uuid[];
  v_earned  integer := 0;  v_reversed integer := 0;  v_expired integer := 0;  v_up integer := 0;  v_down integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RETURN jsonb_build_object('enabled', false); END IF;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- 1. earn: valid completed invoices past the return hold, once each.
  -- 0090: one statement for all of them, not one round of lookups per invoice. A first run after an import goes through
  -- years of invoices while the accounts table grows inside the same transaction, and per-row lookups planned on the
  -- empty table turned that into hours (quadratic). Same result: an account for every buyer, points per invoice with
  -- the tier the account had when the run started, the running balance per account in purchase order.
  WITH cand AS (
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
  )
  , new_accounts AS (
    INSERT INTO public.loyalty_accounts (seller_id, customer_id)
    SELECT DISTINCT v_seller, cand.customer_id FROM cand
    ON CONFLICT (seller_id, customer_id) DO NOTHING
  )
  SELECT array_agg(DISTINCT cand.customer_id) INTO v_ids FROM cand;
  WITH cand AS (
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
  ), acc AS (
    SELECT la.id, la.customer_id, la.points_balance,
           coalesce((SELECT (lt.benefits ->> 'points_multiplier')::numeric FROM public.loyalty_tiers lt
                      WHERE lt.seller_id = v_seller AND lt.code = la.tier), 1) AS mult
    FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.customer_id = ANY (v_ids)
    FOR UPDATE
  ), pts AS (
    SELECT cand.id, cand.purchased_at, acc.id AS account_id, acc.points_balance AS start_balance,
           floor(cand.paid / pg.toman_per_point * acc.mult)::integer AS points
    FROM cand JOIN acc ON acc.customer_id = cand.customer_id
  ), run AS (
    SELECT pts.*, pts.start_balance + sum(pts.points) OVER (PARTITION BY pts.account_id ORDER BY pts.purchased_at, pts.id) AS balance_after
    FROM pts WHERE pts.points > 0
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
    SELECT v_seller, run.account_id, 'earn', 1, run.points, run.balance_after, run.points,
           run.purchased_at + make_interval(days => pg.points_valid_days), 'invoice', run.id, run.purchased_at, 'امتیاز خرید',
           'earn:invoice:' || run.id
    FROM run ORDER BY run.purchased_at, run.id
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance + tot.points, lifetime_points = la.lifetime_points + tot.points
    FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_earned FROM upd;

  -- 2. reverse: an invoice that earned and is no longer a valid completed one (0090: one statement; per account in
  -- ledger order)
  -- the invoices already reversed, as one sorted set (a binary search per row). Checked with NOT EXISTS against the ledger
  -- instead, the planner, still sizing the ledger as it was before this run's points, scanned the whole ledger per row.
  v_reversed_ids := app.loyalty_reversed_invoices(v_seller);
  SELECT array_agg(DISTINCT t.loyalty_account_id) INTO v_ids
  FROM public.loyalty_transactions t
  WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice' AND t.remaining_points > 0
    AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
    AND NOT v_reversed_ids ? t.source_entity_id::text;
  WITH lots AS (
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.source_entity_id, t.seq
    FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice' AND t.remaining_points > 0
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
      AND NOT v_reversed_ids ? t.source_entity_id::text
    FOR UPDATE
  ), acc AS (
    SELECT la.id, la.points_balance FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.id = ANY (v_ids) FOR UPDATE
  ), run AS (
    SELECT lots.*, acc.points_balance - sum(lots.remaining_points) OVER (PARTITION BY lots.loyalty_account_id ORDER BY lots.seq) AS balance_after
    FROM lots JOIN acc ON acc.id = lots.loyalty_account_id
  ), spent AS (
    UPDATE public.loyalty_transactions t SET remaining_points = 0 FROM run WHERE t.id = run.id
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    SELECT v_seller, run.loyalty_account_id, 'reverse', -1, run.remaining_points, run.balance_after, 'invoice', run.source_entity_id,
           'برگشت امتیاز فاکتور مرجوعی یا لغوشده', 'reverse:invoice:' || run.source_entity_id
    FROM run ORDER BY run.seq
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance - tot.points FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_reversed FROM upd;

  -- 3. expire lots (0090: one statement; per account in ledger order)
  SELECT array_agg(DISTINCT t.loyalty_account_id) INTO v_ids FROM public.loyalty_transactions t
  WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day;
  WITH lots AS (
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.seq FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day
    FOR UPDATE
  ), acc AS (
    SELECT la.id, la.points_balance FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.id = ANY (v_ids) FOR UPDATE
  ), run AS (
    SELECT lots.*, acc.points_balance - sum(lots.remaining_points) OVER (PARTITION BY lots.loyalty_account_id ORDER BY lots.seq) AS balance_after
    FROM lots JOIN acc ON acc.id = lots.loyalty_account_id
  ), spent AS (
    UPDATE public.loyalty_transactions t SET remaining_points = 0 FROM run WHERE t.id = run.id
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    SELECT v_seller, run.loyalty_account_id, 'expire', -1, run.remaining_points, run.balance_after, 'system', run.id, 'انقضای امتیاز',
           'expire:' || run.id
    FROM run ORDER BY run.seq
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance - tot.points FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_expired FROM upd;

  v_reversed_ids := app.loyalty_reversed_invoices(v_seller);    -- 0090: as in step 2, with this run's reversals
  -- 4. tiers: points earned (and not reversed) on purchases inside the window
  FOR r IN
    WITH q AS (
      SELECT la.id, la.customer_id, la.tier, la.tier_expires_at,
             coalesce((SELECT sum(t.points) FROM public.loyalty_transactions t
                        WHERE t.seller_id = v_seller AND t.loyalty_account_id = la.id AND t.transaction_type = 'earn'
                          AND t.earned_at >= v_day - make_interval(days => pg.tier_window_days) AND t.earned_at < v_day
                          AND NOT v_reversed_ids ? t.source_entity_id::text), 0) AS qualifying
      FROM public.loyalty_accounts la WHERE la.seller_id = v_seller
    )
    SELECT q.*, nt.code AS new_tier, nt.name AS new_name, nt.min_points AS new_min, nt.benefits AS new_benefits,
           ct.min_points AS cur_min
    FROM q
    CROSS JOIN LATERAL (SELECT * FROM public.loyalty_tiers lt WHERE lt.seller_id = v_seller AND lt.min_points <= q.qualifying
                         ORDER BY lt.min_points DESC LIMIT 1) nt
    LEFT JOIN public.loyalty_tiers ct ON ct.seller_id = v_seller AND ct.code = q.tier
    WHERE q.tier IS DISTINCT FROM nt.code
  LOOP
    IF r.tier IS NULL OR r.new_min > r.cur_min THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      IF r.tier IS NOT NULL THEN
        v_up := v_up + 1;
        -- PDF §12 upgrade notice: a low-risk message through the normal campaign gates
        INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
          recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
        SELECT v_seller, r.customer_id, 'customer', 'loyalty_upgrade', 'ارتقای رده وفاداری',
               format('مشتری به رده %s رسید؛ اطلاع‌رسانی مزایای رده.', r.new_name), 'tier_upgrade',
               jsonb_build_object('tier', r.new_tier, 'tier_name', r.new_name, 'previous_tier', r.tier,
                                  'qualifying_points', r.qualifying, 'threshold', r.new_min, 'benefits', r.new_benefits,
                                  'window_days', pg.tier_window_days),
               1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'approved', now(), 'auto: low risk',
               format('loyalty_upgrade:%s:%s', r.customer_id, r.new_tier), now() + interval '7 days'
        FROM public.customers c WHERE c.seller_id = v_seller AND c.id = r.customer_id AND c.consent_sms AND NOT c.archived_for_marketing
        ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
      END IF;
    ELSIF r.tier_expires_at IS NULL OR r.tier_expires_at <= v_day THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      v_down := v_down + 1;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'earned', v_earned, 'reversed', v_reversed, 'expired', v_expired,
                            'upgraded', v_up, 'downgraded', v_down);
END
$function$;

REVOKE CREATE ON SCHEMA app FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.accrue_loyalty(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.loyalty_programs%ROWTYPE;
  v_day     timestamptz := app.day_start(p_as_of);
  v_store   text;
  a         public.loyalty_accounts%ROWTYPE;
  r         record;
  v_bal     integer;
  v_pts     integer;
  v_earned  integer := 0;  v_reversed integer := 0;  v_expired integer := 0;  v_up integer := 0;  v_down integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RETURN jsonb_build_object('enabled', false); END IF;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- 1. earn: valid completed invoices past the return hold, once each
  FOR r IN
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
    ORDER BY i.purchased_at, i.id
  LOOP
    a := app.loyalty_account_for_update(v_seller, r.customer_id);
    v_pts := floor(r.paid / pg.toman_per_point
                   * coalesce((SELECT (lt.benefits ->> 'points_multiplier')::numeric FROM public.loyalty_tiers lt
                                WHERE lt.seller_id = v_seller AND lt.code = a.tier), 1));
    CONTINUE WHEN v_pts <= 0;
    UPDATE public.loyalty_accounts SET points_balance = points_balance + v_pts, lifetime_points = lifetime_points + v_pts
     WHERE id = a.id RETURNING points_balance INTO v_bal;
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
    VALUES (v_seller, a.id, 'earn', 1, v_pts, v_bal, v_pts, r.purchased_at + make_interval(days => pg.points_valid_days),
            'invoice', r.id, r.purchased_at, 'امتیاز خرید', 'earn:invoice:' || r.id);
    v_earned := v_earned + 1;
  END LOOP;

  -- 2. reverse: an invoice that earned and is no longer a valid completed one
  FOR r IN
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.source_entity_id
    FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice'
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions x WHERE x.seller_id = v_seller AND x.idempotency_key = 'reverse:invoice:' || t.source_entity_id)
    FOR UPDATE
  LOOP
    IF r.remaining_points > 0 THEN
      PERFORM 1 FROM public.loyalty_accounts WHERE id = r.loyalty_account_id FOR UPDATE;
      UPDATE public.loyalty_accounts SET points_balance = points_balance - r.remaining_points WHERE id = r.loyalty_account_id RETURNING points_balance INTO v_bal;
      UPDATE public.loyalty_transactions SET remaining_points = 0 WHERE id = r.id;
      INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
        source_entity_type, source_entity_id, reason, idempotency_key)
      VALUES (v_seller, r.loyalty_account_id, 'reverse', -1, r.remaining_points, v_bal, 'invoice', r.source_entity_id,
              'برگشت امتیاز فاکتور مرجوعی یا لغوشده', 'reverse:invoice:' || r.source_entity_id);
      v_reversed := v_reversed + 1;
    END IF;
  END LOOP;

  -- 3. expire lots
  FOR r IN
    SELECT t.id, t.loyalty_account_id, t.remaining_points FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day
    ORDER BY t.seq FOR UPDATE
  LOOP
    PERFORM 1 FROM public.loyalty_accounts WHERE id = r.loyalty_account_id FOR UPDATE;
    UPDATE public.loyalty_accounts SET points_balance = points_balance - r.remaining_points WHERE id = r.loyalty_account_id RETURNING points_balance INTO v_bal;
    UPDATE public.loyalty_transactions SET remaining_points = 0 WHERE id = r.id;
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    VALUES (v_seller, r.loyalty_account_id, 'expire', -1, r.remaining_points, v_bal, 'system', r.id, 'انقضای امتیاز', 'expire:' || r.id);
    v_expired := v_expired + 1;
  END LOOP;

  -- 4. tiers: points earned (and not reversed) on purchases inside the window
  FOR r IN
    WITH q AS (
      SELECT la.id, la.customer_id, la.tier, la.tier_expires_at,
             coalesce((SELECT sum(t.points) FROM public.loyalty_transactions t
                        WHERE t.seller_id = v_seller AND t.loyalty_account_id = la.id AND t.transaction_type = 'earn'
                          AND t.earned_at >= v_day - make_interval(days => pg.tier_window_days) AND t.earned_at < v_day
                          AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions x WHERE x.seller_id = v_seller
                                           AND x.idempotency_key = 'reverse:invoice:' || t.source_entity_id)), 0) AS qualifying
      FROM public.loyalty_accounts la WHERE la.seller_id = v_seller
    )
    SELECT q.*, nt.code AS new_tier, nt.name AS new_name, nt.min_points AS new_min, nt.benefits AS new_benefits,
           ct.min_points AS cur_min
    FROM q
    CROSS JOIN LATERAL (SELECT * FROM public.loyalty_tiers lt WHERE lt.seller_id = v_seller AND lt.min_points <= q.qualifying
                         ORDER BY lt.min_points DESC LIMIT 1) nt
    LEFT JOIN public.loyalty_tiers ct ON ct.seller_id = v_seller AND ct.code = q.tier
    WHERE q.tier IS DISTINCT FROM nt.code
  LOOP
    IF r.tier IS NULL OR r.new_min > r.cur_min THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      IF r.tier IS NOT NULL THEN
        v_up := v_up + 1;
        -- PDF §12 upgrade notice: a low-risk message through the normal campaign gates
        INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
          recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
        SELECT v_seller, r.customer_id, 'customer', 'loyalty_upgrade', 'ارتقای رده وفاداری',
               format('مشتری به رده %s رسید؛ اطلاع‌رسانی مزایای رده.', r.new_name), 'tier_upgrade',
               jsonb_build_object('tier', r.new_tier, 'tier_name', r.new_name, 'previous_tier', r.tier,
                                  'qualifying_points', r.qualifying, 'threshold', r.new_min, 'benefits', r.new_benefits,
                                  'window_days', pg.tier_window_days),
               1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'approved', now(), 'auto: low risk',
               format('loyalty_upgrade:%s:%s', r.customer_id, r.new_tier), now() + interval '7 days'
        FROM public.customers c WHERE c.seller_id = v_seller AND c.id = r.customer_id AND c.consent_sms AND NOT c.archived_for_marketing
        ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
      END IF;
    ELSIF r.tier_expires_at IS NULL OR r.tier_expires_at <= v_day THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      v_down := v_down + 1;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'earned', v_earned, 'reversed', v_reversed, 'expired', v_expired,
                            'upgraded', v_up, 'downgraded', v_down);
END
$function$;
DROP FUNCTION IF EXISTS app.loyalty_reversed_invoices(uuid);
