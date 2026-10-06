-- =============================================================================
-- 20261005000024_wallet_credit_campaigns
-- Phase 2d (part 2): ladder step "wallet credit" is executed (PDF §12 "use a
-- wallet credit instead of a visible discount where it fits", §14, §15).
--
-- Pricing (GR-06), in generate_suggestions and again in submit_campaign_at:
--   credit = app.wallet_credit_tier(AOV, wallet_credit_pct_of_aov, wallet_credit_max)
--            (largest of 10k/20k/50k/100k/200k/500k toman not above pct x AOV;
--             at least 10k; never above the max)
--   p0 = min(1, W / IPI)  organic purchase probability in the window
--   p1 = min(1, p0 + uplift); uplift = app.incentive_uplift_evidence: lower 95%
--        bound over measured wallet campaigns, else the asserted value capped
--        by unproven_uplift_cap_pp (unproven_wallet_uplift_pp by default)
--   Δ  = p1·AOV·m − p1·credit − p0·AOV·m − message cost
--   Every buyer is assumed to spend the whole credit, organic buyers included.
--   Δ <= 0 -> "no action" (suggestion) / rejected (campaign).
-- Execution: owner-approved wallet suggestions are grouped by credit amount
--   into a campaign (incentive_type 'wallet_credit', 20% control, 7-day
--   window). The incentive trigger keeps the campaign pending until the owner
--   approves it too (GR-07: the owner sees the text and the total exposure).
--   The budget must cover message cost + treated customers x credit.
-- Dispatch: only treatment customers whose message was queued are credited,
--   once per (campaign, customer) (idempotency key campaign:<id>:<customer>),
--   valid incentive_valid_days. The control group never gets a credit.
-- Measurement: credit actually spent (debits minus refunds on the campaign's
--   lots) is subtracted from the incremental net profit; suggestion outcomes
--   record it as wallet_used.
-- Message: app.wallet_credit_message states the amount and the real validity
--   period of the credit (a true deadline, PDF §11), no other claims.
-- Down: refused while wallet campaigns exist, unless --allow-data-loss (then
--   those campaigns and their logs are deleted; wallet transactions stay).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.messaging_settings
  ADD COLUMN wallet_credit_pct_of_aov  numeric(5, 2)  NOT NULL DEFAULT 5 CHECK (wallet_credit_pct_of_aov BETWEEN 0 AND 30),
  ADD COLUMN wallet_credit_max         numeric(14, 2) NOT NULL DEFAULT 200000 CHECK (wallet_credit_max > 0),
  ADD COLUMN wallet_credit_valid_days  smallint       NOT NULL DEFAULT 14 CHECK (wallet_credit_valid_days BETWEEN 7 AND 90),
  ADD COLUMN unproven_wallet_uplift_pp numeric(5, 2)  NOT NULL DEFAULT 5 CHECK (unproven_wallet_uplift_pp BETWEEN 0 AND 100);
GRANT UPDATE (wallet_credit_pct_of_aov, wallet_credit_max, wallet_credit_valid_days, unproven_wallet_uplift_pp)
  ON public.messaging_settings TO authenticated;
-- every setting that changes a decision is audited (unproven_message_uplift_pp was missing too)
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp');

ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_incentive_type_check;
ALTER TABLE public.campaigns
  ADD CONSTRAINT campaigns_incentive_type_check CHECK (incentive_type IN ('none', 'discount', 'gift', 'wallet_credit')),
  ADD COLUMN incentive_wallet_amount numeric(14, 2) CHECK (incentive_wallet_amount > 0),
  ADD COLUMN incentive_valid_days    smallint CHECK (incentive_valid_days BETWEEN 1 AND 90),
  ADD CONSTRAINT campaigns_wallet_incentive CHECK (
    (incentive_type = 'wallet_credit') = (incentive_wallet_amount IS NOT NULL AND incentive_valid_days IS NOT NULL)
    AND (incentive_type = 'wallet_credit' OR (incentive_wallet_amount IS NULL AND incentive_valid_days IS NULL)));
GRANT SELECT (incentive_wallet_amount, incentive_valid_days), INSERT (incentive_wallet_amount, incentive_valid_days) ON public.campaigns TO authenticated;
GRANT SELECT (incentive_wallet_amount, incentive_valid_days), INSERT (incentive_wallet_amount, incentive_valid_days),
  UPDATE (incentive_wallet_amount, incentive_valid_days) ON public.campaigns TO app_definer;

/** ۱۲۳٬۴۵۶ */
CREATE FUNCTION app.fa_number(p numeric)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT translate(to_char(round(p), 'FM999,999,999,999'), '0123456789,', '۰۱۲۳۴۵۶۷۸۹٬')
$$;

CREATE FUNCTION app.wallet_credit_tier(p_aov numeric, p_pct numeric, p_max numeric)
RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT least(p_max, coalesce((SELECT max(t) FROM unnest(ARRAY[10000, 20000, 50000, 100000, 200000, 500000]::numeric[]) t
                                 WHERE t <= coalesce(p_aov, 0) * p_pct / 100), 10000))
$$;

CREATE FUNCTION app.wallet_credit_message(p_store text, p_amount numeric, p_days integer)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT format('سلام، %s اعتبار %s تومانی در کیف پول شما شارژ کرد که %s روز برای خرید بعدی قابل استفاده است. خوشحال می‌شویم دوباره ببینیمتان.',
                p_store, app.fa_number(p_amount), app.fa_number(p_days))
$$;

/**
 * Uplift evidence of an incentive type (generalises app.discount_uplift_evidence):
 * used = min(asserted, max(0, Δ − 1.96·SE)) over this seller's measured campaigns
 * of that incentive; with none, min(asserted, cap) and the campaign needs approval.
 */
CREATE FUNCTION app.incentive_uplift_evidence(p_seller uuid, p_campaign_id uuid, p_incentive text, p_asserted_pp numeric, p_cap_pp numeric)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH hist AS (
    SELECT c.id, o.outcome,
           (o.evidence -> 'treatment' ->> 'customers')::numeric  AS n_t,
           (o.evidence -> 'treatment' ->> 'converters')::numeric AS x_t,
           (o.evidence -> 'control' ->> 'customers')::numeric    AS n_c,
           (o.evidence -> 'control' ->> 'converters')::numeric   AS x_c
    FROM public.action_outcome_logs o
    JOIN public.campaigns c ON c.seller_id = o.seller_id AND c.id = o.action_id
    WHERE o.seller_id = p_seller AND o.action_type = 'campaign'
      AND o.outcome IN ('positive', 'not_positive')
      AND c.incentive_type = p_incentive AND c.id IS DISTINCT FROM p_campaign_id
  ), pooled AS (
    SELECT count(*) AS k, sum(n_t) AS n_t, sum(x_t) AS x_t, sum(n_c) AS n_c, sum(x_c) AS x_c,
           jsonb_agg(jsonb_build_object('campaign_id', id, 'outcome', outcome,
                                        'treatment', jsonb_build_object('customers', n_t, 'converters', x_t),
                                        'control', jsonb_build_object('customers', n_c, 'converters', x_c))
                     ORDER BY id) AS campaigns
    FROM hist WHERE n_t > 0 AND n_c > 0
  ), est AS (
    SELECT *, x_t / n_t AS p_t, x_c / n_c AS p_c,
           sqrt((x_t / n_t) * (1 - x_t / n_t) / n_t + (x_c / n_c) * (1 - x_c / n_c) / n_c) AS se
    FROM pooled
  )
  SELECT CASE WHEN e.k > 0 THEN jsonb_build_object(
           'source', 'measured', 'incentive', p_incentive,
           'asserted_uplift_pp', p_asserted_pp,
           'measured_campaigns', e.k,
           'treatment', jsonb_build_object('customers', e.n_t, 'converters', e.x_t, 'conversion_rate', round(e.p_t, 4)),
           'control', jsonb_build_object('customers', e.n_c, 'converters', e.x_c, 'conversion_rate', round(e.p_c, 4)),
           'measured_uplift_pp', round((e.p_t - e.p_c) * 100, 2),
           'lower95_uplift_pp', round(greatest(0, (e.p_t - e.p_c - 1.96 * e.se) * 100), 2),
           'used_uplift_pp', least(p_asserted_pp, round(greatest(0, (e.p_t - e.p_c - 1.96 * e.se) * 100), 2)),
           'campaigns', e.campaigns,
           'rule', 'used = min(asserted, max(0, Δ − 1.96·SE)) over measured campaigns of this incentive')
         ELSE jsonb_build_object(
           'source', 'asserted_unproven', 'incentive', p_incentive,
           'asserted_uplift_pp', p_asserted_pp,
           'cap_pp', p_cap_pp,
           'measured_campaigns', 0,
           'used_uplift_pp', least(p_asserted_pp, p_cap_pp),
           'rule', 'no measured campaign of this incentive yet: used = min(asserted, cap); owner approval required (unproven_uplift)')
         END
  FROM est e
$$;

/** Wallet credit of a campaign actually spent (debits minus refunds), optionally for one customer. */
CREATE FUNCTION app.wallet_used_from_campaign(p_seller uuid, p_campaign_id uuid, p_customer uuid)
RETURNS numeric
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT coalesce(sum(CASE WHEN t.transaction_type = 'debit' THEN al.amount
                           WHEN t.transaction_type = 'reversal' AND t.direction = 1 THEN -al.amount ELSE 0 END), 0)
  FROM public.wallet_transactions lot
  JOIN public.wallet_allocations al ON al.seller_id = lot.seller_id AND al.credit_transaction_id = lot.id
  JOIN public.wallet_transactions t ON t.seller_id = al.seller_id AND t.id = al.transaction_id
  WHERE lot.seller_id = p_seller AND lot.transaction_type = 'credit'
    AND lot.source_entity_type = 'campaign' AND lot.source_entity_id = p_campaign_id
    AND (p_customer IS NULL OR lot.wallet_account_id = (SELECT a.id FROM public.wallet_accounts a
                                                          WHERE a.seller_id = p_seller AND a.customer_id = p_customer))
$$;

REVOKE ALL ON FUNCTION app.incentive_uplift_evidence(uuid, uuid, text, numeric, numeric),
  app.wallet_used_from_campaign(uuid, uuid, uuid) FROM PUBLIC;
GRANT CREATE ON SCHEMA app TO app_definer;
ALTER FUNCTION app.incentive_uplift_evidence(uuid, uuid, text, numeric, numeric) OWNER TO app_definer;
ALTER FUNCTION app.wallet_used_from_campaign(uuid, uuid, uuid) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA app FROM app_definer;

CREATE OR REPLACE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_upl      jsonb;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
  v_claims   text[];
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'draft' THEN
    RETURN jsonb_build_object('accepted', false, 'reason', 'not_draft', 'status', c.status);
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.daily_message_cap := 3; s.cost_per_message_sms := 100; s.cost_per_message_email := 20;
    s.cost_per_message_push := 0; s.high_risk_threshold := 70; s.max_discount_pct := 30;
    s.large_discount_pct := 15; s.bulk_audience_threshold := 100; s.min_group_size := 10;
    s.unproven_uplift_cap_pp := 10;
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
  v_claims := app.message_claims(c.message);
  IF v_reason IS NULL AND c.incentive_discount_pct > s.max_discount_pct THEN
    v_reason := 'discount_above_max';
  END IF;
  IF v_reason IS NOT NULL THEN
    UPDATE public.campaigns SET decision_note = v_reason WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', v_reason);
  END IF;

  -- Audience snapshot (rebuilt on every submit while in draft; groups are a pure
  -- function of campaign and customer, so they never change between rebuilds).
  DELETE FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN LATERAL (
    SELECT CASE
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- frequency protection across campaigns (exclusion_rules.recently_messaged_days)
      WHEN (c.exclusion_rules ->> 'recently_messaged_days') IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.campaign_logs l
         WHERE l.seller_id = v_seller AND l.customer_id = r.customer_id AND l.campaign_id <> c.id
           AND l.status NOT IN ('suppressed', 'failed')
           AND l.queued_at > app.day_start(p_as_of) - make_interval(days => (c.exclusion_rules ->> 'recently_messaged_days')::integer))
        THEN 'recently_messaged'
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    -- inclusion (PDF §13): segments (empty = any), explicit customers, recency range, minimum orders, cities
    AND (jsonb_array_length(c.audience -> 'segments') = 0
         OR r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments')))
    AND (c.inclusion_rules -> 'customer_ids' IS NULL
         OR r.customer_id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids')))
    AND (c.inclusion_rules ->> 'min_recency_days' IS NULL OR r.recency_days >= (c.inclusion_rules ->> 'min_recency_days')::integer)
    AND (c.inclusion_rules ->> 'max_recency_days' IS NULL OR r.recency_days <= (c.inclusion_rules ->> 'max_recency_days')::integer)
    AND (c.inclusion_rules ->> 'min_orders' IS NULL OR r.lifetime_orders >= (c.inclusion_rules ->> 'min_orders')::integer)
    AND (c.inclusion_rules -> 'cities' IS NULL OR cu.city IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'cities')))
    -- exclusion: segments and explicit customers
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))))
    AND NOT (r.customer_id::text IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'customer_ids', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- Budget: the expected message cost (plus, for a wallet credit, the most that can be
  -- credited: every treated customer) must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost + v_t * coalesce(c.incentive_wallet_amount, 0) > c.budget THEN   -- amount is NULL unless a wallet credit
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget,
      'wallet_exposure', CASE WHEN c.incentive_type = 'wallet_credit' THEN v_t * c.incentive_wallet_amount END);
  END IF;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- The uplift is not taken on trust (review M-04): app.discount_uplift_evidence
  -- returns the uplift this seller's own measured discount campaigns support
  -- (lower 95% bound), or, with no history, the asserted value capped by
  -- unproven_uplift_cap_pp. The asserted value can only lower it.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT least(1, c.attribution_window_days / nullif(r.ipi_days, 0)) AS p0,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- GR-06 for a wallet credit (migration 0024). Same evidence rule as a discount
  -- (app.incentive_uplift_evidence over measured wallet campaigns, else the
  -- asserted value capped). Every buyer in the window is assumed to spend the
  -- whole credit, organic buyers included:
  --   Δ_i = p1·AOV·m − p1·credit − p0·AOV·m
  IF c.incentive_type = 'wallet_credit' THEN
    v_upl := app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT least(1, c.attribution_window_days / nullif(r.ipi_days, 0)) AS p0,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'wallet_credit', c.incentive_wallet_amount,
             'valid_days', c.incentive_valid_days,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_credit_spent', round(sum(p1 * c.incentive_wallet_amount), 0),
             'expected_profit_with_offer', round(sum(p1 * aov * margin), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·m − p1·credit − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * margin) - sum(p1 * c.incentive_wallet_amount) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- Risk (kit formula) + hard triggers (CLAUDE.md GR-07)
  v_risk := round(
      0.35 * least(c.incentive_discount_pct / nullif(s.max_discount_pct, 0), 1) * 100
    + 0.35 * least(v_t::numeric / s.bulk_audience_threshold, 1) * 100
    + 0.30 * CASE WHEN c.is_sensitive THEN 100 ELSE 0 END, 1);
  IF v_risk >= s.high_risk_threshold THEN v_triggers := array_append(v_triggers, 'risk_score'); END IF;
  IF c.incentive_type <> 'none' THEN v_triggers := array_append(v_triggers, 'incentive'); END IF;
  IF v_upl ->> 'source' = 'asserted_unproven' THEN v_triggers := array_append(v_triggers, 'unproven_uplift'); END IF;
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
  -- A deadline backed by a real calendar event still needs a human to confirm it (GR-05/GR-07).
  IF 'deadline' = ANY (v_claims) THEN v_triggers := array_append(v_triggers, 'deadline_claim'); END IF;
  v_needs := cardinality(v_triggers) > 0;

  v_result := jsonb_build_object(
    'risk_score', v_risk,
    'approval_triggers', to_jsonb(v_triggers),
    'audience', jsonb_build_object('treatment', v_t, 'control', v_c, 'excluded', v_x),
    'expected_message_cost', v_cost,
    'thresholds', jsonb_build_object('high_risk', s.high_risk_threshold, 'large_discount_pct', s.large_discount_pct,
                                     'bulk_audience', s.bulk_audience_threshold, 'max_discount_pct', s.max_discount_pct,
                                     'min_group_size', s.min_group_size),
    'measurable', v_t >= s.min_group_size AND v_c >= s.min_group_size,
    'incentive_estimate', v_est,
    'as_of', p_as_of);

  UPDATE public.campaigns
     SET risk = v_result, requires_approval = v_needs, audience_as_of = p_as_of,
         submitted_at = now(), decision_note = NULL, approved_by = NULL, approved_at = NULL,
         status = CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END
   WHERE id = c.id;

  RETURN jsonb_build_object('accepted', true,
                            'status', CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END) || v_result;
