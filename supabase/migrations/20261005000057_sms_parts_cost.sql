-- =============================================================================
-- 20261005000057_sms_parts_cost
-- An SMS is billed per part. A Persian message is UCS-2: 70 characters in one
-- part, 67 per part when longer; the opt-out link added to every message
-- ("\nلغو دریافت پیام: <APP_BASE_URL>/u/<token>", 66 characters + the URL) makes a
-- typical 100-character message 3 parts. Until now every profit gate priced
-- one part per message, i.e. a third of the real cost (GR-06).
-- - app.sms_parts(text, footer): same rule as src/lib/sms.mjs (tested against it).
-- - messaging_settings.sms_footer_chars (default 96 = a 30-character
--   APP_BASE_URL, at least 78); send-outbox warns when the real link is longer.
-- - cost_per_message_sms is now multiplied by the parts of the campaign's
--   message in: submit and incentive estimate (gates), dispatch re-gate (via
--   incentive_estimate), measurement, KPI cost, monthly budget, global holdout,
--   uplift cells; suggestions price the longest text they can send.
-- Reversible: Down restores the previous definitions exactly.
-- =============================================================================

-- +migrate Up

-- at least 78 = the link with the shortest possible URL (https://a.ir): an owner can raise it to the
-- real length, never price messages below what the link alone costs
ALTER TABLE public.messaging_settings ADD COLUMN sms_footer_chars smallint NOT NULL DEFAULT 96
  CHECK (sms_footer_chars BETWEEN 78 AND 300);

-- Parts of one SMS: text + footer characters. Any character outside GSM 03.38 (every
-- Persian text, and the Persian footer) means UCS-2, counted in UTF-16 code units.
CREATE FUNCTION app.sms_parts(p_text text, p_footer integer DEFAULT 96)
RETURNS integer LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE
    WHEN coalesce(p_footer, 96) = 0 AND coalesce(p_text, '') ~ '^[@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&''()*+,./0-9:;<=>?¡A-ZÄÖÑÜ§¿a-zäöñüà^{}\\~|€\[\]-]*$' THEN
      (SELECT CASE WHEN n <= 160 THEN 1 ELSE ceil(n / 153.0)::integer END
         FROM (SELECT length(p_text) + coalesce(length(regexp_replace(p_text, '[^\^{}\\~|€\[\]]', '', 'g')), 0) AS n) g)
    ELSE
      (SELECT CASE WHEN n <= 70 THEN 1 ELSE ceil(n / 67.0)::integer END
         FROM (SELECT length(coalesce(p_text, '')) + length(regexp_replace(coalesce(p_text, ''), '[^\U00010000-\U0010FFFF]', '', 'g'))
                      + coalesce(p_footer, 96) AS n) u)
  END
$$;
REVOKE ALL ON FUNCTION app.sms_parts(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sms_parts(text, integer) TO authenticated, app_worker, app_definer;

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
      -- message fatigue (0047): N messages in a row without a purchase -> a cooldown
      WHEN app.is_fatigued(v_seller, r.customer_id, app.day_start(p_as_of)) THEN 'message_fatigue'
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

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars)   -- per SMS part (0057)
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

CREATE OR REPLACE FUNCTION app.incentive_estimate(p_seller uuid, p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := p_seller;
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_t      integer;
  v_cost   numeric;
  v_d      numeric;  v_u numeric;
  v_upl    jsonb;
  v_est    jsonb;
  v_delta  numeric;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = p_seller;
  IF NOT FOUND OR c.incentive_type NOT IN ('discount', 'wallet_credit') THEN RETURN NULL; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN
    s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0; s.unproven_uplift_cap_pp := 10;
  END IF;
  SELECT count(*) INTO v_t FROM public.campaign_assignments
   WHERE seller_id = p_seller AND campaign_id = c.id AND group_name = 'treatment';
  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars)   -- per SMS part (0057)
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;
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
  ELSE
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
  END IF;
  RETURN v_est || jsonb_build_object('expected_delta_net_profit', v_delta, 'as_of', p_as_of);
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
  v_se       numeric;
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
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'treatment'), 0)               AS var_t,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'control'), 0)                 AS var_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars) WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF c.incentive_type = 'wallet_credit' THEN
    -- credit spent on a valid invoice inside the window is already in that invoice's
    -- net profit (v_valid_invoices, migration 0026); only the rest is charged here
    v_wallet := app.campaign_wallet_cost(v_seller, c.id, c.starts_at, least(v_end, v_cutoff));
  END IF;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost - v_wallet;
    -- standard error of n_t·(mean_t − mean_c); costs are known, not estimated
    v_se := round(g.n_t * sqrt(g.var_t / g.n_t + g.var_c / g.n_c), 0);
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
    -- a positive point estimate alone is not an effect (migration 0040): as in uplift_analysis, ΔNetProfit's lower 95% bound > 0 AND significant conversion uplift (profit is skewed)
    WHEN v_delta - 1.96 * v_se > 0 AND v_z >= 1.96 THEN 'positive'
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
    'wallet_spent_total', CASE WHEN c.incentive_type = 'wallet_credit' THEN app.wallet_used_from_campaign(v_seller, c.id, NULL) END,
    'delta_net_profit', v_delta,
    'delta_net_profit_95', CASE WHEN v_se IS NOT NULL THEN jsonb_build_array(round(v_delta - 1.96 * v_se, 0), round(v_delta + 1.96 * v_se, 0)) END,
    'outcome_rule', 'positive = lower 95% bound of ΔNetProfit > 0 and conversion z >= 1.96; a positive but uncertain estimate is not_positive',
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent outside the window''s invoices (inside them it is already in net profit)');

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

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms * app.sms_parts(cp.message, ms.sms_footer_chars) WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase from their own purchase history / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers, 'seller_median_fallback', s.predicted_fallback)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;

