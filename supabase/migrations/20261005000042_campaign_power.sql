-- =============================================================================
-- 20261005000042_campaign_power
-- Sample size before launch: most measured campaigns ended "inconclusive"
-- because the groups were too small to see the effect they hoped for.
-- app.campaign_power: from the campaign's audience snapshot, the organic purchase
-- rate p0 over the window (app.organic_p0: model when scored, else W/IPI), the
-- minimum detectable effect (two-sided 95%, power 80%):
--     MDE = (z_0.975 + z_0.8) * sqrt(p(1-p) (1/n_t + 1/n_c))
-- the planning effect (measured point estimate scaled to the window, else the
-- configured assumption) and the audience needed for it:
--     N = (z_0.975 + z_0.8)^2 * p̄(1-p̄) (1/(1-c) + 1/c) / d^2,  p̄ = p0 + d/2
-- submit_campaign_at records it in campaigns.risk.power (advisory: no block).
-- Down restores submit_campaign_at exactly and drops the function.
-- =============================================================================

-- +migrate Up

/** Power of a campaign's experiment (advisory). p_evidence: an uplift evidence object (measured or assumed). */
CREATE FUNCTION app.campaign_power(p_seller uuid, p_campaign_id uuid, p_as_of date, p_window integer,
                                   p_control_pct numeric, p_evidence jsonb)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH aud AS (
    SELECT a.group_name, op.p0
    FROM public.campaign_assignments a
    JOIN public.customer_rfm(p_as_of) r ON r.seller_id = a.seller_id AND r.customer_id = a.customer_id
    CROSS JOIN LATERAL app.organic_p0(p_seller, a.customer_id, p_as_of, p_window, r.ipi_days) op
    WHERE a.seller_id = p_seller AND a.campaign_id = p_campaign_id AND a.group_name IN ('treatment', 'control')
  ), g AS (
    SELECT count(*) FILTER (WHERE group_name = 'treatment')::numeric AS nt,
           count(*) FILTER (WHERE group_name = 'control')::numeric AS nc,
           coalesce(avg(p0), 0) AS p0
    FROM aud
  ), eff AS (
    SELECT CASE
             WHEN p_evidence ->> 'source' = 'measured' THEN
               greatest(0, (p_evidence ->> 'measured_uplift_pp')::numeric)
               * least(1, p_window / nullif((p_evidence ->> 'measured_window_days')::numeric, 0))
             ELSE greatest(0, coalesce((p_evidence ->> 'used_uplift_pp')::numeric, 0))
           END / 100 AS d,
           CASE WHEN p_evidence ->> 'source' = 'measured' THEN 'measured_point_estimate' ELSE 'assumed' END AS d_source
  ), calc AS (
    SELECT g.*, eff.d, eff.d_source, 2.801585::numeric AS z,
           greatest(least(g.p0, 0.995), 0.005) AS pc,
           greatest(least(g.p0 + eff.d / 2, 0.995), 0.005) AS pbar,
           greatest(least(p_control_pct / 100, 0.95), 0.05) AS cs
    FROM g CROSS JOIN eff
  )
  SELECT jsonb_build_object(
    'treatment', nt::integer, 'control', nc::integer,
    'organic_rate', round(p0, 4),
    'window_days', p_window,
    'mde_pp', CASE WHEN nt > 0 AND nc > 0 THEN round(100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)), 2) END,
    'planning_uplift_pp', round(100 * d, 2),
    'planning_uplift_source', d_source,
    'needed_audience', CASE WHEN d > 0 THEN ceil(z * z * pbar * (1 - pbar) * (1 / (1 - cs) + 1 / cs) / (d * d))::integer END,
    'verdict', CASE WHEN nt = 0 OR nc = 0 THEN 'no_experiment'
                    WHEN d <= 0 THEN 'no_expected_effect'
                    WHEN 100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)) <= 100 * d THEN 'adequate'
                    ELSE 'underpowered' END,
    'rule', 'MDE = 2.8016 * sqrt(p0(1-p0)(1/n_t+1/n_c)) (two-sided 95%, power 80%); needed N for the planning uplift d at this control share')
  FROM calc
$$;
REVOKE ALL ON FUNCTION app.campaign_power(uuid, uuid, date, integer, numeric, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.campaign_power(uuid, uuid, date, integer, numeric, jsonb) TO app_definer;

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

DROP FUNCTION IF EXISTS app.campaign_power(uuid, uuid, date, integer, numeric, jsonb);