END
$function$;

CREATE OR REPLACE FUNCTION app.dispatch_campaign_at(p_campaign_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_new    integer;
  v_credited integer := 0;
  wc       record;   -- not 't': the queue query above aliases targets as t
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status IN ('completed', 'measured') THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'campaign_finished', 'status', c.status);
  END IF;
  IF c.status NOT IN ('approved', 'running') THEN
    RAISE EXCEPTION 'campaign cannot be dispatched in status % (needs approval first)', c.status USING ERRCODE = '55000';
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'kill_switch');
  END IF;

  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'quiet_hours', 'local_time', v_local);
  END IF;

  WITH targets AS (
    SELECT a.customer_id,
           CASE
             WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'consent_withdrawn'
             WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
             WHEN (SELECT count(*) FROM public.campaign_logs l
                    WHERE l.seller_id = v_seller AND l.customer_id = a.customer_id
                      AND l.status NOT IN ('suppressed', 'failed')
                      AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap
               THEN 'daily_cap'
           END AS suppress
    FROM public.campaign_assignments a
    JOIN public.customers cu ON cu.seller_id = a.seller_id AND cu.id = a.customer_id
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment'
  )
  INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, suppression_reason, queued_at, idempotency_key)
  SELECT v_seller, c.id, t.customer_id,
         CASE WHEN t.suppress IS NULL THEN 'queued' ELSE 'suppressed' END,
         t.suppress, p_now,
         'campaign:' || c.id || ':' || t.customer_id || ':initial'
  FROM targets t
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS v_new = ROW_COUNT;

  -- wallet credit (migration 0024): only the treatment group, only customers whose message
  -- was queued, once per (campaign, customer); the credit lasts incentive_valid_days
  IF c.incentive_type = 'wallet_credit' THEN
    FOR wc IN SELECT l.customer_id FROM public.campaign_logs l
              WHERE l.seller_id = v_seller AND l.campaign_id = c.id AND l.status <> 'suppressed'
                AND NOT EXISTS (SELECT 1 FROM public.wallet_transactions w
                                 WHERE w.seller_id = v_seller AND w.idempotency_key = 'campaign:' || c.id || ':' || l.customer_id) LOOP
      PERFORM app.wallet_credit_at(v_seller, wc.customer_id, c.incentive_wallet_amount, 'کمپین: ' || c.name, 'campaign', c.id,
                                   p_now + make_interval(days => c.incentive_valid_days),
                                   'campaign:' || c.id || ':' || wc.customer_id, p_now);
      v_credited := v_credited + 1;
    END LOOP;
  END IF;

  IF c.status = 'approved' THEN
    UPDATE public.campaigns SET status = 'running', starts_at = coalesce(starts_at, p_now) WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('dispatched', true, 'new_logs', v_new, 'wallet_credited', v_credited) || (
    SELECT jsonb_build_object(
             'queued', count(*) FILTER (WHERE status = 'queued'),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;

CREATE OR REPLACE FUNCTION app.measure_campaign_at(p_campaign_id uuid, p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := app.day_start(p_as_of);
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_wallet   numeric := 0;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF c.incentive_type = 'wallet_credit' THEN
    v_wallet := app.wallet_used_from_campaign(v_seller, c.id, NULL);
  END IF;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost - v_wallet;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'wallet_cost', v_wallet,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  priced AS (                  -- ladder step 2 (wallet credit): the credit is a cost; organic buyers spend it too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p1,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             coalesce(least(1, 7 / nullif(v.ipi_days, 0)), 0) AS p0,
             least(1, coalesce(least(1, 7 / nullif(v.ipi_days, 0)), 0) + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 'تخفیف هدفمند؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.'])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH rules AS (
    SELECT ar.* FROM public.product_affinity_rules ar
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           max((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell')
    GROUP BY 1, 2, 3, 4, 5, 6
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, CASE WHEN g.inc = 'wallet_credit' THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND (recommended_incentive = 'discount'
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive);
END
$function$;

CREATE OR REPLACE FUNCTION public.record_suggestion_outcomes(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of);
  c        record;
  v_rows   integer;  v_measured integer := 0;
BEGIN
  WITH due AS (
    SELECT s.*, cp.starts_at AS w_from, cp.starts_at + make_interval(days => cp.attribution_window_days) AS w_to,
           s.result_metadata_json ->> 'group' AS grp
    FROM public.smart_suggestions s
    JOIN public.campaigns cp ON cp.seller_id = s.seller_id AND cp.id = s.campaign_id
    WHERE s.seller_id = v_seller AND s.status = 'executed' AND s.result_type IS NULL
      AND cp.starts_at + make_interval(days => cp.attribution_window_days) <= v_cut
  ),
  obs AS (
    SELECT d.id, d.grp, d.w_from, d.w_to, d.customer_id, d.product_id, d.suggestion_type, d.recommended_incentive,
           d.expected_net_profit, d.ladder_step, d.reason_metadata_json -> 'uplift' AS uplift,
           (SELECT count(*) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS orders,
           (SELECT coalesce(sum(i.total_amount), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS revenue,
           (SELECT coalesce(sum(i.net_profit), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS net_profit,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'returned' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS returned,
           EXISTS (SELECT 1 FROM public.consent_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND NOT app.channel_consent(e.consent_sms, e.consent_email, d.recommended_channel) AND e.created_at >= d.w_from AND e.created_at < d.w_to) AS unsubscribed,
           EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND e.event_type = 'complained' AND e.occurred_at >= d.w_from AND e.occurred_at < d.w_to) AS complained,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
              WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id AND i.status = 'completed'
                AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to AND it.product_id = d.product_id) AS bought_suggested
    FROM due d
  ),
  res AS (
    SELECT o.*,
      CASE WHEN o.grp = 'control' THEN 'held_out_control' WHEN o.orders > 0 THEN 'purchase' ELSE 'no_purchase' END AS rtype,
      CASE WHEN o.grp = 'control' THEN 'held_out' WHEN o.orders > 0 THEN 'positive' ELSE 'not_positive' END AS outcome,
      CASE
        WHEN o.grp = 'control' THEN 'none'
        WHEN o.unsubscribed OR o.complained THEN 'stop_messaging'
        WHEN o.orders > 0 THEN 'continue_lifecycle'
        WHEN o.suggestion_type IN ('winback', 'reactivation') AND coalesce(o.ladder_step, 0) < 3
          THEN 'escalate:' || (ARRAY['feedback_request', 'wallet_credit', 'targeted_discount'])[coalesce(o.ladder_step, 0) + 1]
        WHEN o.suggestion_type IN ('winback', 'reactivation') THEN 'stop_messaging'
        ELSE 'review' END AS next_action
    FROM obs o
  ),
  upd AS (
    UPDATE public.smart_suggestions s
       SET result_type = r.rtype,
           result_metadata_json = coalesce(s.result_metadata_json, '{}'::jsonb) || jsonb_build_object(
             'window', jsonb_build_object('from', r.w_from, 'to', r.w_to), 'orders', r.orders, 'revenue', r.revenue,
             'net_profit', r.net_profit, 'bought_suggested_product', r.bought_suggested, 'next_action', r.next_action)
      FROM res r
     WHERE s.seller_id = v_seller AND s.id = r.id
    RETURNING s.id
  )
  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence,
    suggestion_id, customer_id, incentive_type, expected_outcome, observation_window_start, observation_window_end,
    actual_purchase, actual_revenue, actual_net_profit, wallet_used, complaint_flag, unsubscribe_flag, return_flag,
    outcome_status, next_action)
  SELECT v_seller, r.id, 'suggestion', r.outcome, now(),
         jsonb_build_object('group', r.grp, 'orders', r.orders, 'bought_suggested_product', r.bought_suggested,
                            'method', 'purchase of a valid completed invoice inside the attribution window'),
         r.id, r.customer_id, r.recommended_incentive,
         jsonb_build_object('expected_net_profit', r.expected_net_profit, 'uplift', r.uplift),
         r.w_from, r.w_to, r.orders > 0, r.revenue, r.net_profit,
         app.wallet_used_from_campaign(v_seller, (SELECT s3.campaign_id FROM public.smart_suggestions s3 WHERE s3.id = r.id), r.customer_id),
         r.complained, r.unsubscribed, r.returned,
         r.rtype, r.next_action
  FROM res r
  ON CONFLICT (seller_id, action_type, action_id) DO NOTHING;
  GET DIAGNOSTICS v_rows = ROW_COUNT;

  -- measure the suggestion campaigns themselves: the measured uplift feeds the next suggestions
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND inclusion_rules ->> 'source' = 'smart_suggestions' AND status IN ('running', 'completed')
              AND starts_at + make_interval(days => attribution_window_days) <= v_cut LOOP
    PERFORM app.measure_campaign_at(c.id, p_as_of);
    v_measured := v_measured + 1;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'outcomes_recorded', v_rows, 'campaigns_measured', v_measured);
END
$function$;


-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.campaigns WHERE incentive_type = 'wallet_credit')
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0024: wallet-credit campaigns exist (use --allow-data-loss after exporting; they are deleted, wallet transactions stay)';
  END IF;
END $$;

-- only with --allow-data-loss: the wallet campaigns go (their suggestions lose the link)
UPDATE public.smart_suggestions SET campaign_id = NULL
 WHERE campaign_id IN (SELECT id FROM public.campaigns WHERE incentive_type = 'wallet_credit');
DELETE FROM public.action_outcome_logs WHERE action_type = 'campaign'
   AND action_id IN (SELECT id FROM public.campaigns WHERE incentive_type = 'wallet_credit');
DELETE FROM public.campaign_logs WHERE campaign_id IN (SELECT id FROM public.campaigns WHERE incentive_type = 'wallet_credit');
DELETE FROM public.campaign_assignments WHERE campaign_id IN (SELECT id FROM public.campaigns WHERE incentive_type = 'wallet_credit');
DELETE FROM public.campaigns WHERE incentive_type = 'wallet_credit';

CREATE OR REPLACE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_upl      jsonb;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
  v_claims   text[];
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'draft' THEN
    RETURN jsonb_build_object('accepted', false, 'reason', 'not_draft', 'status', c.status);
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.daily_message_cap := 3; s.cost_per_message_sms := 100; s.cost_per_message_email := 20;
    s.cost_per_message_push := 0; s.high_risk_threshold := 70; s.max_discount_pct := 30;
    s.large_discount_pct := 15; s.bulk_audience_threshold := 100; s.min_group_size := 10;
    s.unproven_uplift_cap_pp := 10;
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
  v_claims := app.message_claims(c.message);
  IF v_reason IS NULL AND c.incentive_discount_pct > s.max_discount_pct THEN
    v_reason := 'discount_above_max';
  END IF;
  IF v_reason IS NOT NULL THEN
    UPDATE public.campaigns SET decision_note = v_reason WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', v_reason);
  END IF;

  -- Audience snapshot (rebuilt on every submit while in draft; groups are a pure
  -- function of campaign and customer, so they never change between rebuilds).
  DELETE FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN LATERAL (
    SELECT CASE
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- frequency protection across campaigns (exclusion_rules.recently_messaged_days)
      WHEN (c.exclusion_rules ->> 'recently_messaged_days') IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.campaign_logs l
         WHERE l.seller_id = v_seller AND l.customer_id = r.customer_id AND l.campaign_id <> c.id
           AND l.status NOT IN ('suppressed', 'failed')
           AND l.queued_at > app.day_start(p_as_of) - make_interval(days => (c.exclusion_rules ->> 'recently_messaged_days')::integer))
        THEN 'recently_messaged'
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    -- inclusion (PDF §13): segments (empty = any), explicit customers, recency range, minimum orders, cities
    AND (jsonb_array_length(c.audience -> 'segments') = 0
         OR r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments')))
    AND (c.inclusion_rules -> 'customer_ids' IS NULL
         OR r.customer_id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids')))
    AND (c.inclusion_rules ->> 'min_recency_days' IS NULL OR r.recency_days >= (c.inclusion_rules ->> 'min_recency_days')::integer)
    AND (c.inclusion_rules ->> 'max_recency_days' IS NULL OR r.recency_days <= (c.inclusion_rules ->> 'max_recency_days')::integer)
    AND (c.inclusion_rules ->> 'min_orders' IS NULL OR r.lifetime_orders >= (c.inclusion_rules ->> 'min_orders')::integer)
    AND (c.inclusion_rules -> 'cities' IS NULL OR cu.city IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'cities')))
    -- exclusion: segments and explicit customers
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))))
    AND NOT (r.customer_id::text IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'customer_ids', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- Budget: the expected message cost must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost > c.budget THEN
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget);
  END IF;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- The uplift is not taken on trust (review M-04): app.discount_uplift_evidence
  -- returns the uplift this seller's own measured discount campaigns support
  -- (lower 95% bound), or, with no history, the asserted value capped by
  -- unproven_uplift_cap_pp. The asserted value can only lower it.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT least(1, c.attribution_window_days / nullif(r.ipi_days, 0)) AS p0,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- Risk (kit formula) + hard triggers (CLAUDE.md GR-07)
  v_risk := round(
      0.35 * least(c.incentive_discount_pct / nullif(s.max_discount_pct, 0), 1) * 100
    + 0.35 * least(v_t::numeric / s.bulk_audience_threshold, 1) * 100
    + 0.30 * CASE WHEN c.is_sensitive THEN 100 ELSE 0 END, 1);
  IF v_risk >= s.high_risk_threshold THEN v_triggers := array_append(v_triggers, 'risk_score'); END IF;
  IF c.incentive_type <> 'none' THEN v_triggers := array_append(v_triggers, 'incentive'); END IF;
  IF v_upl ->> 'source' = 'asserted_unproven' THEN v_triggers := array_append(v_triggers, 'unproven_uplift'); END IF;
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
  -- A deadline backed by a real calendar event still needs a human to confirm it (GR-05/GR-07).
  IF 'deadline' = ANY (v_claims) THEN v_triggers := array_append(v_triggers, 'deadline_claim'); END IF;
  v_needs := cardinality(v_triggers) > 0;

  v_result := jsonb_build_object(
    'risk_score', v_risk,
    'approval_triggers', to_jsonb(v_triggers),
    'audience', jsonb_build_object('treatment', v_t, 'control', v_c, 'excluded', v_x),
    'expected_message_cost', v_cost,
    'thresholds', jsonb_build_object('high_risk', s.high_risk_threshold, 'large_discount_pct', s.large_discount_pct,
                                     'bulk_audience', s.bulk_audience_threshold, 'max_discount_pct', s.max_discount_pct,
                                     'min_group_size', s.min_group_size),
    'measurable', v_t >= s.min_group_size AND v_c >= s.min_group_size,
    'incentive_estimate', v_est,
    'as_of', p_as_of);

  UPDATE public.campaigns
     SET risk = v_result, requires_approval = v_needs, audience_as_of = p_as_of,
         submitted_at = now(), decision_note = NULL, approved_by = NULL, approved_at = NULL,
         status = CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END
   WHERE id = c.id;

  RETURN jsonb_build_object('accepted', true,
                            'status', CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END) || v_result;
END
$function$;

CREATE OR REPLACE FUNCTION app.dispatch_campaign_at(p_campaign_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_new    integer;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status IN ('completed', 'measured') THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'campaign_finished', 'status', c.status);
  END IF;
  IF c.status NOT IN ('approved', 'running') THEN
    RAISE EXCEPTION 'campaign cannot be dispatched in status % (needs approval first)', c.status USING ERRCODE = '55000';
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'kill_switch');
  END IF;

  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'quiet_hours', 'local_time', v_local);
  END IF;

  WITH targets AS (
    SELECT a.customer_id,
           CASE
             WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'consent_withdrawn'
             WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
             WHEN (SELECT count(*) FROM public.campaign_logs l
                    WHERE l.seller_id = v_seller AND l.customer_id = a.customer_id
                      AND l.status NOT IN ('suppressed', 'failed')
                      AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap
               THEN 'daily_cap'
           END AS suppress
    FROM public.campaign_assignments a
    JOIN public.customers cu ON cu.seller_id = a.seller_id AND cu.id = a.customer_id
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment'
  )
  INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, suppression_reason, queued_at, idempotency_key)
  SELECT v_seller, c.id, t.customer_id,
         CASE WHEN t.suppress IS NULL THEN 'queued' ELSE 'suppressed' END,
         t.suppress, p_now,
         'campaign:' || c.id || ':' || t.customer_id || ':initial'
  FROM targets t
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS v_new = ROW_COUNT;

  IF c.status = 'approved' THEN
    UPDATE public.campaigns SET status = 'running', starts_at = coalesce(starts_at, p_now) WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('dispatched', true, 'new_logs', v_new) || (
    SELECT jsonb_build_object(
             'queued', count(*) FILTER (WHERE status = 'queued'),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;

CREATE OR REPLACE FUNCTION app.measure_campaign_at(p_campaign_id uuid, p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := app.day_start(p_as_of);
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM valued v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 'شارژ کیف پول کوچک به‌جای تخفیف (نیاز به تأیید).', 'تخفیف هدفمند؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.'])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE v_cost END, coalesce(sh.e_np, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH rules AS (
    SELECT ar.* FROM public.product_affinity_rules ar
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           coalesce(s.ladder_step, 0) AS step,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.recommended_incentive = 'none' AND s.expires_at > p_now
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell')
    GROUP BY 1, 2, 3
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' ELSE 'فروش مکمل' END, p_as_of),
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)),
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      'none', 'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved' AND recommended_incentive IN ('wallet_credit', 'discount');

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive);
END
$function$;

