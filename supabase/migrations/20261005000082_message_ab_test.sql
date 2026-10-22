-- =============================================================================
-- 20261005000082_message_ab_test
-- Test two wordings of a campaign against each other (inside the treatment
-- group, the control group stays as it is).
-- - campaigns.message_b: optional; checked like the first text (GR-05 rules,
--   claims count for the risk) and, on SMS, as many parts as the first, so the
--   test compares wording at equal cost and every cost estimate stays exact
--   (reason 'message_b_parts_differ' otherwise). Frozen after submission.
-- - campaign_assignments.variant / campaign_logs.variant: each treated
--   customer gets 'a' or 'b' by a stable hash with its own key (independent of
--   the treatment / control draw); the outbox sends that customer's text.
-- - measure_campaign_at: evidence.variants - conversion and mean net profit
--   per text, B - A with a pooled z and a Welch 95% interval; a winner only
--   when both agree at 95%, else no_difference / pending / insufficient_sample.
-- Down: refused while a campaign has a second text (--allow-data-loss);
-- previous definitions; columns and function dropped.
-- =============================================================================

-- +migrate Up
-- 1. a second text to test against the first (A/B), and which one each treated customer gets
ALTER TABLE public.campaigns
  ADD COLUMN message_b text CONSTRAINT campaigns_message_b_check CHECK (message_b IS NULL OR length(btrim(message_b)) > 0);
COMMENT ON COLUMN public.campaigns.message_b IS 'optional second text: the treatment group is split half and half (stable), results compared';
GRANT INSERT (message_b), UPDATE (message_b) ON public.campaigns TO authenticated;   -- like message (frozen after submission)
ALTER TABLE public.campaign_assignments
  ADD COLUMN variant text CONSTRAINT campaign_assignments_variant_check CHECK (variant IN ('a', 'b'));
ALTER TABLE public.campaign_logs
  ADD COLUMN variant text CONSTRAINT campaign_logs_variant_check CHECK (variant IN ('a', 'b'));

