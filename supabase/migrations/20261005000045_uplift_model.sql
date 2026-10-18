-- =============================================================================
-- 20261005000045_uplift_model
-- Uplift modelling: target the customers a message actually moves, not a whole
-- RFM segment (some buy anyway, some never come back, some react badly).
-- - uplift_dataset(as_of): every customer assigned to a campaign whose window
--   is complete; features point-in-time at the campaign's start day
--   (customer_rfm(start) -> app.ml_feature_vector), group, and the outcome in
--   the campaign's own window (valid completed invoices, GR-08).
-- - The worker (scripts/jobs/train-uplift.mjs) fits a two-model T-learner
--   (logistic per arm), validates on the latest campaigns with the Qini
--   coefficient and a bootstrap lower bound, and registers it in ml_models
--   (model_key uplift_tlearner); only a champion scores customers.
-- - uplift_scores: predicted uplift (pp, may be negative) per customer.
-- - submit_campaign_at: inclusion_rules.min_predicted_uplift_pp excludes
--   customers below it (reason low_predicted_uplift) only with a champion and
--   fresh scores; otherwise risk.uplift_targeting says why it was not applied.
-- Down restores submit_campaign_at exactly and drops the rest.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.uplift_scores (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  customer_id uuid NOT NULL,
  model_id    uuid NOT NULL,
  as_of       date NOT NULL,
  uplift_pp   numeric(7,3) NOT NULL CHECK (uplift_pp BETWEEN -100 AND 100),
  p_treatment numeric(6,5) NOT NULL CHECK (p_treatment BETWEEN 0 AND 1),
  p_control   numeric(6,5) NOT NULL CHECK (p_control BETWEEN 0 AND 1),
  created_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, customer_id),
  FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  FOREIGN KEY (seller_id, model_id) REFERENCES public.ml_models (seller_id, id)
);
CREATE INDEX idx_uplift_scores_seller_as_of ON public.uplift_scores (seller_id, as_of);
CREATE INDEX idx_uplift_scores_model ON public.uplift_scores (seller_id, model_id);
CREATE INDEX idx_uplift_scores_seller_created ON public.uplift_scores (seller_id, created_at DESC);
ALTER TABLE public.uplift_scores ENABLE ROW LEVEL SECURITY;
CREATE POLICY uplift_scores_tenant_select ON public.uplift_scores FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY uplift_scores_definer_tenant ON public.uplift_scores FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER uplift_scores_enforce_seller_id BEFORE INSERT OR UPDATE ON public.uplift_scores FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.uplift_scores FROM anon, authenticated;
GRANT SELECT ON public.uplift_scores TO authenticated;
GRANT SELECT, INSERT, DELETE ON public.uplift_scores TO app_definer;

/** Training rows of the uplift model: every assigned customer of a campaign whose window is complete. */
CREATE FUNCTION public.uplift_dataset(p_as_of date)
RETURNS TABLE (campaign_id uuid, start_day date, window_days integer, objective text, incentive text,
               group_name text, customer_id uuid, features jsonb, converted integer, net_profit numeric)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  k        record;
BEGIN
  FOR k IN
    SELECT c.id, c.starts_at, c.attribution_window_days AS w, c.objective, c.incentive_type,
           (c.starts_at AT TIME ZONE app.business_tz())::date AS d0
    FROM public.campaigns c
    WHERE c.seller_id = v_seller AND c.starts_at IS NOT NULL AND c.status IN ('running', 'completed', 'measured')
      AND c.starts_at + make_interval(days => c.attribution_window_days) <= app.day_start(p_as_of)
    ORDER BY c.starts_at
  LOOP
    RETURN QUERY
      SELECT k.id, k.d0, k.w, k.objective, k.incentive_type, a.group_name, a.customer_id,
             app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                                   r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric),
             (out.n > 0)::integer, out.profit
      FROM public.campaign_assignments a
      JOIN public.customer_rfm(k.d0) r ON r.seller_id = a.seller_id AND r.customer_id = a.customer_id
      CROSS JOIN LATERAL (
        SELECT count(*) AS n, coalesce(sum(i.net_profit), 0) AS profit FROM public.v_valid_invoices i
         WHERE i.seller_id = v_seller AND i.customer_id = a.customer_id AND i.status = 'completed'
           AND i.purchased_at >= k.starts_at AND i.purchased_at < k.starts_at + make_interval(days => k.w)) out
      WHERE a.seller_id = v_seller AND a.campaign_id = k.id AND a.group_name IN ('treatment', 'control');
  END LOOP;
END
$$;

/** Features of every customer with a purchase at a date, for scoring. */
CREATE FUNCTION public.uplift_features(p_as_of date)
RETURNS TABLE (customer_id uuid, features jsonb)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT r.customer_id,
         app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                               r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric)
  FROM public.customer_rfm(p_as_of) r
  WHERE r.seller_id = app.require_seller()
$$;