CREATE OR REPLACE FUNCTION public.record_suggestion_outcomes(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of);
  c        record;
  v_rows   integer;  v_measured integer := 0;
BEGIN
  WITH due AS (
    SELECT s.*, cp.starts_at AS w_from, cp.starts_at + make_interval(days => cp.attribution_window_days) AS w_to,
           s.result_metadata_json ->> 'group' AS grp
    FROM public.smart_suggestions s
    JOIN public.campaigns cp ON cp.seller_id = s.seller_id AND cp.id = s.campaign_id
    WHERE s.seller_id = v_seller AND s.status = 'executed' AND s.result_type IS NULL
      AND cp.starts_at + make_interval(days => cp.attribution_window_days) <= v_cut
  ),
  obs AS (
    SELECT d.id, d.grp, d.w_from, d.w_to, d.customer_id, d.product_id, d.suggestion_type, d.recommended_incentive,
           d.expected_net_profit, d.ladder_step, d.reason_metadata_json -> 'uplift' AS uplift,
           (SELECT count(*) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS orders,
           (SELECT coalesce(sum(i.total_amount), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS revenue,
           (SELECT coalesce(sum(i.net_profit), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS net_profit,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'returned' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS returned,
           EXISTS (SELECT 1 FROM public.consent_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND NOT app.channel_consent(e.consent_sms, e.consent_email, d.recommended_channel) AND e.created_at >= d.w_from AND e.created_at < d.w_to) AS unsubscribed,
           EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND e.event_type = 'complained' AND e.occurred_at >= d.w_from AND e.occurred_at < d.w_to) AS complained,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
              WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id AND i.status = 'completed'
                AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to AND it.product_id = d.product_id) AS bought_suggested
    FROM due d
  ),
  res AS (
    SELECT o.*,
      CASE WHEN o.grp = 'control' THEN 'held_out_control' WHEN o.orders > 0 THEN 'purchase' ELSE 'no_purchase' END AS rtype,
      CASE WHEN o.grp = 'control' THEN 'held_out' WHEN o.orders > 0 THEN 'positive' ELSE 'not_positive' END AS outcome,
      CASE
        WHEN o.grp = 'control' THEN 'none'
        WHEN o.unsubscribed OR o.complained THEN 'stop_messaging'
        WHEN o.orders > 0 THEN 'continue_lifecycle'
        WHEN o.suggestion_type IN ('winback', 'reactivation') AND coalesce(o.ladder_step, 0) < 3
          THEN 'escalate:' || (ARRAY['feedback_request', 'wallet_credit', 'targeted_discount'])[coalesce(o.ladder_step, 0) + 1]
        WHEN o.suggestion_type IN ('winback', 'reactivation') THEN 'stop_messaging'
        ELSE 'review' END AS next_action
    FROM obs o
  ),
  upd AS (
    UPDATE public.smart_suggestions s
       SET result_type = r.rtype,
           result_metadata_json = coalesce(s.result_metadata_json, '{}'::jsonb) || jsonb_build_object(
             'window', jsonb_build_object('from', r.w_from, 'to', r.w_to), 'orders', r.orders, 'revenue', r.revenue,
             'net_profit', r.net_profit, 'bought_suggested_product', r.bought_suggested, 'next_action', r.next_action)
      FROM res r
     WHERE s.seller_id = v_seller AND s.id = r.id
    RETURNING s.id
  )
  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence,
    suggestion_id, customer_id, incentive_type, expected_outcome, observation_window_start, observation_window_end,
    actual_purchase, actual_revenue, actual_net_profit, wallet_used, complaint_flag, unsubscribe_flag, return_flag,
    outcome_status, next_action)
  SELECT v_seller, r.id, 'suggestion', r.outcome, now(),
         jsonb_build_object('group', r.grp, 'orders', r.orders, 'bought_suggested_product', r.bought_suggested,
                            'method', 'purchase of a valid completed invoice inside the attribution window'),
         r.id, r.customer_id, r.recommended_incentive,
         jsonb_build_object('expected_net_profit', r.expected_net_profit, 'uplift', r.uplift),
         r.w_from, r.w_to, r.orders > 0, r.revenue, r.net_profit, 0, r.complained, r.unsubscribed, r.returned,
         r.rtype, r.next_action
  FROM res r
  ON CONFLICT (seller_id, action_type, action_id) DO NOTHING;
  GET DIAGNOSTICS v_rows = ROW_COUNT;

  -- measure the suggestion campaigns themselves: the measured uplift feeds the next suggestions
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND inclusion_rules ->> 'source' = 'smart_suggestions' AND status IN ('running', 'completed')
              AND starts_at + make_interval(days => attribution_window_days) <= v_cut LOOP
    PERFORM app.measure_campaign_at(c.id, p_as_of);
    v_measured := v_measured + 1;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'outcomes_recorded', v_rows, 'campaigns_measured', v_measured);
END
$function$;


DROP FUNCTION IF EXISTS app.wallet_used_from_campaign(uuid, uuid, uuid);
DROP FUNCTION IF EXISTS app.incentive_uplift_evidence(uuid, uuid, text, numeric, numeric);
DROP FUNCTION IF EXISTS app.wallet_credit_message(text, numeric, integer);
DROP FUNCTION IF EXISTS app.wallet_credit_tier(numeric, numeric, numeric);
DROP FUNCTION IF EXISTS app.fa_number(numeric);

ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_wallet_incentive;
ALTER TABLE public.campaigns DROP COLUMN incentive_valid_days, DROP COLUMN incentive_wallet_amount;
ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_incentive_type_check;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_incentive_type_check CHECK (incentive_type IN ('none', 'discount', 'gift'));

DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp');

ALTER TABLE public.messaging_settings
  DROP COLUMN unproven_wallet_uplift_pp, DROP COLUMN wallet_credit_valid_days,
  DROP COLUMN wallet_credit_max, DROP COLUMN wallet_credit_pct_of_aov;