CREATE OR REPLACE FUNCTION public.marketing_budget_status(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT m.monthly_marketing_budget AS budget, m.cost_per_message_sms AS sms, m.cost_per_message_email AS email, m.cost_per_message_push AS push, m.sms_footer_chars AS footer,
           (date_trunc('month', p_now AT TIME ZONE app.business_tz()) AT TIME ZONE app.business_tz()) AS m0
    FROM public.messaging_settings m WHERE m.seller_id = app.require_seller()
  ), msg AS (
    SELECT coalesce(sum(CASE c.channel WHEN 'sms' THEN s.sms * app.sms_parts(c.message, s.footer) WHEN 'email' THEN s.email ELSE s.push END), 0) AS cost
    FROM public.campaign_logs l JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id CROSS JOIN s
    WHERE l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= s.m0 AND l.queued_at <= p_now
  ), wal AS (
    SELECT coalesce(sum(t.amount), 0) AS credit FROM public.wallet_transactions t CROSS JOIN s
    WHERE t.transaction_type = 'credit' AND t.source_entity_type = 'campaign' AND t.created_at >= s.m0 AND t.created_at <= p_now
  )
  SELECT jsonb_build_object('budget', s.budget, 'month_start', s.m0, 'spent_messages', msg.cost, 'spent_wallet_credit', wal.credit,
                            'spent', msg.cost + wal.credit,
                            'remaining', CASE WHEN s.budget IS NULL THEN NULL ELSE greatest(0, s.budget - msg.cost - wal.credit) END,
                            'rule', 'message cost of queued/sent campaign messages + wallet credit granted by campaigns, this Tehran month')
  FROM s, msg, wal
$function$;

