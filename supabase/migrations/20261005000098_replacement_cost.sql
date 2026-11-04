-- =============================================================================
-- 20261005000098_replacement_cost
-- Every profit gate priced a product at products.cost_price, the books'
-- weighted average of what the stock on hand cost. With prices rising, the
-- next purchase costs more: a discount that looks profitable on the old cost
-- can lose money once the shelf is refilled, and a sale price that kept up
-- with nothing goes unnoticed.
-- - products.replacement_cost (+ replacement_cost_at): what one unit costs to
--   buy today. Set from every recorded purchase (its landed unit cost, the
--   latest purchase date wins) and by the owner (set_replacement_cost; audited).
-- - products.decision_cost (generated): the greater of the average cost and
--   the replacement cost. Conservative either way: a price fall never makes a
--   discount look better than the books do.
-- - The gates read decision_cost: campaign incentive gate (inquiry products),
--   suggestions (back in stock, inquiry offer, replenishment, cross-sell),
--   markdown plan, competitor alerts (margin if matched), discount response,
--   basket rule profit. Realised profit of past invoices is unchanged (each
--   invoice item keeps the cost it was sold at).
-- - public.lagging_prices(): products whose replacement cost rose above the
--   average cost, with the margin now, the margin at replacement cost, and the
--   price that keeps today's margin (evidence, GR-09). Nothing is repriced.
-- Down: the gates read cost_price again; the columns, the trigger and the
-- functions are dropped (replacement costs entered so far are lost).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.products
  ADD COLUMN replacement_cost numeric(14,2) CONSTRAINT products_replacement_cost_check CHECK (replacement_cost >= 0),
  ADD COLUMN replacement_cost_at date,
  ADD COLUMN decision_cost numeric(14,2) GENERATED ALWAYS AS (greatest(cost_price, coalesce(replacement_cost, cost_price))) STORED;
COMMENT ON COLUMN public.products.replacement_cost IS 'what one unit costs to buy today (0098): the latest purchase or the owner''s entry';
COMMENT ON COLUMN public.products.decision_cost IS 'the cost every profit gate uses (0098): greatest(average cost, replacement cost)';
CREATE TRIGGER products_audit_replacement AFTER UPDATE OF replacement_cost ON public.products
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('product', 'seller_id', 'replacement_cost,replacement_cost_at');

-- every recorded purchase is a fresh price observation: the latest purchase date wins
CREATE OR REPLACE FUNCTION app.note_purchase_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_date date;
BEGIN
  SELECT p.purchase_date INTO v_date FROM public.acc_purchases p WHERE p.seller_id = NEW.seller_id AND p.id = NEW.purchase_id;
  UPDATE public.products SET replacement_cost = NEW.landed_cost, replacement_cost_at = v_date
   WHERE seller_id = NEW.seller_id AND id = NEW.product_id
     AND (replacement_cost_at IS NULL OR replacement_cost_at <= v_date);
  RETURN NULL;
END
$function$;
CREATE TRIGGER acc_purchase_items_note_cost AFTER INSERT ON public.acc_purchase_items
  FOR EACH ROW EXECUTE FUNCTION app.note_purchase_cost();

-- the owner's own entry (a supplier's new price list, a phone quote); NULL clears it
CREATE OR REPLACE FUNCTION public.set_replacement_cost(p_product_id uuid, p_cost numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); r record;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sets a replacement cost' USING ERRCODE = '42501';
  END IF;
  UPDATE public.products SET replacement_cost = p_cost, replacement_cost_at = CASE WHEN p_cost IS NULL THEN NULL ELSE app.acc_today() END
   WHERE seller_id = v_seller AND id = p_product_id
  RETURNING id, cost_price, replacement_cost, decision_cost INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'product not found' USING ERRCODE = 'P0002'; END IF;
  RETURN to_jsonb(r);
