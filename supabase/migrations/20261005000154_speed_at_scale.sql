-- =============================================================================
-- 20261005000154_speed_at_scale
-- Measured on a store with 20k customers, 150k invoices, 300k lines and 500
-- products (production data shape, nightly jobs run): the goal plan behind
-- «امروز» and «هدف سود» took 7.6 s, mostly two functions that recomputed a
-- year of discount response on every view although the nightly snapshot of it
-- exists (0092). Results unchanged: the _fast reader returns the same rows
-- while the snapshot still holds, else computes live as before.
-- - markdown_plan, price_increase_suggestions: product_discount_response_fast
--   instead of product_discount_response (bodies otherwise as in 0098 / 0113).
-- - goal_levers (who the tools can reach) and call_list (the home's five
--   calls): customer_rfm_fast instead of customer_rfm (0074's nightly RFM
--   snapshot, same columns; live when stale). Bodies otherwise as in 0141 / 0131.
-- - kpi_summary(as_of, days, compare): /kpi also asks for the previous period,
--   and at a past date the basket rules have no stored copy: a live year of
--   basket rules took 71 s there and the page hit its 60 s statement limit.
--   With compare = true the basket rule quality (a measure of today's model) is
--   not computed for that period; everything else is as before (0079).
-- - app.jalali_month formats the date once; app.tourist_sales decides «in
--   season» once per day of the window and joins it, instead of per invoice
--   line (150k lines × a dozen date formats: 4.5 s per tourist list). Same rows.
-- - app.price_index_rows (inflation-adjusted sales on /kpi, 0097): each
--   product's next period by lag() instead of a self-join the planner ran as a
--   nested loop (5.6 s); the same pairs and medians.
-- Down: the previous definitions.
-- =============================================================================

-- +migrate Up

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
      SELECT pr.product_id, pr.slope_lo FROM public.product_discount_response_fast(p_as_of, 365) pr WHERE pr.source = 'product'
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

CREATE OR REPLACE FUNCTION public.price_increase_suggestions(p_as_of date)
 RETURNS TABLE(product_id uuid, sku text, product_name text, price numeric, cost numeric, weekly_units numeric, source text, competitor_median numeric, proposed_price numeric, step_pct numeric, delta_np_per_week numeric, worst_case_np_per_week numeric, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (
    SELECT * FROM public.product_discount_response_fast(p_as_of, 365)
  ), comp AS (
    SELECT t.product_id, percentile_cont(0.5) WITHIN GROUP (ORDER BY t.current_price) AS med, count(*) AS n
    FROM public.competitor_tracking t
    WHERE t.status = 'active' AND t.current_price > 0 AND t.checked_at >= app.day_start(p_as_of) - interval '30 days'
    GROUP BY t.product_id
  ), base AS (
    SELECT r.product_id, r.sku, r.product_name, p.sale_price AS price, p.decision_cost AS cost, r.source,
           -- ln(1 + weekly units) at today's price, and the most price-sensitive slope (per 1% of price)
           ln(1 + r.base_weekly_units) AS y0, r.base_weekly_units AS units, greatest(r.slope, 0) AS b, greatest(r.slope_hi, 0) AS b_hi,
           c.med, c.n AS comp_n
    FROM r JOIN public.products p ON p.id = r.product_id
    LEFT JOIN comp c ON c.product_id = r.product_id
    WHERE p.is_active AND p.sale_price > 0
  ), steps AS (
    SELECT b.product_id, s.pct, round(b.price * (1 + s.pct / 100.0), -3) AS new_price,
           greatest(0, exp(b.y0 - b.b * s.pct) - 1) AS new_units, greatest(0, exp(b.y0 - b.b_hi * s.pct) - 1) AS worst_units
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15)) s(pct)
    -- no measured sensitivity (discounts added no sales) is not proof a rise costs nothing: a +5% test first
    WHERE b.source <> 'none' AND (s.pct = 5 OR b.b > 0)
  ), scored AS (
    SELECT st.*, st.new_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS dnp,
           st.worst_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS worst
    FROM steps st JOIN base b USING (product_id)
    WHERE b.med IS NULL OR st.new_price <= b.med
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, pct, new_price, new_units, dnp, worst FROM scored WHERE dnp > 0 ORDER BY product_id, (worst > 0) DESC, dnp DESC, pct
  )
  SELECT b.product_id, b.sku, b.product_name, b.price, b.cost, round(b.units, 2), b.source, round(b.med::numeric, 0),
         CASE WHEN b.price <= b.cost THEN greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) ELSE bs.new_price END,
         CASE WHEN b.price <= b.cost THEN round((greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) / b.price - 1) * 100, 1) ELSE bs.pct END,
         round(bs.dnp::numeric, 0), round(bs.worst::numeric, 0),
         CASE WHEN b.price <= b.cost THEN 'below_cost' WHEN bs.pct IS NOT NULL AND bs.worst > 0 THEN 'raise_pays' WHEN bs.pct IS NOT NULL THEN 'uncertain' WHEN b.source = 'none' THEN 'test_small_step' ELSE 'keep' END,
         jsonb_build_object(
           'model', 'weekly units after a rise of r% = exp(ln(1 + units now) - b·r) - 1, b = the measured discount response (0 if discounts did not add sales); worst case with its 95% upper bound',
           'source', b.source, 'slope_used', round(b.b::numeric, 5), 'slope_worst', round(b.b_hi::numeric, 5), 'competitors', b.comp_n,
           'rule', 'the step (+5/+10/+15%, rounded to 1,000 toman) with the largest weekly net profit gain above zero at today''s cost; +5% only without a measured positive response; never above the competitors'' median; below cost: at least cost + 5%',
           'steps', coalesce((SELECT jsonb_agg(jsonb_build_object('pct', s.pct, 'price', s.new_price, 'weekly_units', round(s.new_units::numeric, 2),
                                    'delta_np_per_week', round(s.dnp::numeric, 0), 'worst_case_np_per_week', round(s.worst::numeric, 0)) ORDER BY s.pct) FROM scored s WHERE s.product_id = b.product_id), '[]'))
  FROM base b LEFT JOIN best bs ON bs.product_id = b.product_id
  WHERE b.price <= b.cost OR bs.pct IS NOT NULL OR (b.source = 'none' AND b.units >= 1)
  ORDER BY (b.price <= b.cost) DESC, bs.dnp DESC NULLS LAST, b.sku
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  v_levers jsonb; v_dead integer; v_cash numeric;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0)
    INTO p_n, p_val, p_worst
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0;
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  r_val := round(r_due * 0.15 * v_per_order);

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'inquiries')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'inquiries')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7)),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN 'assumed' ELSE 'none' END, 'people', r_due,
                       'rate', 0.15, 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n));
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val, 'once_total', d_val,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm_fast(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  WHERE r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;

DROP FUNCTION IF EXISTS public.kpi_summary(date, integer);
CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30, p_compare boolean DEFAULT false)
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
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;  ac record;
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
  WITH x AS MATERIALIZED (SELECT * FROM public.customer_rfm_fast(p_as_of))   -- 0077: read once (it was read twice)
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM x GROUP BY segment) z) AS seg
    INTO s
    FROM x;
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

  -- 0079: acquisition cost of the period (entered spend prorated + referral rewards) and its new customers
  SELECT coalesce(sum(x.spend), 0) AS spend, coalesce(sum(x.spend_entered), 0) AS entered, coalesce(sum(x.new_customers), 0) AS news
    INTO ac FROM app.acquisition_by_channel(p_as_of - p_days, p_as_of) x;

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
      'cac', CASE WHEN ac.spend > 0 AND ac.news > 0
                  THEN app.kpi(round(ac.spend / ac.news, 0), 'toman', 'acquisition spend (entered, prorated by days, + referral rewards) / customers with a first purchase in the period',
                               jsonb_build_object('spend', ac.spend, 'spend_entered', ac.entered, 'new_customers', ac.news))
                  ELSE app.kpi_na('acquisition spend / new customers', CASE WHEN ac.spend = 0 THEN 'no acquisition spend is recorded for the period' ELSE 'no new customers in the period' END) END,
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
      -- 0154: the basket model is not recomputed for a comparison period (a live year of basket rules at a past date
      -- took over a minute on a 150k-invoice store); it is a measure of today's model, shown for the current period
      'rule_quality', CASE WHEN p_compare THEN app.kpi_na('mean lift of active basket rules', 'a measure of the current model, not compared between periods')
                      ELSE (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_active_rules(p_as_of) r) END),   -- 0077: the stored rules while current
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
REVOKE ALL ON FUNCTION public.kpi_summary(date, integer, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kpi_summary(date, integer, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION app.jalali_month(p_day date)
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN md BETWEEN '03-21' AND '04-20' THEN 1
    WHEN md BETWEEN '04-21' AND '05-21' THEN 2
    WHEN md BETWEEN '05-22' AND '06-21' THEN 3
    WHEN md BETWEEN '06-22' AND '07-22' THEN 4
    WHEN md BETWEEN '07-23' AND '08-22' THEN 5
    WHEN md BETWEEN '08-23' AND '09-22' THEN 6
    WHEN md BETWEEN '09-23' AND '10-22' THEN 7
    WHEN md BETWEEN '10-23' AND '11-21' THEN 8
    WHEN md BETWEEN '11-22' AND '12-21' THEN 9
    WHEN md >= '12-22' OR md <= '01-20' THEN 10
    WHEN md BETWEEN '01-21' AND '02-19' THEN 11
    ELSE 12 END
  FROM (SELECT to_char(p_day, 'MM-DD') AS md) x       -- 0154: the date formatted once, not once per month tested
$function$;

CREATE OR REPLACE FUNCTION app.tourist_sales(p_as_of date, p_days integer)
 RETURNS TABLE(invoice_id uuid, customer_id uuid, product_id uuid, quantity numeric, in_season boolean, basis text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(a.tourist_peak_months, '{10,11}') AS months
      FROM (SELECT app.current_seller_id() AS sid) s LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
  ), days AS MATERIALIZED (     -- 0154: in season or not, once per day of the window (it was once per invoice line)
    SELECT g::date AS day, (app.jalali_month(g::date) = ANY ((SELECT months FROM cfg)::integer[])
                            OR to_char(g::date, 'MM-DD') BETWEEN '03-21' AND '04-02') AS in_season
      FROM generate_series(p_as_of - p_days - 1, p_as_of, interval '1 day') g
  ), lines AS (
    SELECT i.id AS invoice_id, i.customer_id, it.product_id, it.quantity::numeric AS quantity, d.in_season,
           ms.market_segment = 'tourist' AS tourist
      FROM public.v_valid_invoices i
      JOIN days d ON d.day = (i.purchased_at AT TIME ZONE app.business_tz())::date
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
      LEFT JOIN public.customer_market_segments ms ON ms.seller_id = i.seller_id AND ms.customer_id = i.customer_id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - make_interval(days => p_days)
       AND i.purchased_at < app.day_start(p_as_of + 1)
  ), enough AS (SELECT count(DISTINCT customer_id) FILTER (WHERE tourist) >= 5 AS ok FROM lines)
  SELECT l.invoice_id, l.customer_id, l.product_id, l.quantity, l.in_season,
         CASE WHEN (SELECT ok FROM enough) THEN 'tourist_customers' ELSE 'tourist_months' END
    FROM lines l
   WHERE CASE WHEN (SELECT ok FROM enough) THEN l.tourist ELSE true END
$function$;

CREATE OR REPLACE FUNCTION app.price_index_rows(p_as_of date, p_periods integer DEFAULT 36)
 RETURNS TABLE (seller_id uuid, period integer, period_end date, matched integer, change numeric, to_today numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH it AS (
    SELECT i.seller_id, it.product_id, (p_as_of - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30 AS period,
           sum(it.unit_price * it.quantity) / sum(it.quantity) AS price
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE it.product_id IS NOT NULL AND it.quantity > 0 AND it.unit_price > 0
      AND i.purchased_at < (p_as_of + 1)::timestamptz AND i.purchased_at >= (p_as_of - 30 * (p_periods + 1) + 1)::timestamptz
    GROUP BY 1, 2, 3
  ), step AS (
    -- a.period (older) -> a.period - 1 (newer): ln(newer price / older price), per product. 0154: the newer period
    -- by lag() over the product's periods instead of joining the list to itself (estimated at two rows, the join
    -- ran as a nested loop: 7.6k x 7.6k on a 150k-invoice store, 5-8 s); the same pairs, so the same medians.
    SELECT x.seller_id, x.period, count(*)::integer AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY ln(x.newer_price / x.price)) AS med
    FROM (SELECT it.*, lag(it.period) OVER w AS newer_period, lag(it.price) OVER w AS newer_price
            FROM it WINDOW w AS (PARTITION BY it.seller_id, it.product_id ORDER BY it.period)) x
    WHERE x.newer_period = x.period - 1
    GROUP BY x.seller_id, x.period
  ), g AS (
    SELECT s.id AS seller_id, p.period
    FROM public.sellers s CROSS JOIN generate_series(0, p_periods) AS p(period)
  )
  SELECT g.seller_id, g.period, p_as_of - 30 * g.period, coalesce(st.n, 0),
         CASE WHEN st.n >= 3 THEN round(exp(greatest(ln(0.7), least(ln(1.5), st.med)))::numeric - 1, 4) END,
         round(exp(coalesce(sum(CASE WHEN st.n >= 3 THEN greatest(ln(0.7), least(ln(1.5), st.med)) END)
           OVER (PARTITION BY g.seller_id ORDER BY g.period ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), 0))::numeric, 4)
  FROM g LEFT JOIN step st ON st.seller_id = g.seller_id AND st.period = g.period
$function$;

-- +migrate Down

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

CREATE OR REPLACE FUNCTION public.price_increase_suggestions(p_as_of date)
 RETURNS TABLE(product_id uuid, sku text, product_name text, price numeric, cost numeric, weekly_units numeric, source text, competitor_median numeric, proposed_price numeric, step_pct numeric, delta_np_per_week numeric, worst_case_np_per_week numeric, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (
    SELECT * FROM public.product_discount_response(p_as_of, 365)
  ), comp AS (
    SELECT t.product_id, percentile_cont(0.5) WITHIN GROUP (ORDER BY t.current_price) AS med, count(*) AS n
    FROM public.competitor_tracking t
    WHERE t.status = 'active' AND t.current_price > 0 AND t.checked_at >= app.day_start(p_as_of) - interval '30 days'
    GROUP BY t.product_id
  ), base AS (
    SELECT r.product_id, r.sku, r.product_name, p.sale_price AS price, p.decision_cost AS cost, r.source,
           -- ln(1 + weekly units) at today's price, and the most price-sensitive slope (per 1% of price)
           ln(1 + r.base_weekly_units) AS y0, r.base_weekly_units AS units, greatest(r.slope, 0) AS b, greatest(r.slope_hi, 0) AS b_hi,
           c.med, c.n AS comp_n
    FROM r JOIN public.products p ON p.id = r.product_id
    LEFT JOIN comp c ON c.product_id = r.product_id
    WHERE p.is_active AND p.sale_price > 0
  ), steps AS (
    SELECT b.product_id, s.pct, round(b.price * (1 + s.pct / 100.0), -3) AS new_price,
           greatest(0, exp(b.y0 - b.b * s.pct) - 1) AS new_units, greatest(0, exp(b.y0 - b.b_hi * s.pct) - 1) AS worst_units
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15)) s(pct)
    -- no measured sensitivity (discounts added no sales) is not proof a rise costs nothing: a +5% test first
    WHERE b.source <> 'none' AND (s.pct = 5 OR b.b > 0)
  ), scored AS (
    SELECT st.*, st.new_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS dnp,
           st.worst_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS worst
    FROM steps st JOIN base b USING (product_id)
    WHERE b.med IS NULL OR st.new_price <= b.med
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, pct, new_price, new_units, dnp, worst FROM scored WHERE dnp > 0 ORDER BY product_id, (worst > 0) DESC, dnp DESC, pct
  )
  SELECT b.product_id, b.sku, b.product_name, b.price, b.cost, round(b.units, 2), b.source, round(b.med::numeric, 0),
         CASE WHEN b.price <= b.cost THEN greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) ELSE bs.new_price END,
         CASE WHEN b.price <= b.cost THEN round((greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) / b.price - 1) * 100, 1) ELSE bs.pct END,
         round(bs.dnp::numeric, 0), round(bs.worst::numeric, 0),
         CASE WHEN b.price <= b.cost THEN 'below_cost' WHEN bs.pct IS NOT NULL AND bs.worst > 0 THEN 'raise_pays' WHEN bs.pct IS NOT NULL THEN 'uncertain' WHEN b.source = 'none' THEN 'test_small_step' ELSE 'keep' END,
         jsonb_build_object(
           'model', 'weekly units after a rise of r% = exp(ln(1 + units now) - b·r) - 1, b = the measured discount response (0 if discounts did not add sales); worst case with its 95% upper bound',
           'source', b.source, 'slope_used', round(b.b::numeric, 5), 'slope_worst', round(b.b_hi::numeric, 5), 'competitors', b.comp_n,
           'rule', 'the step (+5/+10/+15%, rounded to 1,000 toman) with the largest weekly net profit gain above zero at today''s cost; +5% only without a measured positive response; never above the competitors'' median; below cost: at least cost + 5%',
           'steps', coalesce((SELECT jsonb_agg(jsonb_build_object('pct', s.pct, 'price', s.new_price, 'weekly_units', round(s.new_units::numeric, 2),
                                    'delta_np_per_week', round(s.dnp::numeric, 0), 'worst_case_np_per_week', round(s.worst::numeric, 0)) ORDER BY s.pct) FROM scored s WHERE s.product_id = b.product_id), '[]'))
  FROM base b LEFT JOIN best bs ON bs.product_id = b.product_id
  WHERE b.price <= b.cost OR bs.pct IS NOT NULL OR (b.source = 'none' AND b.units >= 1)
  ORDER BY (b.price <= b.cost) DESC, bs.dnp DESC NULLS LAST, b.sku
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  v_levers jsonb; v_dead integer; v_cash numeric;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0)
    INTO p_n, p_val, p_worst
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0;
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  r_val := round(r_due * 0.15 * v_per_order);

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'inquiries')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'inquiries')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7)),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN 'assumed' ELSE 'none' END, 'people', r_due,
                       'rate', 0.15, 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n));
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val, 'once_total', d_val,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  WHERE r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;