CREATE OR REPLACE FUNCTION public.global_holdout_effect(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_from   timestamptz;
  v_to     timestamptz := app.day_start(p_as_of);
  g        record;
  v_cost   numeric;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'days must be 1..365' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR coalesce(s.global_holdout_pct, 0) = 0 OR s.global_holdout_since IS NULL THEN
    RETURN jsonb_build_object('status', 'off', 'holdout_pct', coalesce(s.global_holdout_pct, 0));
  END IF;
  v_from := greatest(s.global_holdout_since, app.day_start(p_as_of - p_days));
  IF v_to - v_from < interval '7 days' THEN
    RETURN jsonb_build_object('status', 'too_early', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
                              'days_observed', greatest(0, round(extract(epoch FROM v_to - v_from) / 86400, 1)), 'min_days', 7);
  END IF;
  WITH per AS (
    SELECT app.in_global_holdout(v_seller, cu.id) AS hold,
           (count(i.id) > 0)::integer AS conv, coalesce(sum(i.net_profit), 0) AS profit
    FROM public.customers cu
    LEFT JOIN public.v_valid_invoices i ON i.seller_id = cu.seller_id AND i.customer_id = cu.id AND i.status = 'completed'
         AND i.purchased_at >= v_from AND i.purchased_at < v_to
    WHERE cu.seller_id = v_seller AND cu.created_at < v_from
    GROUP BY cu.id
  )
  SELECT count(*) FILTER (WHERE hold)::numeric AS nh, count(*) FILTER (WHERE NOT hold)::numeric AS nm,
         avg(conv) FILTER (WHERE hold) AS ch, avg(conv) FILTER (WHERE NOT hold) AS cm,
         avg(profit) FILTER (WHERE hold) AS ph, avg(profit) FILTER (WHERE NOT hold) AS pm,
         coalesce(var_samp(profit) FILTER (WHERE hold), 0) AS vh, coalesce(var_samp(profit) FILTER (WHERE NOT hold), 0) AS vm
    INTO g FROM per;
  SELECT coalesce(sum(CASE k.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(k.message, s.sms_footer_chars) WHEN 'email' THEN s.cost_per_message_email
                                     ELSE s.cost_per_message_push END), 0)
    INTO v_cost
  FROM public.campaign_logs l JOIN public.campaigns k ON k.seller_id = l.seller_id AND k.id = l.campaign_id
  WHERE l.seller_id = v_seller AND l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= v_from AND l.queued_at < v_to;
  IF g.nh < 2 OR g.nm < 2 THEN
    RETURN jsonb_build_object('status', 'insufficient', 'holdout_pct', s.global_holdout_pct, 'holdout', g.nh, 'marketed', g.nm);
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'status', 'measured', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
      'from', v_from, 'to', v_to, 'holdout', g.nh, 'marketed', g.nm,
      'conv_holdout', round(g.ch, 4), 'conv_marketed', round(g.cm, 4),
      'uplift_pp', round(100 * d.dc, 2), 'uplift_pp_lo', round(100 * (d.dc - 1.96 * d.sc), 2), 'uplift_pp_hi', round(100 * (d.dc + 1.96 * d.sc), 2),
      'profit_holdout', round(g.ph, 0), 'profit_marketed', round(g.pm, 0),
      'message_cost_per_marketed', round(v_cost / g.nm, 0),
      'net_per_marketed', round(d.dp - v_cost / g.nm, 0),
      'net_lo', round(d.dp - v_cost / g.nm - 1.96 * d.sp, 0), 'net_hi', round(d.dp - v_cost / g.nm + 1.96 * d.sp, 0),
      'total_incremental_net', round((d.dp - v_cost / g.nm) * g.nm, 0),
      'verdict', CASE WHEN d.dp - v_cost / g.nm - 1.96 * d.sp > 0 THEN 'profitable'
                      WHEN d.dp - v_cost / g.nm + 1.96 * d.sp < 0 THEN 'unprofitable' ELSE 'uncertain' END,
      'method', 'intent to treat: every customer by stable random membership; marketed − holdout, 95% CI; message cost of the period per marketed customer')
    FROM (SELECT g.cm - g.ch AS dc, sqrt(g.cm * (1 - g.cm) / g.nm + g.ch * (1 - g.ch) / g.nh) AS sc,
                 g.pm - g.ph AS dp, sqrt(g.vm / g.nm + g.vh / g.nh) AS sp) d);
END
$function$;