END
$function$;
ALTER FUNCTION public.set_replacement_cost(uuid, numeric) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_replacement_cost(uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_replacement_cost(uuid, numeric) TO authenticated;
GRANT UPDATE (replacement_cost, replacement_cost_at) ON public.products TO app_definer;

-- products whose replacement cost rose above the average cost: the margin now and at the next purchase
CREATE OR REPLACE FUNCTION public.lagging_prices()
 RETURNS TABLE (product_id uuid, sku text, product_name text, sale_price numeric, cost_price numeric, replacement_cost numeric,
                replacement_cost_at date, margin_now numeric, margin_at_replacement numeric, price_to_keep_margin numeric, below_cost boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT p.id, p.sku, p.name, p.sale_price, p.cost_price, p.replacement_cost, p.replacement_cost_at,
         round((p.sale_price - p.cost_price) / nullif(p.sale_price, 0), 4),
         round((p.sale_price - p.replacement_cost) / nullif(p.sale_price, 0), 4),
         CASE WHEN p.sale_price > p.cost_price
              THEN round(p.replacement_cost / (1 - (p.sale_price - p.cost_price) / p.sale_price), -2) END,
         p.sale_price <= p.replacement_cost
  FROM public.products p
  WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02
  ORDER BY p.sale_price <= p.replacement_cost DESC, (p.replacement_cost - p.cost_price) / nullif(p.cost_price, 0) DESC NULLS LAST
$function$;
COMMENT ON FUNCTION public.lagging_prices() IS 'products whose purchase cost rose above the average cost (0098); nothing is repriced';
REVOKE ALL ON FUNCTION public.lagging_prices() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.lagging_prices() TO authenticated;

-- every profit gate prices a product at its decision cost (GR-06)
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
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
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
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  UPDATE public.inquiries iq SET status = 'converted', converted_invoice_id = b.inv,
         bought_asked_product = EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = b.inv
                                          AND it.product_id = iq.product_id)
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.created_at - interval '1 hour'
                          AND i.purchased_at < o.created_at + interval '14 days' AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.inquiries o WHERE o.seller_id = v_seller AND o.status = 'open' AND o.customer_id IS NOT NULL) b
   WHERE iq.seller_id = v_seller AND iq.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND created_at < app.day_start(p_as_of) - interval '30 days';
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1
      FROM public.inquiries iq
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object(
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 THEN NULL ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of))
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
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
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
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
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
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

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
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
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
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
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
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
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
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
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.markdown_plan(p_as_of date)
 RETURNS TABLE(product_id uuid, sku text, product_name text, on_hand numeric, price numeric, cost numeric, source text, slope_lo numeric, stages jsonb, expected_units numeric, expected_delta_np numeric, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_maxd numeric; v_hold numeric; v_hold_set boolean;
  r record; v_left numeric; v_stage integer; v_d numeric; v_q numeric; v_q0 numeric; v_gain numeric; v_unit_hold numeric;
  v_stages jsonb; v_units numeric; v_np numeric; v_weeks_left numeric;
BEGIN
  SELECT coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) INTO v_maxd;
  SELECT a.holding_cost_pct_month INTO v_hold FROM public.analytics_settings a;
  v_hold_set := v_hold IS NOT NULL; v_hold := coalesce(v_hold, 0);
  FOR r IN
    WITH dead AS (
      SELECT i.product_id, i.on_hand, i.velocity, p.sku, p.name, p.sale_price AS price, p.decision_cost AS cost, p.category_id
      FROM public.inventory_intelligence(p_as_of) i JOIN public.products p ON p.id = i.product_id
      WHERE i.is_dead_stock AND i.on_hand > 0
    ), own AS (
      SELECT pr.product_id, pr.slope_lo FROM public.product_discount_response(p_as_of, 365) pr WHERE pr.source = 'product'
    ), cat AS (
      SELECT c.category_id, c.slope_lo FROM public.category_discount_response(p_as_of, 365) c
       WHERE c.weeks >= 12 AND c.discounted_weeks >= 4 AND c.slope_lo IS NOT NULL
    )
    SELECT d.*, coalesce(o.slope_lo, c.slope_lo) AS blo, CASE WHEN o.slope_lo IS NOT NULL THEN 'product' WHEN c.slope_lo IS NOT NULL THEN 'category' ELSE 'none' END AS src
    FROM dead d LEFT JOIN own o ON o.product_id = d.product_id LEFT JOIN cat c ON c.category_id = d.category_id
    ORDER BY d.sku
  LOOP
    v_stages := '[]'; v_units := 0; v_np := 0; v_left := r.on_hand; v_stage := 0;
    IF r.src <> 'none' AND r.price IS NOT NULL AND r.cost IS NOT NULL THEN
      v_unit_hold := r.cost * v_hold / 100 / 30.4375;      -- toman per unit and day
      FOR v_d IN SELECT d FROM generate_series(5, (floor(v_maxd / 5) * 5)::integer, 5) d LOOP
        EXIT WHEN v_left <= 0 OR v_stage >= 6;
        CONTINUE WHEN r.price * (1 - v_d / 100) < r.cost;
        v_weeks_left := 12 - 2 * v_stage;
        -- weekly units: ln(1 + u) = ln(1 + u0) + b_lo · depth, u0 = the dead product's own pace (about 0)
        v_q := least(v_left, 2 * greatest(0, exp(ln(1 + r.velocity * 7) + r.blo * v_d) - 1));
        v_q0 := least(v_left, 2 * r.velocity * 7);
        v_gain := v_q * (r.price * (1 - v_d / 100) - r.cost) + v_q * v_unit_hold * 7 * (v_weeks_left - 1)
                  - v_q0 * (r.price - r.cost);
        CONTINUE WHEN v_q <= 0 OR v_gain <= 0;
        v_stage := v_stage + 1;
        v_stages := v_stages || jsonb_build_object('stage', v_stage, 'depth_pct', v_d, 'days', 14, 'expected_units', round(v_q, 1),
                                                   'delta_net_profit', round(v_gain, 0));
        v_units := v_units + v_q; v_np := v_np + v_gain; v_left := v_left - v_q;
      END LOOP;
    END IF;
    product_id := r.product_id; sku := r.sku; product_name := r.name; on_hand := r.on_hand; price := r.price; cost := r.cost;
    source := r.src; slope_lo := round(r.blo::numeric, 5); stages := v_stages; expected_units := round(v_units, 1);
    expected_delta_np := round(v_np, 0);
    verdict := CASE WHEN r.src = 'none' THEN 'unknown_response' WHEN v_stage = 0 THEN 'no_profitable_markdown' ELSE 'plan' END;
    evidence := jsonb_build_object(
      'velocity_per_day', r.velocity, 'holding_cost_pct_month', CASE WHEN v_hold_set THEN v_hold END, 'max_discount_pct', v_maxd,
      'horizon_weeks', 12, 'stage_days', 14,
      'rule', 'a stage is planned only when its Δ net profit > 0 (GR-06): units at the conservative response × margin at that '
              'price + holding cost saved to the end of the horizon − full-price units it replaces; never below cost',
      'response', 'lower 95% bound of the discount slope: product model, else category, else no plan',
      'approval', 'a plan is a proposal: any discount still needs the owner (GR-07)');
    RETURN NEXT;
  END LOOP;