/** The worker stores the champion's scores (replaces the seller's previous scores). */
CREATE FUNCTION public.store_uplift_scores(p_model_id uuid, p_as_of date, p_rows jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_n      integer;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.ml_models WHERE seller_id = v_seller AND id = p_model_id
                  AND model_key = 'uplift_tlearner' AND status = 'champion') THEN
    RAISE EXCEPTION 'only the uplift champion scores customers' USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_rows) <> 'array' THEN RAISE EXCEPTION 'rows must be an array' USING ERRCODE = '22023'; END IF;
  DELETE FROM public.uplift_scores WHERE seller_id = v_seller;
  INSERT INTO public.uplift_scores (seller_id, customer_id, model_id, as_of, uplift_pp, p_treatment, p_control)
  SELECT v_seller, (x ->> 'customer_id')::uuid, p_model_id, p_as_of,
         round(100 * ((x ->> 'p_treatment')::numeric - (x ->> 'p_control')::numeric), 3),
         round((x ->> 'p_treatment')::numeric, 5), round((x ->> 'p_control')::numeric, 5)
  FROM jsonb_array_elements(p_rows) x
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = (x ->> 'customer_id')::uuid;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, rows, detail)
  VALUES (v_seller, 'uplift_tlearner', 'score', p_as_of, p_model_id, v_n, jsonb_build_object('stored', v_n));
  RETURN jsonb_build_object('stored', v_n, 'as_of', p_as_of);
END
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.uplift_dataset(date) OWNER TO app_definer;
ALTER FUNCTION public.uplift_features(date) OWNER TO app_definer;
ALTER FUNCTION public.store_uplift_scores(uuid, date, jsonb) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.uplift_dataset(date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.uplift_features(date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.store_uplift_scores(uuid, date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.uplift_dataset(date), public.uplift_features(date), public.store_uplift_scores(uuid, date, jsonb) TO app_worker;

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
  v_power    jsonb;
  v_upl_tgt  text;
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

  -- Uplift targeting (migration 0045): only when the campaign asks for it (inclusion_rules.min_predicted_uplift_pp)
  -- AND a validated uplift model scored customers in the last 14 days; otherwise the rule is not applied (and says so).
  v_upl_tgt := CASE
    WHEN c.inclusion_rules ->> 'min_predicted_uplift_pp' IS NULL THEN 'off'
    WHEN NOT EXISTS (SELECT 1 FROM public.ml_models m WHERE m.seller_id = v_seller AND m.model_key = 'uplift_tlearner' AND m.status = 'champion')
      OR NOT EXISTS (SELECT 1 FROM public.uplift_scores u WHERE u.seller_id = v_seller AND u.as_of > p_as_of - 14 AND u.as_of <= p_as_of)
      THEN 'no_validated_model'
    ELSE 'applied' END;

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
      -- global holdout (0043): a stable random share of customers gets no marketing at all
      WHEN app.in_global_holdout(v_seller, r.customer_id) THEN 'global_holdout'
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- self-correction (migration 0036): an objective × segment the owner suppressed after it measured unprofitable
      WHEN app.uplift_suppressed(v_seller, c.objective, r.segment, p_as_of) THEN 'uplift_suppressed'
      -- uplift model (0045): the message is not expected to change this customer's behaviour enough
      WHEN v_upl_tgt = 'applied' AND EXISTS (
        SELECT 1 FROM public.uplift_scores u WHERE u.seller_id = v_seller AND u.customer_id = r.customer_id
           AND u.uplift_pp < (c.inclusion_rules ->> 'min_predicted_uplift_pp')::numeric) THEN 'low_predicted_uplift'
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
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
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
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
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

  -- Statistical power (migration 0042): can this audience detect the effect we hope for? Advisory, never a block.
  v_power := app.campaign_power(v_seller, c.id, p_as_of, c.attribution_window_days, c.control_group_pct,
    coalesce(v_upl, app.message_uplift_evidence(v_seller, c.objective, coalesce(s.unproven_message_uplift_pp, 2))));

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
    'power', v_power,
    'uplift_targeting', jsonb_build_object('status', v_upl_tgt, 'min_predicted_uplift_pp', c.inclusion_rules -> 'min_predicted_uplift_pp',
                                           'excluded', (SELECT count(*) FROM public.campaign_assignments x
                                                         WHERE x.seller_id = v_seller AND x.campaign_id = c.id AND x.exclusion_reason = 'low_predicted_uplift')),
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

-- +migrate Down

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
  v_power    jsonb;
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
      -- global holdout (0043): a stable random share of customers gets no marketing at all
      WHEN app.in_global_holdout(v_seller, r.customer_id) THEN 'global_holdout'
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- self-correction (migration 0036): an objective × segment the owner suppressed after it measured unprofitable
      WHEN app.uplift_suppressed(v_seller, c.objective, r.segment, p_as_of) THEN 'uplift_suppressed'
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
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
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
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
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

  -- Statistical power (migration 0042): can this audience detect the effect we hope for? Advisory, never a block.
  v_power := app.campaign_power(v_seller, c.id, p_as_of, c.attribution_window_days, c.control_group_pct,
    coalesce(v_upl, app.message_uplift_evidence(v_seller, c.objective, coalesce(s.unproven_message_uplift_pp, 2))));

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
    'power', v_power,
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

DROP FUNCTION IF EXISTS public.store_uplift_scores(uuid, date, jsonb);
DROP FUNCTION IF EXISTS public.uplift_features(date);
DROP FUNCTION IF EXISTS public.uplift_dataset(date);
DROP TABLE IF EXISTS public.uplift_scores;