DROP FUNCTION IF EXISTS public.kpi_summary(date, integer, boolean);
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
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;  ac record;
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
  WITH x AS MATERIALIZED (SELECT * FROM public.customer_rfm_fast(p_as_of))   -- 0077: read once (it was read twice)
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM x GROUP BY segment) z) AS seg
    INTO s
    FROM x;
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

  -- 0079: acquisition cost of the period (entered spend prorated + referral rewards) and its new customers
  SELECT coalesce(sum(x.spend), 0) AS spend, coalesce(sum(x.spend_entered), 0) AS entered, coalesce(sum(x.new_customers), 0) AS news
    INTO ac FROM app.acquisition_by_channel(p_as_of - p_days, p_as_of) x;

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
      'cac', CASE WHEN ac.spend > 0 AND ac.news > 0
                  THEN app.kpi(round(ac.spend / ac.news, 0), 'toman', 'acquisition spend (entered, prorated by days, + referral rewards) / customers with a first purchase in the period',
                               jsonb_build_object('spend', ac.spend, 'spend_entered', ac.entered, 'new_customers', ac.news))
                  ELSE app.kpi_na('acquisition spend / new customers', CASE WHEN ac.spend = 0 THEN 'no acquisition spend is recorded for the period' ELSE 'no new customers in the period' END) END,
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
                         FROM public.market_basket_active_rules(p_as_of) r)),   -- 0077: the stored rules while current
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
REVOKE ALL ON FUNCTION public.kpi_summary(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.kpi_summary(date, integer) TO authenticated;

CREATE OR REPLACE FUNCTION app.jalali_month(p_day date)
 RETURNS integer
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN to_char(p_day, 'MM-DD') BETWEEN '03-21' AND '04-20' THEN 1
    WHEN to_char(p_day, 'MM-DD') BETWEEN '04-21' AND '05-21' THEN 2
    WHEN to_char(p_day, 'MM-DD') BETWEEN '05-22' AND '06-21' THEN 3
    WHEN to_char(p_day, 'MM-DD') BETWEEN '06-22' AND '07-22' THEN 4
    WHEN to_char(p_day, 'MM-DD') BETWEEN '07-23' AND '08-22' THEN 5
    WHEN to_char(p_day, 'MM-DD') BETWEEN '08-23' AND '09-22' THEN 6
    WHEN to_char(p_day, 'MM-DD') BETWEEN '09-23' AND '10-22' THEN 7
    WHEN to_char(p_day, 'MM-DD') BETWEEN '10-23' AND '11-21' THEN 8
    WHEN to_char(p_day, 'MM-DD') BETWEEN '11-22' AND '12-21' THEN 9
    WHEN to_char(p_day, 'MM-DD') >= '12-22' OR to_char(p_day, 'MM-DD') <= '01-20' THEN 10
    WHEN to_char(p_day, 'MM-DD') BETWEEN '01-21' AND '02-19' THEN 11
    ELSE 12 END
$function$;

CREATE OR REPLACE FUNCTION app.tourist_sales(p_as_of date, p_days integer)
 RETURNS TABLE(invoice_id uuid, customer_id uuid, product_id uuid, quantity numeric, in_season boolean, basis text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(a.tourist_peak_months, '{10,11}') AS months
      FROM (SELECT app.current_seller_id() AS sid) s LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
  ), lines AS (
    SELECT i.id AS invoice_id, i.customer_id, it.product_id, it.quantity::numeric AS quantity,
           (app.jalali_month((i.purchased_at AT TIME ZONE app.business_tz())::date) = ANY ((SELECT months FROM cfg)::integer[])
            OR to_char((i.purchased_at AT TIME ZONE app.business_tz())::date, 'MM-DD') BETWEEN '03-21' AND '04-02') AS in_season,
           ms.market_segment = 'tourist' AS tourist
      FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
      LEFT JOIN public.customer_market_segments ms ON ms.seller_id = i.seller_id AND ms.customer_id = i.customer_id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - make_interval(days => p_days)
       AND i.purchased_at < app.day_start(p_as_of + 1)
  ), enough AS (SELECT count(DISTINCT customer_id) FILTER (WHERE tourist) >= 5 AS ok FROM lines)
  SELECT l.invoice_id, l.customer_id, l.product_id, l.quantity, l.in_season,
         CASE WHEN (SELECT ok FROM enough) THEN 'tourist_customers' ELSE 'tourist_months' END
    FROM lines l
   WHERE CASE WHEN (SELECT ok FROM enough) THEN l.tourist ELSE true END
$function$;

CREATE OR REPLACE FUNCTION app.price_index_rows(p_as_of date, p_periods integer DEFAULT 36)
 RETURNS TABLE (seller_id uuid, period integer, period_end date, matched integer, change numeric, to_today numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH it AS (
    SELECT i.seller_id, it.product_id, (p_as_of - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30 AS period,
           sum(it.unit_price * it.quantity) / sum(it.quantity) AS price
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE it.product_id IS NOT NULL AND it.quantity > 0 AND it.unit_price > 0
      AND i.purchased_at < (p_as_of + 1)::timestamptz AND i.purchased_at >= (p_as_of - 30 * (p_periods + 1) + 1)::timestamptz
    GROUP BY 1, 2, 3
  ), step AS (
    -- a.period (older) -> a.period - 1 (newer): ln(newer price / older price), per product
    SELECT a.seller_id, a.period, count(*)::integer AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY ln(b.price / a.price)) AS med
    FROM it a JOIN it b ON b.seller_id = a.seller_id AND b.product_id = a.product_id AND b.period = a.period - 1
    GROUP BY a.seller_id, a.period
  ), g AS (
    SELECT s.id AS seller_id, p.period
    FROM public.sellers s CROSS JOIN generate_series(0, p_periods) AS p(period)
  )
  SELECT g.seller_id, g.period, p_as_of - 30 * g.period, coalesce(st.n, 0),
         CASE WHEN st.n >= 3 THEN round(exp(greatest(ln(0.7), least(ln(1.5), st.med)))::numeric - 1, 4) END,
         round(exp(coalesce(sum(CASE WHEN st.n >= 3 THEN greatest(ln(0.7), least(ln(1.5), st.med)) END)
           OVER (PARTITION BY g.seller_id ORDER BY g.period ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), 0))::numeric, 4)
  FROM g LEFT JOIN step st ON st.seller_id = g.seller_id AND st.period = g.period
$function$;