END $function$;

CREATE OR REPLACE FUNCTION public.competitor_alerts(p_as_of date)
 RETURNS TABLE(tracking_id uuid, product_id uuid, sku text, product_name text, competitor_name text, source text, our_price numeric, cost_price numeric, competitor_price numeric, previous_price numeric, gap_pct numeric, change_pct numeric, availability text, checked_at timestamp with time zone, alert text, recommendation text, margin_if_matched numeric, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT s.competitor_gap_pct FROM public.analytics_settings s), 3) AS gap,
           coalesce((SELECT s.competitor_change_pct FROM public.analytics_settings s), 5) AS chg,
           coalesce((SELECT s.competitor_stale_days FROM public.analytics_settings s), 7) AS stale_days
  ), bundles AS (
    SELECT DISTINCT bc.antecedent_product_id AS pid FROM public.bundle_candidates(p_as_of) bc
  ), t AS (
    SELECT ct.*, p.sku AS psku, p.name AS pname, p.sale_price, p.decision_cost AS pcost,
           round(100 * (p.sale_price - ct.current_price) / nullif(p.sale_price, 0), 2) AS gap,
           round(100 * (ct.current_price - ct.last_price) / nullif(ct.last_price, 0), 2) AS chg
    FROM public.competitor_tracking ct
    JOIN public.products p ON p.seller_id = ct.seller_id AND p.id = ct.product_id
    WHERE ct.status IN ('active', 'error') AND ct.current_price IS NOT NULL
  ), a AS (
    SELECT t.*, cfg.gap AS gap_t, cfg.chg AS chg_t, cfg.stale_days,
           CASE WHEN t.checked_at < app.day_start(p_as_of) - make_interval(days => cfg.stale_days) THEN 'stale'
                WHEN t.gap >= cfg.gap AND t.availability <> 'out_of_stock' THEN 'competitor_lower'
                WHEN abs(coalesce(t.chg, 0)) >= cfg.chg THEN 'significant_change'
                ELSE 'none' END AS alert
    FROM t CROSS JOIN cfg
  )
  SELECT a.id, a.product_id, a.psku, a.pname, a.competitor_name, a.source, a.sale_price, a.pcost, a.current_price, a.last_price, a.gap, a.chg,
         a.availability, a.checked_at, a.alert,
         CASE WHEN a.alert = 'stale' THEN 'refresh_price'
              WHEN a.alert = 'none' OR a.availability = 'out_of_stock' OR a.gap < a.gap_t THEN 'no_action'
              WHEN a.current_price - a.pcost <= 0 THEN 'service_perk'
              WHEN EXISTS (SELECT 1 FROM bundles b WHERE b.pid = a.product_id) THEN 'bundle'
              ELSE 'price_review' END,
         a.current_price - a.pcost,
         jsonb_build_object(
           'gap_pct', 'our price − competitor price, as % of our price (positive = competitor cheaper)',
           'thresholds', jsonb_build_object('gap_pct', a.gap_t, 'change_pct', a.chg_t, 'stale_days', a.stale_days),
           'margin_if_matched', 'competitor price − our cost: at or below 0 a price match loses money on every unit',
           'rule', 'no_action | refresh_price | service_perk | bundle | price_review; the price is never changed automatically (PDF §17)',
           'observed', jsonb_build_object('current', a.current_price, 'previous', a.last_price, 'checked_at', a.checked_at, 'availability', a.availability))
  FROM a
  ORDER BY CASE a.alert WHEN 'competitor_lower' THEN 0 WHEN 'significant_change' THEN 1 WHEN 'stale' THEN 2 ELSE 3 END, a.gap DESC NULLS LAST
$function$;