CREATE OR REPLACE FUNCTION app.uplift_cells(p_as_of date)
 RETURNS TABLE(campaign_id uuid, objective text, incentive text, channel text, starts_at timestamp with time zone, complete boolean, group_name text, segment text, churn_band text, converted integer, net_profit numeric, msg_cost numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT app.day_start(p_as_of) AS cutoff,
           coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m), 100) AS sms,
           coalesce((SELECT m.cost_per_message_email FROM public.messaging_settings m), 20) AS email,
           coalesce((SELECT m.cost_per_message_push FROM public.messaging_settings m), 0) AS push,
           (SELECT m.sms_footer_chars FROM public.messaging_settings m) AS footer
  )
  SELECT c.id, c.objective, c.incentive_type, c.channel, c.starts_at,
         c.starts_at + make_interval(days => c.attribution_window_days) <= cfg.cutoff,
         a.group_name, a.segment,
         coalesce((SELECT CASE WHEN p.probability >= 0.7 THEN 'high' WHEN p.probability >= 0.3 THEN 'medium' ELSE 'low' END
                     FROM public.ml_predictions p
                    WHERE p.seller_id = a.seller_id AND p.customer_id = a.customer_id AND p.model_key = 'churn_logreg'
                      AND p.as_of <= (c.starts_at AT TIME ZONE app.business_tz())::date
                    ORDER BY p.as_of DESC LIMIT 1), 'unknown'),
         CASE WHEN fut.n > 0 THEN 1 ELSE 0 END, fut.profit,
         CASE c.channel WHEN 'sms' THEN cfg.sms * app.sms_parts(c.message, cfg.footer) WHEN 'email' THEN cfg.email ELSE cfg.push END
  FROM public.campaigns c
  JOIN public.campaign_assignments a ON a.seller_id = c.seller_id AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
  CROSS JOIN cfg
  CROSS JOIN LATERAL (
    SELECT count(*) AS n, coalesce(sum(i.net_profit), 0) AS profit FROM public.v_valid_invoices i
     WHERE i.seller_id = a.seller_id AND i.customer_id = a.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.starts_at
       AND i.purchased_at < least(c.starts_at + make_interval(days => c.attribution_window_days), cfg.cutoff)) fut
  WHERE c.starts_at IS NOT NULL AND c.starts_at < cfg.cutoff AND c.status IN ('running', 'completed', 'measured')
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
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', 40))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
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
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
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
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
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
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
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
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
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
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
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
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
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
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    ), ranked AS (
      SELECT cand.*, sum(cost) OVER (ORDER BY np / nullif(cost, 0) DESC NULLS LAST, id) AS cum FROM cand
    )
    SELECT array_agg(id) FILTER (WHERE cum <= (v_budget ->> 'remaining')::numeric), count(*) FILTER (WHERE cum > (v_budget ->> 'remaining')::numeric)
      INTO v_allowed, v_over FROM ranked;
    v_allowed := coalesce(v_allowed, ARRAY[]::uuid[]);
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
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
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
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
      -- message fatigue (0047): N messages in a row without a purchase -> a cooldown
      WHEN app.is_fatigued(v_seller, r.customer_id, app.day_start(p_as_of)) THEN 'message_fatigue'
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

CREATE OR REPLACE FUNCTION app.incentive_estimate(p_seller uuid, p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := p_seller;
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_t      integer;
  v_cost   numeric;
  v_d      numeric;  v_u numeric;
  v_upl    jsonb;
  v_est    jsonb;
  v_delta  numeric;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = p_seller;
  IF NOT FOUND OR c.incentive_type NOT IN ('discount', 'wallet_credit') THEN RETURN NULL; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN
    s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0; s.unproven_uplift_cap_pp := 10;
  END IF;
  SELECT count(*) INTO v_t FROM public.campaign_assignments
   WHERE seller_id = p_seller AND campaign_id = c.id AND group_name = 'treatment';
  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;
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
  ELSE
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
  END IF;
  RETURN v_est || jsonb_build_object('expected_delta_net_profit', v_delta, 'as_of', p_as_of);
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
  v_se       numeric;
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
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'treatment'), 0)               AS var_t,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'control'), 0)                 AS var_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF c.incentive_type = 'wallet_credit' THEN
    -- credit spent on a valid invoice inside the window is already in that invoice's
    -- net profit (v_valid_invoices, migration 0026); only the rest is charged here
    v_wallet := app.campaign_wallet_cost(v_seller, c.id, c.starts_at, least(v_end, v_cutoff));
  END IF;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost - v_wallet;
    -- standard error of n_t·(mean_t − mean_c); costs are known, not estimated
    v_se := round(g.n_t * sqrt(g.var_t / g.n_t + g.var_c / g.n_c), 0);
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
    -- a positive point estimate alone is not an effect (migration 0040): as in uplift_analysis, ΔNetProfit's lower 95% bound > 0 AND significant conversion uplift (profit is skewed)
    WHEN v_delta - 1.96 * v_se > 0 AND v_z >= 1.96 THEN 'positive'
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
    'wallet_spent_total', CASE WHEN c.incentive_type = 'wallet_credit' THEN app.wallet_used_from_campaign(v_seller, c.id, NULL) END,
    'delta_net_profit', v_delta,
    'delta_net_profit_95', CASE WHEN v_se IS NOT NULL THEN jsonb_build_array(round(v_delta - 1.96 * v_se, 0), round(v_delta + 1.96 * v_se, 0)) END,
    'outcome_rule', 'positive = lower 95% bound of ΔNetProfit > 0 and conversion z >= 1.96; a positive but uncertain estimate is not_positive',
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent outside the window''s invoices (inside them it is already in net profit)');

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

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase from their own purchase history / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers, 'seller_median_fallback', s.predicted_fallback)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;

