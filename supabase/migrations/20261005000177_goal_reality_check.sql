-- =============================================================================
-- 20261005000177_goal_reality_check
-- The goal's tools and the app's own optimism are checked against what really
-- happened (GR-09):
-- - goal_levers: a tool's weight (0176) × what it really brought ÷ what it
--   promised 90 days ago (goal_scorecard), at most 1 (realized_ratio); no
--   promise kept or nothing measured yet: unchanged.
-- - public.goal_track_record(as_of): ended goals, how many reached the app's
--   proposal of the time and the owner's target.
-- - goal_period_proposal: with 3+ ended goals that reached the app's proposal
--   less than half the time, the tools may add at most 15% (was 30%); the
--   record and cap_pct are returned for the page.
-- Down: the 0176 goal_levers and proposal; the function dropped.
-- =============================================================================

-- +migrate Up

-- the app's own record: goals whose period has ended, how many reached the app's proposal at the time and the owner's
-- target, by the valid completed net profit of their period (GR-08)
CREATE FUNCTION public.goal_track_record(p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH g AS (
    SELECT pg.proposed, pg.target_profit,
           (SELECT coalesce(sum(i.net_profit), 0) FROM public.v_valid_invoices i WHERE i.status = 'completed'
             AND i.purchased_at >= app.day_start(pg.month_start) AND i.purchased_at < app.day_start(pg.month_end + 1)) AS actual
      FROM public.profit_goals pg WHERE pg.month_end < p_as_of AND pg.horizon_months IN (1, 3, 6, 12)
  )
  SELECT jsonb_build_object('ended', count(*),
           'with_proposal', count(*) FILTER (WHERE proposed > 0),
           'reached_proposed', count(*) FILTER (WHERE proposed > 0 AND actual >= proposed),
           'reached_target', count(*) FILTER (WHERE actual >= target_profit),
           'rule', 'ended goals; reached = valid completed net profit of the period >= the app''s proposal at the time (or the target)')
    FROM g
$function$;
REVOKE ALL ON FUNCTION public.goal_track_record(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_track_record(date) TO authenticated, app_definer;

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
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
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
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0;
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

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

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := coalesce(app.current_seller_role(), '') = 'owner';
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_period_proposal(p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_days integer := p_end - p_start + 1; v_months integer; v_np90 numeric; v_daily numeric; v_run numeric; v_first timestamptz;
  v_season numeric := 1; v_season_basis text := 'flat'; v_ly numeric; v_ly_ref numeric; v_base numeric; v_cap numeric; v_extra numeric; v_sum numeric;
  v_proposed numeric; v_chunks jsonb; v_track jsonb; v_cap_pct numeric := 0.3;
BEGIN
  IF p_start IS NULL OR p_as_of IS NULL OR p_end < p_start OR v_days > 373 THEN RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023'; END IF;
  v_months := greatest(1, round(v_days / 30.44)::integer);
  v_np90 := (p_levers ->> 'profit_90')::numeric;
  v_daily := v_np90 / 90;
  v_run := round(v_daily * v_days);
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_chunks FROM generate_series(0, 2) k;
  -- last year: the same period, and the 90 days before the same date (the season's shape, only with a full year of history)
  SELECT sum(net_profit) INTO v_ly FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_end - interval '1 year')::date + 1);
  SELECT min(purchased_at) INTO v_first FROM public.v_valid_invoices WHERE status = 'completed';
  IF v_first IS NOT NULL AND v_first <= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' THEN
    SELECT sum(net_profit) INTO v_ly_ref FROM public.v_valid_invoices WHERE status = 'completed'
       AND purchased_at >= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' AND purchased_at < app.day_start((p_as_of - interval '1 year')::date + 1);
    IF coalesce(v_ly_ref, 0) > 0 AND coalesce(v_ly, 0) > 0 AND v_first <= app.day_start((p_start - interval '1 year')::date) THEN
      v_season := least(greatest((v_ly / ((p_end - p_start) + 1)) / (v_ly_ref / 90), 0.5), 2);
      v_season_basis := 'last_year';
    END IF;
  END IF;
  v_base := round(v_run * v_season);
  -- 0176: the tools as the goal counts them (by evidence, used ones only); their full potential is shown beside
  v_sum := coalesce((p_levers ->> 'counted_monthly_total')::numeric, (p_levers ->> 'monthly_total')::numeric) * v_months
         + coalesce((p_levers ->> 'counted_once_total')::numeric, (p_levers ->> 'once_total')::numeric);
  -- 0177: the app's own track record — when 3+ ended goals show its proposals reached less than half the time, the
  -- tools may add at most 15% (was 30%): the app's optimism is checked against what really happened
  v_track := public.goal_track_record(p_as_of);
  IF (v_track ->> 'with_proposal')::integer >= 3 AND (v_track ->> 'reached_proposed')::numeric / (v_track ->> 'with_proposal')::numeric < 0.5 THEN v_cap_pct := 0.15; END IF;
  v_cap := CASE WHEN v_base > 0 THEN round(v_base * v_cap_pct) END;
  v_extra := CASE WHEN v_cap IS NULL THEN v_sum ELSE least(v_sum, v_cap) END;
  v_proposed := CASE WHEN greatest(v_base, 0) + v_extra > 0 THEN greatest(round(greatest(v_base, 0) + v_extra, -5), 100000) END;
  RETURN (p_levers - 'monthly_total' - 'once_total' - 'counted_monthly_total' - 'counted_once_total') || jsonb_build_object(
    'potential_total', (p_levers ->> 'monthly_total')::numeric * v_months + (p_levers ->> 'once_total')::numeric,
    'counted_monthly_total', (p_levers ->> 'counted_monthly_total')::numeric, 'counted_once_total', (p_levers ->> 'counted_once_total')::numeric,'start', p_start, 'end', p_end, 'days', v_days, 'horizon_months', v_months,
    'run_rate', v_run, 'season_index', round(v_season, 3), 'season_basis', v_season_basis, 'baseline', v_base, 'months', v_chunks,
    'last_year', v_ly, 'levers_total', v_sum, 'monthly_total', (p_levers ->> 'monthly_total')::numeric, 'once_total', (p_levers ->> 'once_total')::numeric,
    'cap', v_cap, 'cap_pct', v_cap_pct, 'track', v_track, 'extra', v_extra, 'proposed', v_proposed,
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;

-- +migrate Down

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
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric;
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
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0;
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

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

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := coalesce(app.current_seller_role(), '') = 'owner';
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(public.goal_scorecard(p_as_of, 90) -> 'tools') t;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused,
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_period_proposal(p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_days integer := p_end - p_start + 1; v_months integer; v_np90 numeric; v_daily numeric; v_run numeric; v_first timestamptz;
  v_season numeric := 1; v_season_basis text := 'flat'; v_ly numeric; v_ly_ref numeric; v_base numeric; v_cap numeric; v_extra numeric; v_sum numeric;
  v_proposed numeric; v_chunks jsonb;
BEGIN
  IF p_start IS NULL OR p_as_of IS NULL OR p_end < p_start OR v_days > 373 THEN RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023'; END IF;
  v_months := greatest(1, round(v_days / 30.44)::integer);
  v_np90 := (p_levers ->> 'profit_90')::numeric;
  v_daily := v_np90 / 90;
  v_run := round(v_daily * v_days);
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_chunks FROM generate_series(0, 2) k;
  -- last year: the same period, and the 90 days before the same date (the season's shape, only with a full year of history)
  SELECT sum(net_profit) INTO v_ly FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_end - interval '1 year')::date + 1);
  SELECT min(purchased_at) INTO v_first FROM public.v_valid_invoices WHERE status = 'completed';
  IF v_first IS NOT NULL AND v_first <= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' THEN
    SELECT sum(net_profit) INTO v_ly_ref FROM public.v_valid_invoices WHERE status = 'completed'
       AND purchased_at >= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' AND purchased_at < app.day_start((p_as_of - interval '1 year')::date + 1);
    IF coalesce(v_ly_ref, 0) > 0 AND coalesce(v_ly, 0) > 0 AND v_first <= app.day_start((p_start - interval '1 year')::date) THEN
      v_season := least(greatest((v_ly / ((p_end - p_start) + 1)) / (v_ly_ref / 90), 0.5), 2);
      v_season_basis := 'last_year';
    END IF;
  END IF;
  v_base := round(v_run * v_season);
  -- 0176: the tools as the goal counts them (by evidence, used ones only); their full potential is shown beside
  v_sum := coalesce((p_levers ->> 'counted_monthly_total')::numeric, (p_levers ->> 'monthly_total')::numeric) * v_months
         + coalesce((p_levers ->> 'counted_once_total')::numeric, (p_levers ->> 'once_total')::numeric);
  v_cap := CASE WHEN v_base > 0 THEN round(v_base * 0.3) END;
  v_extra := CASE WHEN v_cap IS NULL THEN v_sum ELSE least(v_sum, v_cap) END;
  v_proposed := CASE WHEN greatest(v_base, 0) + v_extra > 0 THEN greatest(round(greatest(v_base, 0) + v_extra, -5), 100000) END;
  RETURN (p_levers - 'monthly_total' - 'once_total' - 'counted_monthly_total' - 'counted_once_total') || jsonb_build_object(
    'potential_total', (p_levers ->> 'monthly_total')::numeric * v_months + (p_levers ->> 'once_total')::numeric,
    'counted_monthly_total', (p_levers ->> 'counted_monthly_total')::numeric, 'counted_once_total', (p_levers ->> 'counted_once_total')::numeric,'start', p_start, 'end', p_end, 'days', v_days, 'horizon_months', v_months,
    'run_rate', v_run, 'season_index', round(v_season, 3), 'season_basis', v_season_basis, 'baseline', v_base, 'months', v_chunks,
    'last_year', v_ly, 'levers_total', v_sum, 'monthly_total', (p_levers ->> 'monthly_total')::numeric, 'once_total', (p_levers ->> 'once_total')::numeric,
    'cap', v_cap, 'extra', v_extra, 'proposed', v_proposed,
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;

DROP FUNCTION IF EXISTS public.goal_track_record(date);