CREATE OR REPLACE FUNCTION public.product_discount_response(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(product_id uuid, sku text, product_name text, category_id uuid, weeks integer, discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, source text, base_weekly_units numeric, price numeric, cost numeric, recommended_depth_pct numeric, delta_np_per_week numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) AS maxd
  ), lines AS (
    SELECT it.product_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT * FROM (
      SELECT product_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
      FROM lines GROUP BY 1, 2) w0
    WHERE x IS NOT NULL AND wk::date - 2 >= p_as_of - p_days AND wk::date + 5 <= p_as_of
  ), st AS (
    SELECT product_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - pmx) ^ 2) AS sxx, avg(y) FILTER (WHERE x <= 0.5) AS my0
    FROM (SELECT wk.*, avg(x) OVER (PARTITION BY product_id) AS pmx FROM wk) wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (product_id) GROUP BY st.product_id, st.n, st.nd, st.mx, st.my, st.sxx, st.my0
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (product_id) GROUP BY f.product_id, f.n, f.nd, f.mx, f.my, f.sxx, f.my0, f.b
  ), cat AS MATERIALIZED (
    SELECT c.category_id, c.slope, c.slope_lo, c.slope_hi, c.weeks, c.discounted_weeks
    FROM public.category_discount_response(p_as_of, p_days) c WHERE c.weeks >= 12 AND c.discounted_weeks >= 4 AND c.slope_lo IS NOT NULL
  ), m AS (
    SELECT s.product_id, p.sku, p.name, p.category_id, s.n, s.nd, s.mx, p.sale_price AS price, p.decision_cost AS cost,
           s.b, s.sb, ct.slope AS cb, ct.slope_lo AS cb_lo, ct.slope_hi AS cb_hi,
           (s.n >= 12 AND s.nd >= 4 AND s.sb IS NOT NULL) AS own,
           CASE WHEN s.n > 2 THEN app.t_crit(1.959964, s.n - 2) END AS t
    FROM se s
    JOIN public.products p ON p.id = s.product_id
    LEFT JOIN cat ct ON ct.category_id = p.category_id
  ), mm AS (
    SELECT m.*,
           CASE WHEN m.own THEN 'product' WHEN m.cb_lo IS NOT NULL THEN 'category' ELSE 'none' END AS src,
           CASE WHEN m.own THEN m.b ELSE m.cb END AS bb,
           CASE WHEN m.own THEN m.b - m.t * m.sb ELSE m.cb_lo END AS blo,
           CASE WHEN m.own THEN m.b + m.t * m.sb ELSE m.cb_hi END AS bhi,
           -- ln(1 + weekly units) without a discount: the fit's value at 0 for the product's own model, else the product's mean
           -- in weeks without a discount (all weeks if none)
           CASE WHEN m.own THEN (SELECT f.my - f.b * f.mx FROM fit f WHERE f.product_id = m.product_id)
                ELSE coalesce((SELECT f.my0 FROM fit f WHERE f.product_id = m.product_id), (SELECT f.my FROM fit f WHERE f.product_id = m.product_id)) END AS y0
    FROM m
  ), depths AS (
    SELECT mm.product_id, d::numeric AS d,
           greatest(0, exp(mm.y0 + mm.blo * d) - 1) AS units,
           greatest(0, exp(mm.y0 + mm.blo * d) - 1) * (mm.price * (1 - d / 100.0) - mm.cost)
             - greatest(0, exp(mm.y0) - 1) * (mm.price - mm.cost) AS dnp
    FROM mm CROSS JOIN cfg CROSS JOIN generate_series(5, (floor(cfg.maxd / 5) * 5)::integer, 5) d
    WHERE mm.src <> 'none' AND mm.price IS NOT NULL AND mm.cost IS NOT NULL AND mm.price * (1 - d / 100.0) >= mm.cost
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, d, dnp FROM depths WHERE dnp > 0 ORDER BY product_id, dnp DESC, d
  )
  SELECT mm.product_id, mm.sku, mm.name, mm.category_id, mm.n, mm.nd, round(mm.mx::numeric, 2),
         round(mm.bb::numeric, 5), round(mm.blo::numeric, 5), round(mm.bhi::numeric, 5), mm.src,
         round(greatest(0, exp(mm.y0) - 1)::numeric, 2), mm.price, mm.cost,
         coalesce(bs.d, CASE WHEN mm.src <> 'none' THEN 0 END), round(bs.dnp::numeric, 0),
         CASE WHEN mm.src = 'none' THEN 'unknown' WHEN bs.d IS NOT NULL THEN 'discount_pays' ELSE 'no_profitable_discount' END,
         jsonb_build_object(
           'model', 'OLS ln(1 + weekly units) = a + b · weekly discount %; weeks with a sale only', 'source', mm.src,
           'decision_slope', 'lower 95% bound of b (conservative): discounts were not randomised',
           'rule', 'depth with the largest Δ weekly net profit > 0 (GR-06), 5% steps up to the store max, never below cost; '
                   'own model needs 12 weeks, 4 with a discount, else the category''s (same rule), else unknown',
           'max_discount_pct', (SELECT maxd FROM cfg),
           'depths', coalesce((SELECT jsonb_agg(jsonb_build_object('depth_pct', dp.d, 'units_per_week', round(dp.units::numeric, 2),
                                                                  'delta_net_profit_per_week', round(dp.dnp::numeric, 0)) ORDER BY dp.d)
                               FROM depths dp WHERE dp.product_id = mm.product_id), '[]'))
  FROM mm
  LEFT JOIN best bs ON bs.product_id = mm.product_id
  ORDER BY (bs.d IS NOT NULL) DESC, bs.dnp DESC NULLS LAST, mm.sku