CREATE OR REPLACE FUNCTION public.marketing_budget_status(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT m.monthly_marketing_budget AS budget, m.cost_per_message_sms AS sms, m.cost_per_message_email AS email, m.cost_per_message_push AS push,
           (date_trunc('month', p_now AT TIME ZONE app.business_tz()) AT TIME ZONE app.business_tz()) AS m0
    FROM public.messaging_settings m WHERE m.seller_id = app.require_seller()
  ), msg AS (
    SELECT coalesce(sum(CASE c.channel WHEN 'sms' THEN s.sms WHEN 'email' THEN s.email ELSE s.push END), 0) AS cost
    FROM public.campaign_logs l JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id CROSS JOIN s
    WHERE l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= s.m0 AND l.queued_at <= p_now
  ), wal AS (
    SELECT coalesce(sum(t.amount), 0) AS credit FROM public.wallet_transactions t CROSS JOIN s
    WHERE t.transaction_type = 'credit' AND t.source_entity_type = 'campaign' AND t.created_at >= s.m0 AND t.created_at <= p_now
  )
  SELECT jsonb_build_object('budget', s.budget, 'month_start', s.m0, 'spent_messages', msg.cost, 'spent_wallet_credit', wal.credit,
                            'spent', msg.cost + wal.credit,
                            'remaining', CASE WHEN s.budget IS NULL THEN NULL ELSE greatest(0, s.budget - msg.cost - wal.credit) END,
                            'rule', 'message cost of queued/sent campaign messages + wallet credit granted by campaigns, this Tehran month')
  FROM s, msg, wal
$function$;

CREATE OR REPLACE FUNCTION public.global_holdout_effect(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_from   timestamptz;
  v_to     timestamptz := app.day_start(p_as_of);
  g        record;
  v_cost   numeric;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'days must be 1..365' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR coalesce(s.global_holdout_pct, 0) = 0 OR s.global_holdout_since IS NULL THEN
    RETURN jsonb_build_object('status', 'off', 'holdout_pct', coalesce(s.global_holdout_pct, 0));
  END IF;
  v_from := greatest(s.global_holdout_since, app.day_start(p_as_of - p_days));
  IF v_to - v_from < interval '7 days' THEN
    RETURN jsonb_build_object('status', 'too_early', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
                              'days_observed', greatest(0, round(extract(epoch FROM v_to - v_from) / 86400, 1)), 'min_days', 7);
  END IF;
  WITH per AS (
    SELECT app.in_global_holdout(v_seller, cu.id) AS hold,
           (count(i.id) > 0)::integer AS conv, coalesce(sum(i.net_profit), 0) AS profit
    FROM public.customers cu
    LEFT JOIN public.v_valid_invoices i ON i.seller_id = cu.seller_id AND i.customer_id = cu.id AND i.status = 'completed'
         AND i.purchased_at >= v_from AND i.purchased_at < v_to
    WHERE cu.seller_id = v_seller AND cu.created_at < v_from
    GROUP BY cu.id
  )
  SELECT count(*) FILTER (WHERE hold)::numeric AS nh, count(*) FILTER (WHERE NOT hold)::numeric AS nm,
         avg(conv) FILTER (WHERE hold) AS ch, avg(conv) FILTER (WHERE NOT hold) AS cm,
         avg(profit) FILTER (WHERE hold) AS ph, avg(profit) FILTER (WHERE NOT hold) AS pm,
         coalesce(var_samp(profit) FILTER (WHERE hold), 0) AS vh, coalesce(var_samp(profit) FILTER (WHERE NOT hold), 0) AS vm
    INTO g FROM per;
  SELECT coalesce(sum(CASE k.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                                     ELSE s.cost_per_message_push END), 0)
    INTO v_cost
  FROM public.campaign_logs l JOIN public.campaigns k ON k.seller_id = l.seller_id AND k.id = l.campaign_id
  WHERE l.seller_id = v_seller AND l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= v_from AND l.queued_at < v_to;
  IF g.nh < 2 OR g.nm < 2 THEN
    RETURN jsonb_build_object('status', 'insufficient', 'holdout_pct', s.global_holdout_pct, 'holdout', g.nh, 'marketed', g.nm);
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'status', 'measured', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
      'from', v_from, 'to', v_to, 'holdout', g.nh, 'marketed', g.nm,
      'conv_holdout', round(g.ch, 4), 'conv_marketed', round(g.cm, 4),
      'uplift_pp', round(100 * d.dc, 2), 'uplift_pp_lo', round(100 * (d.dc - 1.96 * d.sc), 2), 'uplift_pp_hi', round(100 * (d.dc + 1.96 * d.sc), 2),
      'profit_holdout', round(g.ph, 0), 'profit_marketed', round(g.pm, 0),
      'message_cost_per_marketed', round(v_cost / g.nm, 0),
      'net_per_marketed', round(d.dp - v_cost / g.nm, 0),
      'net_lo', round(d.dp - v_cost / g.nm - 1.96 * d.sp, 0), 'net_hi', round(d.dp - v_cost / g.nm + 1.96 * d.sp, 0),
      'total_incremental_net', round((d.dp - v_cost / g.nm) * g.nm, 0),
      'verdict', CASE WHEN d.dp - v_cost / g.nm - 1.96 * d.sp > 0 THEN 'profitable'
                      WHEN d.dp - v_cost / g.nm + 1.96 * d.sp < 0 THEN 'unprofitable' ELSE 'uncertain' END,
      'method', 'intent to treat: every customer by stable random membership; marketed − holdout, 95% CI; message cost of the period per marketed customer')
    FROM (SELECT g.cm - g.ch AS dc, sqrt(g.cm * (1 - g.cm) / g.nm + g.ch * (1 - g.ch) / g.nh) AS sc,
                 g.pm - g.ph AS dp, sqrt(g.vm / g.nm + g.vh / g.nh) AS sp) d);
