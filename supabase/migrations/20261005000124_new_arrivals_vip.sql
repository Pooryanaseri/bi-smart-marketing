-- =============================================================================
-- 20261005000124_new_arrivals_vip
-- New arrivals for VIP customers first: from the products page, the store
-- picks the new products and the app prepares an SMS campaign to the VIP
-- segment; it goes out only after the owner approves it.
-- - campaigns.objective gains 'new_arrivals'.
-- - new_arrivals_campaign(product_ids, message): owner or staff prepares it
--   (1-10 active products of this store; the message is checked like every
--   campaign's: no fake urgency, scarcity or countdown, GR-05). It is the
--   ordinary campaign: audience = VIP (RFM), SMS consent, opt-outs, global
--   holdout, message fatigue, daily cap and quiet hours, a 20% control group
--   for the measured effect, 7-day window, no discount (GR-06). Whatever the
--   risk score says, it always waits for the owner ('owner_review', GR-07).
-- - app.submit_campaign_at: the approval trigger 'owner_review' for this
--   objective (the rest of the function unchanged).
-- - new_arrivals_preview(): the products added in the last 30 days and how
--   many VIP customers could be messaged now.
-- Down: drops the functions; restores the objective list (refused while such
--   campaigns exist, unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_objective_check;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_objective_check CHECK (objective = ANY (ARRAY['winback'::text, 'cross_sell'::text, 'clearance'::text,
  'retention'::text, 'onboarding'::text, 'replenishment'::text, 'cart_recovery'::text, 'inquiry_conversion'::text, 'new_arrivals'::text]));

CREATE OR REPLACE FUNCTION public.new_arrivals_preview()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT app.require_seller() AS seller, (now() AT TIME ZONE 'Asia/Tehran')::date AS today),
  vip AS (SELECT r.customer_id FROM public.customer_rfm_fast((SELECT today FROM me)) r WHERE r.segment = 'VIP')
  SELECT jsonb_build_object(
    'products', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'created_at', p.created_at,
                          'on_hand', (SELECT coalesce(sum(e.quantity), 0) FROM public.inventory_events e WHERE e.seller_id = p.seller_id AND e.product_id = p.id))
                          ORDER BY p.created_at DESC), '[]'::jsonb)
                 FROM public.products p, me WHERE p.seller_id = me.seller AND p.is_active AND p.created_at > now() - interval '30 days'),
    'vip', (SELECT count(*) FROM vip),
    'vip_reachable', (SELECT count(*) FROM vip JOIN public.customers c ON c.id = vip.customer_id
                       WHERE c.consent_sms AND NOT c.archived_for_marketing AND c.erased_at IS NULL AND coalesce(c.phone, '') <> ''
                         AND c.sms_undeliverable_at IS NULL));
$function$;
REVOKE ALL ON FUNCTION public.new_arrivals_preview() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.new_arrivals_preview() TO authenticated;