$function$;

CREATE OR REPLACE FUNCTION public.basket_rule_significance(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH st AS (SELECT * FROM app.basket_stats_fast(p_as_of, 'product')   -- 0076: the nightly snapshot while current
  ), stock AS (
    SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of) GROUP BY 1
  ), demand AS (
    SELECT f.scope_id, sum(f.yhat) AS units FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.horizon_weeks <= 4
      AND f.as_of = (SELECT max(as_of) FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of)
    GROUP BY 1
  ), profit AS (
    SELECT u.product_id, u.up FROM app.basket_unit_profit(p_as_of) u   -- 0076: the nightly snapshot while current
  )
  SELECT st.ant, pa.sku, pa.name, st.con, pb.sku, pb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift,
         st.lift_lo, st.lift_hi, st.leverage, st.conviction, st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant,
         coalesce(sk.on_hand, 0),
         round(CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                    WHEN dm.units IS NULL OR dm.units <= 0 THEN 1
                    ELSE least(1, sk.on_hand / dm.units) END, 4),
         round(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0) * st.confidence
               * CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                      WHEN dm.units IS NULL OR dm.units <= 0 THEN 1 ELSE least(1, sk.on_hand / dm.units) END, 0),
         st.significant AND pa.is_active AND pb.is_active AND coalesce(sk.on_hand, 0) > 0,
         st.evidence || jsonb_build_object('consequent_active', pb.is_active, 'consequent_on_hand', coalesce(sk.on_hand, 0),
           'consequent_4w_forecast_units', round(dm.units, 1),
           'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer')
  FROM st
  JOIN public.products pa ON pa.id = st.ant
  JOIN public.products pb ON pb.id = st.con
  LEFT JOIN stock sk ON sk.product_id = st.con
  LEFT JOIN demand dm ON dm.scope_id = st.con
  LEFT JOIN profit pf ON pf.product_id = st.con
  ORDER BY (st.significant AND pb.is_active AND coalesce(sk.on_hand, 0) > 0) DESC, 27 DESC, st.p_value, pa.sku, pb.sku
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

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
             pr.sale_price, (pr.sale_price - pr.cost_price) / nullif(pr.sale_price, 0)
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
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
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
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.cost_price))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  UPDATE public.inquiries iq SET status = 'converted', converted_invoice_id = b.inv,
         bought_asked_product = EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = b.inv
                                          AND it.product_id = iq.product_id)
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.created_at - interval '1 hour'
                          AND i.purchased_at < o.created_at + interval '14 days' AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.inquiries o WHERE o.seller_id = v_seller AND o.status = 'open' AND o.customer_id IS NOT NULL) b
   WHERE iq.seller_id = v_seller AND iq.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND created_at < app.day_start(p_as_of) - interval '30 days';
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.cost_price
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.cost_price AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1
      FROM public.inquiries iq
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.cost_price
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object(
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 THEN NULL ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of))
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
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
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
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
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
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

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.cost_price
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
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
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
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
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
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
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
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
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.markdown_plan(p_as_of date)
 RETURNS TABLE(product_id uuid, sku text, product_name text, on_hand numeric, price numeric, cost numeric, source text, slope_lo numeric, stages jsonb, expected_units numeric, expected_delta_np numeric, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_maxd numeric; v_hold numeric; v_hold_set boolean;
  r record; v_left numeric; v_stage integer; v_d numeric; v_q numeric; v_q0 numeric; v_gain numeric; v_unit_hold numeric;
  v_stages jsonb; v_units numeric; v_np numeric; v_weeks_left numeric;
BEGIN
  SELECT coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) INTO v_maxd;
  SELECT a.holding_cost_pct_month INTO v_hold FROM public.analytics_settings a;
  v_hold_set := v_hold IS NOT NULL; v_hold := coalesce(v_hold, 0);
  FOR r IN
    WITH dead AS (
      SELECT i.product_id, i.on_hand, i.velocity, p.sku, p.name, p.sale_price AS price, p.cost_price AS cost, p.category_id
      FROM public.inventory_intelligence(p_as_of) i JOIN public.products p ON p.id = i.product_id
      WHERE i.is_dead_stock AND i.on_hand > 0
    ), own AS (
      SELECT pr.product_id, pr.slope_lo FROM public.product_discount_response(p_as_of, 365) pr WHERE pr.source = 'product'
    ), cat AS (
      SELECT c.category_id, c.slope_lo FROM public.category_discount_response(p_as_of, 365) c
       WHERE c.weeks >= 12 AND c.discounted_weeks >= 4 AND c.slope_lo IS NOT NULL
    )
    SELECT d.*, coalesce(o.slope_lo, c.slope_lo) AS blo, CASE WHEN o.slope_lo IS NOT NULL THEN 'product' WHEN c.slope_lo IS NOT NULL THEN 'category' ELSE 'none' END AS src
    FROM dead d LEFT JOIN own o ON o.product_id = d.product_id LEFT JOIN cat c ON c.category_id = d.category_id
    ORDER BY d.sku
  LOOP
    v_stages := '[]'; v_units := 0; v_np := 0; v_left := r.on_hand; v_stage := 0;
    IF r.src <> 'none' AND r.price IS NOT NULL AND r.cost IS NOT NULL THEN
      v_unit_hold := r.cost * v_hold / 100 / 30.4375;      -- toman per unit and day
      FOR v_d IN SELECT d FROM generate_series(5, (floor(v_maxd / 5) * 5)::integer, 5) d LOOP
        EXIT WHEN v_left <= 0 OR v_stage >= 6;
        CONTINUE WHEN r.price * (1 - v_d / 100) < r.cost;
        v_weeks_left := 12 - 2 * v_stage;
        -- weekly units: ln(1 + u) = ln(1 + u0) + b_lo · depth, u0 = the dead product's own pace (about 0)
        v_q := least(v_left, 2 * greatest(0, exp(ln(1 + r.velocity * 7) + r.blo * v_d) - 1));
        v_q0 := least(v_left, 2 * r.velocity * 7);
        v_gain := v_q * (r.price * (1 - v_d / 100) - r.cost) + v_q * v_unit_hold * 7 * (v_weeks_left - 1)
                  - v_q0 * (r.price - r.cost);
        CONTINUE WHEN v_q <= 0 OR v_gain <= 0;
        v_stage := v_stage + 1;
        v_stages := v_stages || jsonb_build_object('stage', v_stage, 'depth_pct', v_d, 'days', 14, 'expected_units', round(v_q, 1),
                                                   'delta_net_profit', round(v_gain, 0));
        v_units := v_units + v_q; v_np := v_np + v_gain; v_left := v_left - v_q;
      END LOOP;
    END IF;
    product_id := r.product_id; sku := r.sku; product_name := r.name; on_hand := r.on_hand; price := r.price; cost := r.cost;
    source := r.src; slope_lo := round(r.blo::numeric, 5); stages := v_stages; expected_units := round(v_units, 1);
    expected_delta_np := round(v_np, 0);
    verdict := CASE WHEN r.src = 'none' THEN 'unknown_response' WHEN v_stage = 0 THEN 'no_profitable_markdown' ELSE 'plan' END;
    evidence := jsonb_build_object(
      'velocity_per_day', r.velocity, 'holding_cost_pct_month', CASE WHEN v_hold_set THEN v_hold END, 'max_discount_pct', v_maxd,
      'horizon_weeks', 12, 'stage_days', 14,
      'rule', 'a stage is planned only when its Δ net profit > 0 (GR-06): units at the conservative response × margin at that '
              'price + holding cost saved to the end of the horizon − full-price units it replaces; never below cost',
      'response', 'lower 95% bound of the discount slope: product model, else category, else no plan',
      'approval', 'a plan is a proposal: any discount still needs the owner (GR-07)');
    RETURN NEXT;
  END LOOP;