END
$function$;

CREATE OR REPLACE FUNCTION app.uplift_cells(p_as_of date)
 RETURNS TABLE(campaign_id uuid, objective text, incentive text, channel text, starts_at timestamp with time zone, complete boolean, group_name text, segment text, churn_band text, converted integer, net_profit numeric, msg_cost numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT app.day_start(p_as_of) AS cutoff,
           coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m), 100) AS sms,
           coalesce((SELECT m.cost_per_message_email FROM public.messaging_settings m), 20) AS email,
           coalesce((SELECT m.cost_per_message_push FROM public.messaging_settings m), 0) AS push
  )
  SELECT c.id, c.objective, c.incentive_type, c.channel, c.starts_at,
         c.starts_at + make_interval(days => c.attribution_window_days) <= cfg.cutoff,
         a.group_name, a.segment,
         coalesce((SELECT CASE WHEN p.probability >= 0.7 THEN 'high' WHEN p.probability >= 0.3 THEN 'medium' ELSE 'low' END
                     FROM public.ml_predictions p
                    WHERE p.seller_id = a.seller_id AND p.customer_id = a.customer_id AND p.model_key = 'churn_logreg'
                      AND p.as_of <= (c.starts_at AT TIME ZONE app.business_tz())::date
                    ORDER BY p.as_of DESC LIMIT 1), 'unknown'),
         CASE WHEN fut.n > 0 THEN 1 ELSE 0 END, fut.profit,
         CASE c.channel WHEN 'sms' THEN cfg.sms WHEN 'email' THEN cfg.email ELSE cfg.push END
  FROM public.campaigns c
  JOIN public.campaign_assignments a ON a.seller_id = c.seller_id AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
  CROSS JOIN cfg
  CROSS JOIN LATERAL (
    SELECT count(*) AS n, coalesce(sum(i.net_profit), 0) AS profit FROM public.v_valid_invoices i
     WHERE i.seller_id = a.seller_id AND i.customer_id = a.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.starts_at
       AND i.purchased_at < least(c.starts_at + make_interval(days => c.attribution_window_days), cfg.cutoff)) fut
  WHERE c.starts_at IS NOT NULL AND c.starts_at < cfg.cutoff AND c.status IN ('running', 'completed', 'measured')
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
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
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
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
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
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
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
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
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
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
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
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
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
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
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
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json, ms.cost_per_message_sms) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    ), ranked AS (
      SELECT cand.*, sum(cost) OVER (ORDER BY np / nullif(cost, 0) DESC NULLS LAST, id) AS cum FROM cand
    )
    SELECT array_agg(id) FILTER (WHERE cum <= (v_budget ->> 'remaining')::numeric), count(*) FILTER (WHERE cum > (v_budget ->> 'remaining')::numeric)
      INTO v_allowed, v_over FROM ranked;
    v_allowed := coalesce(v_allowed, ARRAY[]::uuid[]);
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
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
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;

DROP FUNCTION IF EXISTS app.sms_parts(text, integer);
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS sms_footer_chars;