CREATE OR REPLACE FUNCTION public.new_arrivals_campaign(p_product_ids uuid[], p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_names text[]; v_id uuid; r jsonb; v_msg text := btrim(coalesce(p_message, ''));
BEGIN
  IF app.current_seller_role() IS NULL THEN RAISE EXCEPTION 'no store' USING ERRCODE = '42501'; END IF;
  IF coalesce(cardinality(p_product_ids), 0) NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION 'یک تا ده کالا انتخاب کنید.' USING ERRCODE = '22023'; END IF;
  SELECT array_agg(p.name ORDER BY p.created_at DESC) INTO v_names FROM public.products p
   WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (p_product_ids);
  IF coalesce(cardinality(v_names), 0) <> cardinality(p_product_ids) THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, 'کالاهای تازه برای مشتریان ویژه: ' || left(array_to_string(v_names, '، '), 120), 'new_arrivals',
          '{"segments": ["VIP"]}'::jsonb, jsonb_build_object('source', 'new_arrivals', 'product_ids', to_jsonb(p_product_ids)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'none', 'sms', 20, 7, 'net_profit')
  RETURNING id INTO v_id;
  -- submit adds the 'owner_review' trigger for this objective: it always waits for the owner (GR-07)
  r := public.submit_campaign(v_id);
  RETURN jsonb_build_object('campaign_id', v_id) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;
ALTER FUNCTION public.new_arrivals_campaign(uuid[], text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.new_arrivals_campaign(uuid[], text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.new_arrivals_campaign(uuid[], text) TO authenticated;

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
  FROM (
    WITH rf AS (SELECT x.seller_id, x.customer_id, x.segment, x.lifetime_orders, x.recency_days, x.evidence FROM public.customer_rfm_fast(p_as_of) x)
    SELECT * FROM rf
    UNION ALL
    -- 0088: customers named in the campaign who have not bought yet (an inquiry's prospect) are assigned as 'Prospect'
    SELECT cn.seller_id, cn.id, 'Prospect', 0, NULL::integer, '{}'::jsonb
    FROM public.customers cn
    WHERE cn.seller_id = v_seller AND cn.erased_at IS NULL AND c.inclusion_rules -> 'customer_ids' IS NOT NULL
      AND cn.id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids'))
      AND cn.id NOT IN (SELECT rf.customer_id FROM rf)
  ) r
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
      -- 0099: the number does not receive SMS (blocked advertising, invalid, repeated failure): out of both groups
      WHEN c.channel = 'sms' AND cu.sms_undeliverable_at IS NOT NULL THEN 'sms_undeliverable'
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
  IF c.incentive_type = 'discount' AND v_t > 0 THEN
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
      WHERE r.seller_id = v_seller AND c.objective <> 'inquiry_conversion'
      UNION ALL
      -- 0088: an inquiry campaign: the product's price and margin and the inquiry's organic probability, per treated person
      SELECT coalesce((sg.reason_metadata_json #>> '{discount,organic_purchase_probability}')::numeric, 0), 'inquiry',
             pr.sale_price, (pr.sale_price - pr.decision_cost) / nullif(pr.sale_price, 0)
      FROM public.smart_suggestions sg
      JOIN public.campaign_assignments a
        ON a.seller_id = sg.seller_id AND a.customer_id = sg.customer_id AND a.campaign_id = c.id AND a.group_name = 'treatment'
      JOIN public.products pr ON pr.seller_id = sg.seller_id AND pr.id = sg.product_id
      WHERE sg.seller_id = v_seller AND sg.campaign_id = c.id AND c.objective = 'inquiry_conversion'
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
  -- 0124: new arrivals to VIP customers always wait for the owner, whatever the score (the store asked for it, GR-07)
  IF c.objective = 'new_arrivals' THEN v_triggers := array_append(v_triggers, 'owner_review'); END IF;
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

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.campaigns WHERE objective = 'new_arrivals') AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'new-arrivals campaigns exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.new_arrivals_campaign(uuid[], text);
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
  FROM (
    WITH rf AS (SELECT x.seller_id, x.customer_id, x.segment, x.lifetime_orders, x.recency_days, x.evidence FROM public.customer_rfm_fast(p_as_of) x)
    SELECT * FROM rf
    UNION ALL
    -- 0088: customers named in the campaign who have not bought yet (an inquiry's prospect) are assigned as 'Prospect'
    SELECT cn.seller_id, cn.id, 'Prospect', 0, NULL::integer, '{}'::jsonb
    FROM public.customers cn
    WHERE cn.seller_id = v_seller AND cn.erased_at IS NULL AND c.inclusion_rules -> 'customer_ids' IS NOT NULL
      AND cn.id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids'))
      AND cn.id NOT IN (SELECT rf.customer_id FROM rf)
  ) r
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
      -- 0099: the number does not receive SMS (blocked advertising, invalid, repeated failure): out of both groups
      WHEN c.channel = 'sms' AND cu.sms_undeliverable_at IS NOT NULL THEN 'sms_undeliverable'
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
  IF c.incentive_type = 'discount' AND v_t > 0 THEN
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
      WHERE r.seller_id = v_seller AND c.objective <> 'inquiry_conversion'
      UNION ALL
      -- 0088: an inquiry campaign: the product's price and margin and the inquiry's organic probability, per treated person
      SELECT coalesce((sg.reason_metadata_json #>> '{discount,organic_purchase_probability}')::numeric, 0), 'inquiry',
             pr.sale_price, (pr.sale_price - pr.decision_cost) / nullif(pr.sale_price, 0)
      FROM public.smart_suggestions sg
      JOIN public.campaign_assignments a
        ON a.seller_id = sg.seller_id AND a.customer_id = sg.customer_id AND a.campaign_id = c.id AND a.group_name = 'treatment'
      JOIN public.products pr ON pr.seller_id = sg.seller_id AND pr.id = sg.product_id
      WHERE sg.seller_id = v_seller AND sg.campaign_id = c.id AND c.objective = 'inquiry_conversion'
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
DROP FUNCTION IF EXISTS public.new_arrivals_preview();
DELETE FROM public.campaigns WHERE objective = 'new_arrivals';
ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_objective_check;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_objective_check CHECK (objective = ANY (ARRAY['winback'::text, 'cross_sell'::text, 'clearance'::text,
  'retention'::text, 'onboarding'::text, 'replenishment'::text, 'cart_recovery'::text, 'inquiry_conversion'::text]));