END $function$;

CREATE OR REPLACE FUNCTION public.competitor_alerts(p_as_of date)
 RETURNS TABLE(tracking_id uuid, product_id uuid, sku text, product_name text, competitor_name text, source text, our_price numeric, cost_price numeric, competitor_price numeric, previous_price numeric, gap_pct numeric, change_pct numeric, availability text, checked_at timestamp with time zone, alert text, recommendation text, margin_if_matched numeric, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT s.competitor_gap_pct FROM public.analytics_settings s), 3) AS gap,
           coalesce((SELECT s.competitor_change_pct FROM public.analytics_settings s), 5) AS chg,
           coalesce((SELECT s.competitor_stale_days FROM public.analytics_settings s), 7) AS stale_days
  ), bundles AS (
    SELECT DISTINCT bc.antecedent_product_id AS pid FROM public.bundle_candidates(p_as_of) bc
  ), t AS (
    SELECT ct.*, p.sku AS psku, p.name AS pname, p.sale_price, p.cost_price AS pcost,
           round(100 * (p.sale_price - ct.current_price) / nullif(p.sale_price, 0), 2) AS gap,
           round(100 * (ct.current_price - ct.last_price) / nullif(ct.last_price, 0), 2) AS chg
    FROM public.competitor_tracking ct
    JOIN public.products p ON p.seller_id = ct.seller_id AND p.id = ct.product_id
    WHERE ct.status IN ('active', 'error') AND ct.current_price IS NOT NULL
  ), a AS (
    SELECT t.*, cfg.gap AS gap_t, cfg.chg AS chg_t, cfg.stale_days,
           CASE WHEN t.checked_at < app.day_start(p_as_of) - make_interval(days => cfg.stale_days) THEN 'stale'
                WHEN t.gap >= cfg.gap AND t.availability <> 'out_of_stock' THEN 'competitor_lower'
                WHEN abs(coalesce(t.chg, 0)) >= cfg.chg THEN 'significant_change'
                ELSE 'none' END AS alert
    FROM t CROSS JOIN cfg
  )
  SELECT a.id, a.product_id, a.psku, a.pname, a.competitor_name, a.source, a.sale_price, a.pcost, a.current_price, a.last_price, a.gap, a.chg,
         a.availability, a.checked_at, a.alert,
         CASE WHEN a.alert = 'stale' THEN 'refresh_price'
              WHEN a.alert = 'none' OR a.availability = 'out_of_stock' OR a.gap < a.gap_t THEN 'no_action'
              WHEN a.current_price - a.pcost <= 0 THEN 'service_perk'
              WHEN EXISTS (SELECT 1 FROM bundles b WHERE b.pid = a.product_id) THEN 'bundle'
              ELSE 'price_review' END,
         a.current_price - a.pcost,
         jsonb_build_object(
           'gap_pct', 'our price − competitor price, as % of our price (positive = competitor cheaper)',
           'thresholds', jsonb_build_object('gap_pct', a.gap_t, 'change_pct', a.chg_t, 'stale_days', a.stale_days),
           'margin_if_matched', 'competitor price − our cost: at or below 0 a price match loses money on every unit',
           'rule', 'no_action | refresh_price | service_perk | bundle | price_review; the price is never changed automatically (PDF §17)',
           'observed', jsonb_build_object('current', a.current_price, 'previous', a.last_price, 'checked_at', a.checked_at, 'availability', a.availability))
  FROM a
  ORDER BY CASE a.alert WHEN 'competitor_lower' THEN 0 WHEN 'significant_change' THEN 1 WHEN 'stale' THEN 2 ELSE 3 END, a.gap DESC NULLS LAST