-- stable and independent of the treatment / control draw (another key): the same customer always gets the same text
CREATE FUNCTION app.campaign_variant(p_campaign uuid, p_customer uuid) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE WHEN ('x' || substr(md5(p_campaign::text || ':variant:' || p_customer::text), 1, 7))::bit(28)::integer % 2 = 0 THEN 'a' ELSE 'b' END
$$;
REVOKE ALL ON FUNCTION app.campaign_variant(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.campaign_variant(uuid, uuid) TO authenticated, app_definer, app_worker;

CREATE OR REPLACE FUNCTION app.enforce_campaign_workflow()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  allowed text[];
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' THEN
      RAISE EXCEPTION 'campaigns must be created as draft' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status <> 'draft' AND (
       NEW.name IS DISTINCT FROM OLD.name OR NEW.objective IS DISTINCT FROM OLD.objective OR
       NEW.audience IS DISTINCT FROM OLD.audience OR NEW.inclusion_rules IS DISTINCT FROM OLD.inclusion_rules OR
       NEW.exclusion_rules IS DISTINCT FROM OLD.exclusion_rules OR NEW.message IS DISTINCT FROM OLD.message OR
       NEW.message_b IS DISTINCT FROM OLD.message_b OR
       NEW.tone IS DISTINCT FROM OLD.tone OR NEW.incentive_type IS DISTINCT FROM OLD.incentive_type OR
       NEW.incentive_discount_pct IS DISTINCT FROM OLD.incentive_discount_pct OR
       NEW.expected_uplift_pct IS DISTINCT FROM OLD.expected_uplift_pct OR NEW.channel IS DISTINCT FROM OLD.channel OR
       NEW.control_group_pct IS DISTINCT FROM OLD.control_group_pct OR
       NEW.attribution_window_days IS DISTINCT FROM OLD.attribution_window_days OR
       NEW.calendar_event_id IS DISTINCT FROM OLD.calendar_event_id OR NEW.is_sensitive IS DISTINCT FROM OLD.is_sensitive OR
       NEW.budget IS DISTINCT FROM OLD.budget OR NEW.success_kpi IS DISTINCT FROM OLD.success_kpi)
  THEN
    RAISE EXCEPTION 'campaign content is frozen after submission (status %)', OLD.status USING ERRCODE = '42501';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    allowed := CASE OLD.status
      WHEN 'draft'            THEN ARRAY['pending_approval', 'approved', 'cancelled']
      WHEN 'pending_approval' THEN ARRAY['approved', 'rejected', 'cancelled']
      WHEN 'approved'         THEN ARRAY['running', 'cancelled']
      WHEN 'running'          THEN ARRAY['completed']
      WHEN 'completed'        THEN ARRAY['measured']
      WHEN 'rejected'         THEN ARRAY['draft']
      ELSE ARRAY[]::text[]
    END;
    IF NOT NEW.status = ANY (allowed) THEN
      RAISE EXCEPTION 'illegal campaign transition % -> %', OLD.status, NEW.status USING ERRCODE = '42501';
    END IF;
    IF NEW.status IN ('approved', 'pending_approval') AND (NEW.risk IS NULL OR NEW.requires_approval IS NULL) THEN
      RAISE EXCEPTION 'campaign must pass submit checks first' USING ERRCODE = '42501';
    END IF;
    IF NEW.status = 'approved' AND NEW.requires_approval AND NEW.approved_by IS NULL THEN
      RAISE EXCEPTION 'this campaign needs a human approval (GR-07)' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END
$function$;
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
  -- 0082: the second text passes the same checks (GR-05), its claims count for the risk, and on SMS it is as many parts
  -- as the first (the test compares wording at equal cost; every cost estimate stays exact)
  IF v_reason IS NULL AND c.message_b IS NOT NULL THEN
    v_reason := public.validate_campaign_message(c.message_b, coalesce(v_event_ok, false));
    IF v_reason IS NULL AND c.channel = 'sms' AND app.sms_parts(c.message_b, s.sms_footer_chars) <> app.sms_parts(c.message, s.sms_footer_chars) THEN
      v_reason := 'message_b_parts_differ';
    END IF;
  END IF;
  v_claims := app.message_claims(c.message || CASE WHEN c.message_b IS NOT NULL THEN E'\n' || c.message_b ELSE '' END);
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
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment, variant)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment,
         -- 0082: treated customers split between the two texts
         CASE WHEN c.message_b IS NOT NULL AND x.reason IS NULL AND app.campaign_bucket(c.id, r.customer_id) >= c.control_group_pct
              THEN app.campaign_variant(c.id, r.customer_id) END
  FROM public.customer_rfm_fast(p_as_of) r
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
      -- cost to serve (0078, GR-06): no discount, gift or credit for a repeat customer who loses money after the costs of serving them
      WHEN c.incentive_type <> 'none' AND r.lifetime_orders >= 2
           AND (r.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 THEN 'unprofitable_customer'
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
      FROM public.customer_rfm_fast(p_as_of) r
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
      FROM public.customer_rfm_fast(p_as_of) r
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
  v_regate jsonb;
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

  -- Re-gate (migration 0044): an incentive approved earlier is estimated again with today's data before the
  -- first send. If the expected incremental net profit is no longer positive, nothing is sent (GR-06); the
  -- campaign stays approved and is checked again on every run, so it goes out if the evidence improves.
  IF c.status = 'approved' AND c.incentive_type IN ('discount', 'wallet_credit') THEN
    v_regate := app.incentive_estimate(v_seller, c.id, v_local::date);
    UPDATE public.campaigns SET risk = coalesce(risk, '{}'::jsonb) || jsonb_build_object('regate', v_regate),
           decision_note = CASE WHEN coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0
                                THEN 'regate_non_incremental_profit' ELSE decision_note END
     WHERE id = c.id;
    IF coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0 THEN
      RETURN jsonb_build_object('dispatched', false, 'reason', 'regate_non_incremental_profit', 'estimate', v_regate);
    END IF;
  END IF;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'quiet_hours', 'local_time', v_local);
  END IF;

  WITH targets AS (
    SELECT a.customer_id, a.variant,
           CASE
             WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'consent_withdrawn'
             -- a global holdout started after the audience snapshot (0043/0044)
             WHEN app.in_global_holdout(v_seller, a.customer_id) THEN 'global_holdout'
             WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
             WHEN app.is_fatigued(v_seller, a.customer_id, p_now) THEN 'message_fatigue'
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
  INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, suppression_reason, queued_at, idempotency_key, next_attempt_at, variant)
  SELECT v_seller, c.id, t.customer_id,
         CASE WHEN t.suppress IS NULL THEN 'queued' ELSE 'suppressed' END,
         t.suppress, p_now,
         'campaign:' || c.id || ':' || t.customer_id || ':initial',
         -- send-time optimization (0046): the outbox sends a queued message from next_attempt_at on
         CASE WHEN t.suppress IS NULL AND s.send_time_optimization
              THEN app.preferred_send_at(v_seller, t.customer_id, p_now) END,
         t.variant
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
             'scheduled_for_preferred_hour', count(*) FILTER (WHERE status = 'queued' AND next_attempt_at > p_now),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;
CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key, l.variant
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(CASE WHEN cl.variant = 'b' THEN c.message_b ELSE c.message END,   -- 0082: the customer's text (A/B)
                 '{referral_code}', coalesce(cu.referral_code, '')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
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
  v_ab       jsonb;   -- 0082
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

  -- 0082: A/B of the text, inside the treatment group (intent-to-treat by assigned text). B - A in conversion (pooled
  -- two-proportion z) and in mean net profit (Welch 95% interval); a winner only when both agree it is better at 95%.
  IF c.message_b IS NOT NULL THEN
    WITH pc AS (
      SELECT a.variant, a.customer_id, count(i.id) AS orders, coalesce(sum(i.net_profit), 0) AS profit
      FROM public.campaign_assignments a
      LEFT JOIN public.v_valid_invoices i
        ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.starts_at AND i.purchased_at < least(v_end, v_cutoff)
      WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment' AND a.variant IS NOT NULL
      GROUP BY a.variant, a.customer_id
    ), st AS (
      SELECT count(*) FILTER (WHERE variant = 'a') AS na, count(*) FILTER (WHERE variant = 'b') AS nb,
             count(*) FILTER (WHERE variant = 'a' AND orders > 0) AS ca, count(*) FILTER (WHERE variant = 'b' AND orders > 0) AS cb,
             coalesce(avg(profit) FILTER (WHERE variant = 'a'), 0) AS ma, coalesce(avg(profit) FILTER (WHERE variant = 'b'), 0) AS mb,
             coalesce(var_samp(profit) FILTER (WHERE variant = 'a'), 0) AS va, coalesce(var_samp(profit) FILTER (WHERE variant = 'b'), 0) AS vb
      FROM pc
    ), z AS (
      SELECT st.*,
             CASE WHEN st.na = 0 OR st.nb = 0 OR (st.ca + st.cb) IN (0, st.na + st.nb) THEN 0
                  ELSE ((st.cb::numeric / st.nb) - (st.ca::numeric / st.na))
                       / sqrt(((st.ca + st.cb)::numeric / (st.na + st.nb)) * (1 - (st.ca + st.cb)::numeric / (st.na + st.nb)) * (1.0 / st.na + 1.0 / st.nb)) END AS zc,
             CASE WHEN st.na > 0 AND st.nb > 0 THEN sqrt(st.va / st.na + st.vb / st.nb) END AS sed
      FROM st
    )
    SELECT jsonb_build_object(
      'a', jsonb_build_object('text', c.message, 'customers', z.na, 'converters', z.ca,
             'conversion_rate', CASE WHEN z.na > 0 THEN round(z.ca::numeric / z.na, 4) END, 'mean_net_profit', round(z.ma, 0)),
      'b', jsonb_build_object('text', c.message_b, 'customers', z.nb, 'converters', z.cb,
             'conversion_rate', CASE WHEN z.nb > 0 THEN round(z.cb::numeric / z.nb, 4) END, 'mean_net_profit', round(z.mb, 0)),
      'conversion_z_b_minus_a', round(z.zc, 2),
      'mean_net_profit_b_minus_a', round(z.mb - z.ma, 0),
      'mean_net_profit_b_minus_a_95', CASE WHEN z.sed IS NOT NULL THEN jsonb_build_array(round(z.mb - z.ma - 1.96 * z.sed, 0), round(z.mb - z.ma + 1.96 * z.sed, 0)) END,
      'winner', CASE
        WHEN z.na < s.min_group_size OR z.nb < s.min_group_size THEN 'insufficient_sample'
        WHEN NOT v_complete THEN 'pending'
        WHEN z.zc >= 1.96 AND z.mb - z.ma - 1.96 * z.sed > 0 THEN 'b'
        WHEN z.zc <= -1.96 AND z.mb - z.ma + 1.96 * z.sed < 0 THEN 'a'
        ELSE 'no_difference' END,
      'rule', 'a winner only when conversion (|z| >= 1.96) and mean net profit (95% interval excluding 0) both favour it; same SMS parts, same cost')
    INTO v_ab FROM z;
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
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent outside the window''s invoices (inside them it is already in net profit)')
    || CASE WHEN v_ab IS NOT NULL THEN jsonb_build_object('variants', v_ab) ELSE '{}'::jsonb END;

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

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.campaigns WHERE message_b IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0082: campaigns with a second text exist (use --allow-data-loss)';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION app.enforce_campaign_workflow()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  allowed text[];
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' THEN
      RAISE EXCEPTION 'campaigns must be created as draft' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status <> 'draft' AND (
       NEW.name IS DISTINCT FROM OLD.name OR NEW.objective IS DISTINCT FROM OLD.objective OR
       NEW.audience IS DISTINCT FROM OLD.audience OR NEW.inclusion_rules IS DISTINCT FROM OLD.inclusion_rules OR
       NEW.exclusion_rules IS DISTINCT FROM OLD.exclusion_rules OR NEW.message IS DISTINCT FROM OLD.message OR
       NEW.tone IS DISTINCT FROM OLD.tone OR NEW.incentive_type IS DISTINCT FROM OLD.incentive_type OR
       NEW.incentive_discount_pct IS DISTINCT FROM OLD.incentive_discount_pct OR
       NEW.expected_uplift_pct IS DISTINCT FROM OLD.expected_uplift_pct OR NEW.channel IS DISTINCT FROM OLD.channel OR
       NEW.control_group_pct IS DISTINCT FROM OLD.control_group_pct OR
       NEW.attribution_window_days IS DISTINCT FROM OLD.attribution_window_days OR
       NEW.calendar_event_id IS DISTINCT FROM OLD.calendar_event_id OR NEW.is_sensitive IS DISTINCT FROM OLD.is_sensitive OR
       NEW.budget IS DISTINCT FROM OLD.budget OR NEW.success_kpi IS DISTINCT FROM OLD.success_kpi)
  THEN
    RAISE EXCEPTION 'campaign content is frozen after submission (status %)', OLD.status USING ERRCODE = '42501';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    allowed := CASE OLD.status
      WHEN 'draft'            THEN ARRAY['pending_approval', 'approved', 'cancelled']
      WHEN 'pending_approval' THEN ARRAY['approved', 'rejected', 'cancelled']
      WHEN 'approved'         THEN ARRAY['running', 'cancelled']
      WHEN 'running'          THEN ARRAY['completed']
      WHEN 'completed'        THEN ARRAY['measured']
      WHEN 'rejected'         THEN ARRAY['draft']
      ELSE ARRAY[]::text[]
    END;
    IF NOT NEW.status = ANY (allowed) THEN
      RAISE EXCEPTION 'illegal campaign transition % -> %', OLD.status, NEW.status USING ERRCODE = '42501';
    END IF;
    IF NEW.status IN ('approved', 'pending_approval') AND (NEW.risk IS NULL OR NEW.requires_approval IS NULL) THEN
      RAISE EXCEPTION 'campaign must pass submit checks first' USING ERRCODE = '42501';
    END IF;
    IF NEW.status = 'approved' AND NEW.requires_approval AND NEW.approved_by IS NULL THEN
      RAISE EXCEPTION 'this campaign needs a human approval (GR-07)' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END
$function$;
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
  FROM public.customer_rfm_fast(p_as_of) r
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
      -- cost to serve (0078, GR-06): no discount, gift or credit for a repeat customer who loses money after the costs of serving them
      WHEN c.incentive_type <> 'none' AND r.lifetime_orders >= 2
           AND (r.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 THEN 'unprofitable_customer'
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
      FROM public.customer_rfm_fast(p_as_of) r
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
      FROM public.customer_rfm_fast(p_as_of) r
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
  v_regate jsonb;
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

  -- Re-gate (migration 0044): an incentive approved earlier is estimated again with today's data before the
  -- first send. If the expected incremental net profit is no longer positive, nothing is sent (GR-06); the
  -- campaign stays approved and is checked again on every run, so it goes out if the evidence improves.
  IF c.status = 'approved' AND c.incentive_type IN ('discount', 'wallet_credit') THEN
    v_regate := app.incentive_estimate(v_seller, c.id, v_local::date);
    UPDATE public.campaigns SET risk = coalesce(risk, '{}'::jsonb) || jsonb_build_object('regate', v_regate),
           decision_note = CASE WHEN coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0
                                THEN 'regate_non_incremental_profit' ELSE decision_note END
     WHERE id = c.id;
    IF coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0 THEN
      RETURN jsonb_build_object('dispatched', false, 'reason', 'regate_non_incremental_profit', 'estimate', v_regate);
    END IF;
  END IF;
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
             -- a global holdout started after the audience snapshot (0043/0044)
             WHEN app.in_global_holdout(v_seller, a.customer_id) THEN 'global_holdout'
             WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
             WHEN app.is_fatigued(v_seller, a.customer_id, p_now) THEN 'message_fatigue'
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
  INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, suppression_reason, queued_at, idempotency_key, next_attempt_at)
  SELECT v_seller, c.id, t.customer_id,
         CASE WHEN t.suppress IS NULL THEN 'queued' ELSE 'suppressed' END,
         t.suppress, p_now,
         'campaign:' || c.id || ':' || t.customer_id || ':initial',
         -- send-time optimization (0046): the outbox sends a queued message from next_attempt_at on
         CASE WHEN t.suppress IS NULL AND s.send_time_optimization
              THEN app.preferred_send_at(v_seller, t.customer_id, p_now) END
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
             'scheduled_for_preferred_hour', count(*) FILTER (WHERE status = 'queued' AND next_attempt_at > p_now),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;
CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(c.message, '{referral_code}', coalesce(cu.referral_code, '')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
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
DROP FUNCTION IF EXISTS app.campaign_variant(uuid, uuid);
ALTER TABLE public.campaign_logs DROP COLUMN IF EXISTS variant;
ALTER TABLE public.campaign_assignments DROP COLUMN IF EXISTS variant;
ALTER TABLE public.campaigns DROP COLUMN IF EXISTS message_b;