$function$;

CREATE OR REPLACE FUNCTION public.product_discount_response(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(product_id uuid, sku text, product_name text, category_id uuid, weeks integer, discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, source text, base_weekly_units numeric, price numeric, cost numeric, recommended_depth_pct numeric, delta_np_per_week numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) AS maxd
  ), lines AS (
    SELECT it.product_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT * FROM (
      SELECT product_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
      FROM lines GROUP BY 1, 2) w0
    WHERE x IS NOT NULL AND wk::date - 2 >= p_as_of - p_days AND wk::date + 5 <= p_as_of
  ), st AS (
    SELECT product_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - pmx) ^ 2) AS sxx, avg(y) FILTER (WHERE x <= 0.5) AS my0
    FROM (SELECT wk.*, avg(x) OVER (PARTITION BY product_id) AS pmx FROM wk) wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (product_id) GROUP BY st.product_id, st.n, st.nd, st.mx, st.my, st.sxx, st.my0
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (product_id) GROUP BY f.product_id, f.n, f.nd, f.mx, f.my, f.sxx, f.my0, f.b
  ), cat AS MATERIALIZED (
    SELECT c.category_id, c.slope, c.slope_lo, c.slope_hi, c.weeks, c.discounted_weeks
    FROM public.category_discount_response(p_as_of, p_days) c WHERE c.weeks >= 12 AND c.discounted_weeks >= 4 AND c.slope_lo IS NOT NULL
  ), m AS (
    SELECT s.product_id, p.sku, p.name, p.category_id, s.n, s.nd, s.mx, p.sale_price AS price, p.cost_price AS cost,
           s.b, s.sb, ct.slope AS cb, ct.slope_lo AS cb_lo, ct.slope_hi AS cb_hi,
           (s.n >= 12 AND s.nd >= 4 AND s.sb IS NOT NULL) AS own,
           CASE WHEN s.n > 2 THEN app.t_crit(1.959964, s.n - 2) END AS t
    FROM se s
    JOIN public.products p ON p.id = s.product_id
    LEFT JOIN cat ct ON ct.category_id = p.category_id
  ), mm AS (
    SELECT m.*,
           CASE WHEN m.own THEN 'product' WHEN m.cb_lo IS NOT NULL THEN 'category' ELSE 'none' END AS src,
           CASE WHEN m.own THEN m.b ELSE m.cb END AS bb,
           CASE WHEN m.own THEN m.b - m.t * m.sb ELSE m.cb_lo END AS blo,
           CASE WHEN m.own THEN m.b + m.t * m.sb ELSE m.cb_hi END AS bhi,
           -- ln(1 + weekly units) without a discount: the fit's value at 0 for the product's own model, else the product's mean
           -- in weeks without a discount (all weeks if none)
           CASE WHEN m.own THEN (SELECT f.my - f.b * f.mx FROM fit f WHERE f.product_id = m.product_id)
                ELSE coalesce((SELECT f.my0 FROM fit f WHERE f.product_id = m.product_id), (SELECT f.my FROM fit f WHERE f.product_id = m.product_id)) END AS y0
    FROM m
  ), depths AS (
    SELECT mm.product_id, d::numeric AS d,
           greatest(0, exp(mm.y0 + mm.blo * d) - 1) AS units,
           greatest(0, exp(mm.y0 + mm.blo * d) - 1) * (mm.price * (1 - d / 100.0) - mm.cost)
             - greatest(0, exp(mm.y0) - 1) * (mm.price - mm.cost) AS dnp
    FROM mm CROSS JOIN cfg CROSS JOIN generate_series(5, (floor(cfg.maxd / 5) * 5)::integer, 5) d
    WHERE mm.src <> 'none' AND mm.price IS NOT NULL AND mm.cost IS NOT NULL AND mm.price * (1 - d / 100.0) >= mm.cost
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, d, dnp FROM depths WHERE dnp > 0 ORDER BY product_id, dnp DESC, d
  )
  SELECT mm.product_id, mm.sku, mm.name, mm.category_id, mm.n, mm.nd, round(mm.mx::numeric, 2),
         round(mm.bb::numeric, 5), round(mm.blo::numeric, 5), round(mm.bhi::numeric, 5), mm.src,
         round(greatest(0, exp(mm.y0) - 1)::numeric, 2), mm.price, mm.cost,
         coalesce(bs.d, CASE WHEN mm.src <> 'none' THEN 0 END), round(bs.dnp::numeric, 0),
         CASE WHEN mm.src = 'none' THEN 'unknown' WHEN bs.d IS NOT NULL THEN 'discount_pays' ELSE 'no_profitable_discount' END,
         jsonb_build_object(
           'model', 'OLS ln(1 + weekly units) = a + b · weekly discount %; weeks with a sale only', 'source', mm.src,
           'decision_slope', 'lower 95% bound of b (conservative): discounts were not randomised',
           'rule', 'depth with the largest Δ weekly net profit > 0 (GR-06), 5% steps up to the store max, never below cost; '
                   'own model needs 12 weeks, 4 with a discount, else the category''s (same rule), else unknown',
           'max_discount_pct', (SELECT maxd FROM cfg),
           'depths', coalesce((SELECT jsonb_agg(jsonb_build_object('depth_pct', dp.d, 'units_per_week', round(dp.units::numeric, 2),
                                                                  'delta_net_profit_per_week', round(dp.dnp::numeric, 0)) ORDER BY dp.d)
                               FROM depths dp WHERE dp.product_id = mm.product_id), '[]'))
  FROM mm
  LEFT JOIN best bs ON bs.product_id = mm.product_id
  ORDER BY (bs.d IS NOT NULL) DESC, bs.dnp DESC NULLS LAST, mm.sku
$function$;

CREATE OR REPLACE FUNCTION public.basket_rule_significance(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH st AS (SELECT * FROM app.basket_stats_fast(p_as_of, 'product')   -- 0076: the nightly snapshot while current
  ), stock AS (
    SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of) GROUP BY 1
  ), demand AS (
    SELECT f.scope_id, sum(f.yhat) AS units FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.horizon_weeks <= 4
      AND f.as_of = (SELECT max(as_of) FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of)
    GROUP BY 1
  ), profit AS (
    SELECT u.product_id, u.up FROM app.basket_unit_profit(p_as_of) u   -- 0076: the nightly snapshot while current
  )
  SELECT st.ant, pa.sku, pa.name, st.con, pb.sku, pb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift,
         st.lift_lo, st.lift_hi, st.leverage, st.conviction, st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant,
         coalesce(sk.on_hand, 0),
         round(CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                    WHEN dm.units IS NULL OR dm.units <= 0 THEN 1
                    ELSE least(1, sk.on_hand / dm.units) END, 4),
         round(coalesce(pf.up, pb.sale_price - pb.cost_price), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.cost_price), 0) * st.confidence
               * CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                      WHEN dm.units IS NULL OR dm.units <= 0 THEN 1 ELSE least(1, sk.on_hand / dm.units) END, 0),
         st.significant AND pa.is_active AND pb.is_active AND coalesce(sk.on_hand, 0) > 0,
         st.evidence || jsonb_build_object('consequent_active', pb.is_active, 'consequent_on_hand', coalesce(sk.on_hand, 0),
           'consequent_4w_forecast_units', round(dm.units, 1),
           'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer')
  FROM st
  JOIN public.products pa ON pa.id = st.ant
  JOIN public.products pb ON pb.id = st.con
  LEFT JOIN stock sk ON sk.product_id = st.con
  LEFT JOIN demand dm ON dm.scope_id = st.con
  LEFT JOIN profit pf ON pf.product_id = st.con
  ORDER BY (st.significant AND pb.is_active AND coalesce(sk.on_hand, 0) > 0) DESC, 27 DESC, st.p_value, pa.sku, pb.sku
$function$;

DROP FUNCTION IF EXISTS public.lagging_prices();
REVOKE UPDATE (replacement_cost, replacement_cost_at) ON public.products FROM app_definer;
DROP FUNCTION IF EXISTS public.set_replacement_cost(uuid, numeric);
DROP TRIGGER IF EXISTS acc_purchase_items_note_cost ON public.acc_purchase_items;
DROP FUNCTION IF EXISTS app.note_purchase_cost();
DROP TRIGGER IF EXISTS products_audit_replacement ON public.products;
ALTER TABLE public.products DROP COLUMN IF EXISTS decision_cost, DROP COLUMN IF EXISTS replacement_cost_at, DROP COLUMN IF EXISTS replacement_cost;
