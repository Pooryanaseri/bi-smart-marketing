-- =============================================================================
-- 20261005000183_support_role
-- «پشتیبان»: the app's supporter as a member of a store, added and removed by
-- the owner (team_invite / team_set_status; audited; removal ends the sessions
-- at once). What the supporter does is still to be agreed; until then the role
-- is least privilege:
-- - everything a staff member can do and see (sales, customers, products
--   without purchase prices, …);
-- - read-only, like the owner, the analysis an adviser needs:
--   app.sees_owner_views() = owner or support, used by goal_levers (the profit
--   leaks tool), goal_plan / goal_levers_keep and the basket caches (the
--   owner's copy), product_list (purchase prices), profit_leaks (without old
--   credit, from the books), system_status (without the books' items),
--   worker_stopped_minutes, team_scoreboard;
-- - NOT: approving or sending anything, discounts, prices, the profit goal,
--   settings, accounting, the audit log, billing, the team (every owner check
--   elsewhere stays `= 'owner'`, so the supporter is refused there).
-- Down: the bodies before back; refused while supporters exist (unless
-- --allow-data-loss: they are then revoked, as staff).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.seller_members DROP CONSTRAINT seller_members_role_check;
ALTER TABLE public.seller_members ADD CONSTRAINT seller_members_role_check CHECK (role IN ('owner', 'staff', 'support'));

CREATE FUNCTION app.sees_owner_views()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$ SELECT coalesce(app.current_seller_role(), '') IN ('owner', 'support') $function$;
COMMENT ON FUNCTION app.sees_owner_views() IS 'the owner, or the store''s supporter (0183): reads the owner''s analysis; decides nothing';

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
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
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

CREATE OR REPLACE FUNCTION public.goal_plan(p_as_of date, p_periods jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
DECLARE v_levers jsonb; v_out jsonb := '[]';  x jsonb;
BEGIN
  IF jsonb_typeof(p_periods) <> 'array' OR jsonb_array_length(p_periods) > 4 THEN RAISE EXCEPTION 'invalid periods' USING ERRCODE = '22023'; END IF;
  SELECT c.levers INTO v_levers FROM public.goal_levers_cache c
   WHERE c.as_of = p_as_of AND c.role = CASE WHEN app.sees_owner_views() THEN 'owner' ELSE 'staff' END
     AND c.computed_at > now() - interval '30 minutes';
  IF v_levers IS NULL THEN
    v_levers := public.goal_levers(p_as_of);
    PERFORM app.goal_levers_keep(p_as_of, v_levers);
  END IF;
  FOR x IN SELECT * FROM jsonb_array_elements(p_periods) LOOP
    v_out := v_out || jsonb_build_array(public.goal_period_status((x ->> 'horizon')::integer, (x ->> 'start')::date, (x ->> 'end')::date, p_as_of, v_levers));
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'periods', v_out);
END
$function$;

CREATE OR REPLACE FUNCTION app.goal_levers_keep(p_as_of date, p_levers jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_role text := CASE WHEN app.sees_owner_views() THEN 'owner' ELSE 'staff' END;
BEGIN
  INSERT INTO public.goal_levers_cache (seller_id, role, as_of, levers, computed_at) VALUES (v_seller, v_role, p_as_of, p_levers, now())
  ON CONFLICT (seller_id, role, as_of) DO UPDATE SET levers = EXCLUDED.levers, computed_at = EXCLUDED.computed_at;
  DELETE FROM public.goal_levers_cache WHERE seller_id = v_seller AND as_of < p_as_of - 2;
END
$function$;

CREATE OR REPLACE FUNCTION app.basket_stats_fast(p_as_of date, p_level text)
 RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id(); v_snap public.basket_snapshots%ROWTYPE; v_role text; v_kept public.basket_stats_cache%ROWTYPE; v_stats jsonb;
BEGIN
  IF v_seller IS NOT NULL AND p_level IN ('product', 'category') THEN
    SELECT * INTO v_snap FROM public.basket_snapshots b WHERE b.seller_id = v_seller AND b.as_of = p_as_of;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_snap.computed_at, p_level = 'category') THEN
      RETURN QUERY SELECT * FROM jsonb_to_recordset(CASE p_level WHEN 'category' THEN v_snap.category_stats ELSE v_snap.product_stats END)
        AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
      RETURN;
    END IF;
    -- 0161: no current nightly copy -> the copy this store, role and date computed live, while its sales are unchanged
    -- (the nightly rule, app.sales_snapshot_current); else computed now and kept (the /basket page asks twice per view)
    v_role := CASE WHEN app.sees_owner_views() THEN 'owner' ELSE 'staff' END;
    SELECT * INTO v_kept FROM public.basket_stats_cache k
     WHERE k.seller_id = v_seller AND k.as_of = p_as_of AND k.level = p_level AND k.role = v_role;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_kept.computed_at, p_level = 'category') THEN
      RETURN QUERY SELECT * FROM jsonb_to_recordset(v_kept.stats) AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
      RETURN;
    END IF;
    v_stats := coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, p_level) s), '[]');
    -- kept only where it may be: not in a read-only transaction, not by a caller without the right (a definer job)
    IF current_setting('transaction_read_only') <> 'on' AND has_function_privilege('app.basket_stats_keep(date, text, jsonb)', 'EXECUTE') THEN
      PERFORM app.basket_stats_keep(p_as_of, p_level, v_stats);
    END IF;
    RETURN QUERY SELECT * FROM jsonb_to_recordset(v_stats) AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM app.basket_stats(p_as_of, p_level);
END $function$;

CREATE OR REPLACE FUNCTION app.basket_stats_keep(p_as_of date, p_level text, p_stats jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_role text := CASE WHEN app.sees_owner_views() THEN 'owner' ELSE 'staff' END;
BEGIN
  INSERT INTO public.basket_stats_cache (seller_id, as_of, level, role, stats, computed_at) VALUES (v_seller, p_as_of, p_level, v_role, p_stats, now())
  ON CONFLICT (seller_id, as_of, level, role) DO UPDATE SET stats = EXCLUDED.stats, computed_at = EXCLUDED.computed_at;
  DELETE FROM public.basket_stats_cache WHERE seller_id = v_seller AND as_of < p_as_of - 2;
END
$function$;

CREATE OR REPLACE FUNCTION public.profit_leaks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date := p_as_of - 29; v_stale jsonb; v_loss jsonb; v_disc jsonb; v_credit jsonb;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه (و پشتیبانش) نشتی سود را می‌بیند.' USING ERRCODE = '42501'; END IF;

  WITH sold AS (
    SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
     WHERE i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
     GROUP BY 1
  ), s AS (
    SELECT l.product_name, l.sku, l.sale_price, l.cost_price, l.replacement_cost, l.below_cost, l.price_to_keep_margin, sold.units,
           round((l.replacement_cost - l.cost_price) * sold.units) AS amount
      FROM public.lagging_prices() l JOIN sold ON sold.product_id = l.product_id
     WHERE l.replacement_cost > l.cost_price AND sold.units > 0
  )
  SELECT jsonb_build_object('key', 'stale_prices', 'amount', coalesce(sum(amount), 0), 'count', count(*),
           'below_cost', count(*) FILTER (WHERE below_cost),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product_name, 'sku', x.sku, 'price', x.sale_price,
              'new_cost', x.replacement_cost, 'price_to_keep_margin', x.price_to_keep_margin, 'units', x.units, 'amount', x.amount, 'below_cost', x.below_cost)
              ORDER BY x.amount DESC) FROM (SELECT * FROM s ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', '(purchase price now − cost on the books) × units sold in 30 days', 'link', '/pricing#lag-h')
    INTO v_stale FROM s;

  WITH l AS (
    SELECT p.name AS product, it.net_profit, it.quantity FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     WHERE it.net_profit < 0 AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), byp AS (SELECT product, sum(-net_profit) AS amount, sum(quantity) AS units, count(*) AS lines FROM l GROUP BY 1)
  SELECT jsonb_build_object('key', 'loss_lines', 'amount', coalesce(round(sum(amount)), 0), 'count', coalesce(sum(lines), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product, 'units', x.units, 'amount', round(x.amount)) ORDER BY x.amount DESC)
             FROM (SELECT * FROM byp ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', 'lines of valid invoices with net profit below zero, 30 days', 'link', '/products')
    INTO v_loss FROM byp;

  WITH b AS (SELECT * FROM public.team_scoreboard(v_from, p_as_of) WHERE user_id IS NOT NULL),
  st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b),
  hi AS (
    SELECT b.*, st.share AS store_share, round((b.discount_share - st.share) * (b.revenue + b.manual_discount)) AS excess
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03
  )
  SELECT jsonb_build_object('key', 'manual_discounts', 'amount', coalesce(sum(excess), 0), 'count', count(*),
           'store_share', (SELECT round(share, 4) FROM st),
           'examples', coalesce(jsonb_agg(jsonb_build_object('member', coalesce(display_name, CASE WHEN role = 'owner' THEN 'مالک' ELSE 'کارمند' END),
              'discount', manual_discount, 'share', discount_share, 'excess', excess) ORDER BY excess DESC), '[]'),
           'rule', 'members whose hand-given discounts are over twice the store''s share and over 3% of their gross: the part above the store''s share',
           'link', '/goal#team-h')
    INTO v_disc FROM hi;

  -- 0183: old credit comes from the books, which are the owner's: the supporter sees it empty, marked so
  IF app.current_seller_role() = 'owner' THEN
    WITH c AS (SELECT * FROM public.credit_cost(p_as_of, NULL) WHERE receivable > 0 AND receivable_age_days > 30)
    SELECT jsonb_build_object('key', 'credit', 'amount', coalesce(round(sum(receivable_value_lost)), 0), 'count', count(*),
             'cash', coalesce(round(sum(receivable)), 0),
             'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('customer', x.customer_name, 'receivable', round(x.receivable), 'days', round(x.receivable_age_days)) ORDER BY x.receivable DESC)
               FROM (SELECT * FROM c ORDER BY receivable DESC LIMIT 3) x), '[]'),
             'rule', 'unpaid customer balances older than 30 days; amount = what the wait already cost at the store''s monthly rate',
             'link', '/accounting?tab=reports')
      INTO v_credit FROM c;
  ELSE
    v_credit := jsonb_build_object('key', 'credit', 'amount', 0, 'count', 0, 'cash', 0, 'examples', '[]'::jsonb, 'owner_only', true,
                                   'rule', 'from the books: the owner''s only', 'link', NULL);
  END IF;

  RETURN jsonb_build_object('as_of', p_as_of, 'from', v_from,
    'leaks', jsonb_build_array(v_stale, v_loss, v_disc, v_credit),
    'total', (v_stale ->> 'amount')::numeric + (v_loss ->> 'amount')::numeric + (v_disc ->> 'amount')::numeric + (v_credit ->> 'amount')::numeric);
END
$function$;

CREATE OR REPLACE FUNCTION public.product_list(p_q text DEFAULT NULL, p_include_inactive boolean DEFAULT false)
 RETURNS TABLE (id uuid, sku text, name text, category text, sale_price numeric, cost_price numeric, is_active boolean,
                on_hand integer, sold_30d integer, last_sold_at timestamptz, reorder_point integer, target_stock integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT app.require_seller() AS seller, app.sees_owner_views() AS owner),
  stock AS (SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e, me WHERE e.seller_id = me.seller GROUP BY 1),
  sold AS (SELECT ii.product_id, sum(ii.quantity) FILTER (WHERE v.purchased_at > now() - interval '30 days')::integer AS n30, max(v.purchased_at) AS last_at
             FROM public.invoice_items ii JOIN public.v_valid_invoices v ON v.id = ii.invoice_id, me
            WHERE ii.seller_id = me.seller GROUP BY 1)
  SELECT p.id, p.sku, p.name, c.name, p.sale_price, CASE WHEN me.owner THEN p.cost_price END, p.is_active,
         coalesce(stock.on_hand, 0), coalesce(sold.n30, 0), sold.last_at, p.reorder_point, p.target_stock
  FROM public.products p CROSS JOIN me
  LEFT JOIN public.product_categories c ON c.seller_id = p.seller_id AND c.id = p.category_id
  LEFT JOIN stock ON stock.product_id = p.id LEFT JOIN sold ON sold.product_id = p.id
  WHERE p.seller_id = me.seller AND (p_include_inactive OR p.is_active)
    AND (nullif(btrim(p_q), '') IS NULL OR p.name ILIKE '%' || btrim(p_q) || '%' OR p.sku ILIKE '%' || btrim(p_q) || '%')
  ORDER BY p.is_active DESC, coalesce(sold.n30, 0) DESC, p.name
  LIMIT 1000
$function$;

CREATE OR REPLACE FUNCTION public.system_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE;
BEGIN
  IF NOT app.sees_owner_views() THEN
    RAISE EXCEPTION 'only the owner sees the system status' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  RETURN jsonb_build_object(
    'worker_stale_after', app.worker_stale_after(),
    'sms_credit', app.sms_credit_state(now()),
    'worker_minutes', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'jobs', coalesce((
      SELECT jsonb_agg(jsonb_build_object('job', l.job, 'slot', l.slot, 'status', l.status, 'attempts', l.attempts,
               'started_at', l.started_at, 'finished_at', l.finished_at,
               'last_success_at', (SELECT max(x.finished_at) FROM public.scheduler_runs x WHERE x.job = l.job AND x.status = 'succeeded')) ORDER BY l.job)
        FROM (SELECT DISTINCT ON (r.job) r.job, r.slot, r.status, r.attempts, r.started_at, r.finished_at
                FROM public.scheduler_runs r WHERE r.job <> '_worker' ORDER BY r.job, r.started_at DESC) l), '[]'::jsonb),
    'health', public.ops_health(now()),
    'pending', public.pending_decisions_summary(),
    -- 0183: the books are the owner's: the supporter gets none of them
    'books', CASE WHEN app.current_seller_role() = 'owner' THEN app.acc_digest_items(v_seller, (now() AT TIME ZONE app.business_tz())::date) ELSE '{}'::jsonb END,
    'last_sale_at', (SELECT max(i.created_at) FROM public.invoices i WHERE i.seller_id = v_seller),
    'messaging_enabled', coalesce(s.messaging_enabled, false),
    'owner_notify_enabled', coalesce(s.owner_notify_enabled AND s.owner_notify_phone IS NOT NULL, false));
END $function$;

CREATE OR REPLACE FUNCTION public.worker_stopped_minutes()
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT m FROM (SELECT round((extract(epoch FROM now() - max(r.finished_at)) / 60)::numeric) AS m
                   FROM public.scheduler_runs r WHERE r.job = '_worker') x
   WHERE app.sees_owner_views() AND x.m > app.worker_stale_after()
$function$;

CREATE OR REPLACE FUNCTION public.team_scoreboard(p_from date, p_to date)
 RETURNS TABLE(user_id uuid, display_name text, role text, is_me boolean, invoices integer, revenue numeric, net_profit numeric,
               profit_share numeric, avg_invoice numeric, identified_share numeric, addons_shown integer, addons_accepted integer,
               manual_discount numeric, discount_share numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH inv AS (
    SELECT i.id, i.customer_id, i.total_amount, i.net_profit, i.discount_amount,
           CASE WHEN m.user_id IS NOT NULL THEN r.recorded_by END AS member
      FROM public.v_valid_invoices i
      JOIN public.invoices r ON r.seller_id = i.seller_id AND r.id = i.id          -- the view predates recorded_by
      LEFT JOIN public.seller_members m ON m.seller_id = r.seller_id AND m.user_id = r.recorded_by
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_from) AND i.purchased_at < app.day_start(p_to + 1)
  ), lines AS (    -- discounts given on the lines by hand (the invoice's own discount is counted once, above)
    SELECT it.invoice_id, sum(it.discount_amount) AS d FROM public.invoice_items it WHERE it.invoice_id IN (SELECT id FROM inv) GROUP BY 1
  ), ad AS (
    SELECT a.invoice_id, count(*) AS shown, count(*) FILTER (WHERE a.accepted) AS accepted FROM public.till_addons a
     WHERE a.invoice_id IN (SELECT id FROM inv) GROUP BY 1
  ), per AS (
    SELECT inv.member, count(*)::integer AS invoices, sum(inv.total_amount) AS revenue, sum(inv.net_profit) AS net_profit,
           count(*) FILTER (WHERE inv.customer_id IS NOT NULL)::numeric / count(*) AS identified,
           coalesce(sum(ad.shown), 0)::integer AS shown, coalesce(sum(ad.accepted), 0)::integer AS accepted,
           sum(inv.discount_amount + coalesce(lines.d, 0)) AS discount
      FROM inv LEFT JOIN lines ON lines.invoice_id = inv.id LEFT JOIN ad ON ad.invoice_id = inv.id
     GROUP BY inv.member
  ), tot AS (SELECT sum(net_profit) AS np FROM per)
  SELECT per.member, m.display_name, m.role, per.member = app.current_user_id(), per.invoices, round(per.revenue), round(per.net_profit),
         CASE WHEN tot.np > 0 THEN round(per.net_profit / tot.np, 4) END, round(per.revenue / per.invoices), round(per.identified, 4),
         per.shown, per.accepted, round(per.discount), CASE WHEN per.revenue > 0 THEN round(per.discount / (per.revenue + per.discount), 4) END
    FROM per CROSS JOIN tot
    LEFT JOIN public.seller_members m ON m.seller_id = app.current_seller_id() AND m.user_id = per.member
   WHERE app.sees_owner_views() OR per.member = app.current_user_id()
   ORDER BY per.member IS NULL, per.net_profit DESC
$function$;

CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff', 'support') THEN RAISE EXCEPTION 'نقش باید «مالک»، «کارمند» یا «پشتیبان» باشد.' USING ERRCODE = '22023'; END IF;
  -- an email or a mobile number (0120)
  IF position('@' IN coalesce(v_email, '')) > 0 THEN
    IF v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' OR length(v_email) > 254 THEN
      RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  ELSIF app.normalize_phone(v_email) IS NOT NULL THEN
    INSERT INTO public.local_users (phone) VALUES (app.normalize_phone(v_email)) ON CONFLICT (phone) DO NOTHING;
  ELSE
    RAISE EXCEPTION 'ایمیل یا شماره همراه درست نیست.' USING ERRCODE = '22023';
  END IF;
  v_user := app.local_user_by(v_email);
  IF v_user = app.current_user_id() THEN
    RAISE EXCEPTION 'نقش خودتان را از اینجا نمی‌توانید تغییر دهید.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_user, p_role, 'active',
          NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
  ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active';
  PERFORM app.audit_append(v_seller, 'team.invited', 'team', v_user, NULL, jsonb_build_object('role', p_role));
  RETURN v_user;
END
$function$;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.seller_members WHERE role = 'support') THEN
    IF coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
      RAISE EXCEPTION 'supporters exist; revert with --allow-data-loss to revoke them';
    END IF;
    UPDATE public.seller_members SET role = 'staff', status = 'revoked', is_default = false WHERE role = 'support';
  END IF;
END $$;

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

CREATE OR REPLACE FUNCTION public.goal_plan(p_as_of date, p_periods jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
DECLARE v_levers jsonb; v_out jsonb := '[]';  x jsonb;
BEGIN
  IF jsonb_typeof(p_periods) <> 'array' OR jsonb_array_length(p_periods) > 4 THEN RAISE EXCEPTION 'invalid periods' USING ERRCODE = '22023'; END IF;
  SELECT c.levers INTO v_levers FROM public.goal_levers_cache c
   WHERE c.as_of = p_as_of AND c.role = CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END
     AND c.computed_at > now() - interval '30 minutes';
  IF v_levers IS NULL THEN
    v_levers := public.goal_levers(p_as_of);
    PERFORM app.goal_levers_keep(p_as_of, v_levers);
  END IF;
  FOR x IN SELECT * FROM jsonb_array_elements(p_periods) LOOP
    v_out := v_out || jsonb_build_array(public.goal_period_status((x ->> 'horizon')::integer, (x ->> 'start')::date, (x ->> 'end')::date, p_as_of, v_levers));
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'periods', v_out);
END
$function$;

CREATE OR REPLACE FUNCTION app.goal_levers_keep(p_as_of date, p_levers jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_role text := CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END;
BEGIN
  INSERT INTO public.goal_levers_cache (seller_id, role, as_of, levers, computed_at) VALUES (v_seller, v_role, p_as_of, p_levers, now())
  ON CONFLICT (seller_id, role, as_of) DO UPDATE SET levers = EXCLUDED.levers, computed_at = EXCLUDED.computed_at;
  DELETE FROM public.goal_levers_cache WHERE seller_id = v_seller AND as_of < p_as_of - 2;
END
$function$;

CREATE OR REPLACE FUNCTION app.basket_stats_fast(p_as_of date, p_level text)
 RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id(); v_snap public.basket_snapshots%ROWTYPE; v_role text; v_kept public.basket_stats_cache%ROWTYPE; v_stats jsonb;
BEGIN
  IF v_seller IS NOT NULL AND p_level IN ('product', 'category') THEN
    SELECT * INTO v_snap FROM public.basket_snapshots b WHERE b.seller_id = v_seller AND b.as_of = p_as_of;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_snap.computed_at, p_level = 'category') THEN
      RETURN QUERY SELECT * FROM jsonb_to_recordset(CASE p_level WHEN 'category' THEN v_snap.category_stats ELSE v_snap.product_stats END)
        AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
      RETURN;
    END IF;
    -- 0161: no current nightly copy -> the copy this store, role and date computed live, while its sales are unchanged
    -- (the nightly rule, app.sales_snapshot_current); else computed now and kept (the /basket page asks twice per view)
    v_role := CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END;
    SELECT * INTO v_kept FROM public.basket_stats_cache k
     WHERE k.seller_id = v_seller AND k.as_of = p_as_of AND k.level = p_level AND k.role = v_role;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_kept.computed_at, p_level = 'category') THEN
      RETURN QUERY SELECT * FROM jsonb_to_recordset(v_kept.stats) AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
      RETURN;
    END IF;
    v_stats := coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, p_level) s), '[]');
    -- kept only where it may be: not in a read-only transaction, not by a caller without the right (a definer job)
    IF current_setting('transaction_read_only') <> 'on' AND has_function_privilege('app.basket_stats_keep(date, text, jsonb)', 'EXECUTE') THEN
      PERFORM app.basket_stats_keep(p_as_of, p_level, v_stats);
    END IF;
    RETURN QUERY SELECT * FROM jsonb_to_recordset(v_stats) AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM app.basket_stats(p_as_of, p_level);
END $function$;

CREATE OR REPLACE FUNCTION app.basket_stats_keep(p_as_of date, p_level text, p_stats jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_role text := CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END;
BEGIN
  INSERT INTO public.basket_stats_cache (seller_id, as_of, level, role, stats, computed_at) VALUES (v_seller, p_as_of, p_level, v_role, p_stats, now())
  ON CONFLICT (seller_id, as_of, level, role) DO UPDATE SET stats = EXCLUDED.stats, computed_at = EXCLUDED.computed_at;
  DELETE FROM public.basket_stats_cache WHERE seller_id = v_seller AND as_of < p_as_of - 2;
END
$function$;

CREATE OR REPLACE FUNCTION public.profit_leaks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date := p_as_of - 29; v_stale jsonb; v_loss jsonb; v_disc jsonb; v_credit jsonb;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه نشتی سود را می‌بیند.' USING ERRCODE = '42501'; END IF;

  WITH sold AS (
    SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
     WHERE i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
     GROUP BY 1
  ), s AS (
    SELECT l.product_name, l.sku, l.sale_price, l.cost_price, l.replacement_cost, l.below_cost, l.price_to_keep_margin, sold.units,
           round((l.replacement_cost - l.cost_price) * sold.units) AS amount
      FROM public.lagging_prices() l JOIN sold ON sold.product_id = l.product_id
     WHERE l.replacement_cost > l.cost_price AND sold.units > 0
  )
  SELECT jsonb_build_object('key', 'stale_prices', 'amount', coalesce(sum(amount), 0), 'count', count(*),
           'below_cost', count(*) FILTER (WHERE below_cost),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product_name, 'sku', x.sku, 'price', x.sale_price,
              'new_cost', x.replacement_cost, 'price_to_keep_margin', x.price_to_keep_margin, 'units', x.units, 'amount', x.amount, 'below_cost', x.below_cost)
              ORDER BY x.amount DESC) FROM (SELECT * FROM s ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', '(purchase price now − cost on the books) × units sold in 30 days', 'link', '/pricing#lag-h')
    INTO v_stale FROM s;

  WITH l AS (
    SELECT p.name AS product, it.net_profit, it.quantity FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     WHERE it.net_profit < 0 AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), byp AS (SELECT product, sum(-net_profit) AS amount, sum(quantity) AS units, count(*) AS lines FROM l GROUP BY 1)
  SELECT jsonb_build_object('key', 'loss_lines', 'amount', coalesce(round(sum(amount)), 0), 'count', coalesce(sum(lines), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product, 'units', x.units, 'amount', round(x.amount)) ORDER BY x.amount DESC)
             FROM (SELECT * FROM byp ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', 'lines of valid invoices with net profit below zero, 30 days', 'link', '/products')
    INTO v_loss FROM byp;

  WITH b AS (SELECT * FROM public.team_scoreboard(v_from, p_as_of) WHERE user_id IS NOT NULL),
  st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b),
  hi AS (
    SELECT b.*, st.share AS store_share, round((b.discount_share - st.share) * (b.revenue + b.manual_discount)) AS excess
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03
  )
  SELECT jsonb_build_object('key', 'manual_discounts', 'amount', coalesce(sum(excess), 0), 'count', count(*),
           'store_share', (SELECT round(share, 4) FROM st),
           'examples', coalesce(jsonb_agg(jsonb_build_object('member', coalesce(display_name, CASE WHEN role = 'owner' THEN 'مالک' ELSE 'کارمند' END),
              'discount', manual_discount, 'share', discount_share, 'excess', excess) ORDER BY excess DESC), '[]'),
           'rule', 'members whose hand-given discounts are over twice the store''s share and over 3% of their gross: the part above the store''s share',
           'link', '/goal#team-h')
    INTO v_disc FROM hi;

  WITH c AS (SELECT * FROM public.credit_cost(p_as_of, NULL) WHERE receivable > 0 AND receivable_age_days > 30)
  SELECT jsonb_build_object('key', 'credit', 'amount', coalesce(round(sum(receivable_value_lost)), 0), 'count', count(*),
           'cash', coalesce(round(sum(receivable)), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('customer', x.customer_name, 'receivable', round(x.receivable), 'days', round(x.receivable_age_days)) ORDER BY x.receivable DESC)
             FROM (SELECT * FROM c ORDER BY receivable DESC LIMIT 3) x), '[]'),
           'rule', 'unpaid customer balances older than 30 days; amount = what the wait already cost at the store''s monthly rate',
           'link', '/accounting?tab=reports')
    INTO v_credit FROM c;

  RETURN jsonb_build_object('as_of', p_as_of, 'from', v_from,
    'leaks', jsonb_build_array(v_stale, v_loss, v_disc, v_credit),
    'total', (v_stale ->> 'amount')::numeric + (v_loss ->> 'amount')::numeric + (v_disc ->> 'amount')::numeric + (v_credit ->> 'amount')::numeric);
END
$function$;

CREATE OR REPLACE FUNCTION public.product_list(p_q text DEFAULT NULL, p_include_inactive boolean DEFAULT false)
 RETURNS TABLE (id uuid, sku text, name text, category text, sale_price numeric, cost_price numeric, is_active boolean,
                on_hand integer, sold_30d integer, last_sold_at timestamptz, reorder_point integer, target_stock integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT app.require_seller() AS seller, coalesce(app.current_seller_role(), '') = 'owner' AS owner),
  stock AS (SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e, me WHERE e.seller_id = me.seller GROUP BY 1),
  sold AS (SELECT ii.product_id, sum(ii.quantity) FILTER (WHERE v.purchased_at > now() - interval '30 days')::integer AS n30, max(v.purchased_at) AS last_at
             FROM public.invoice_items ii JOIN public.v_valid_invoices v ON v.id = ii.invoice_id, me
            WHERE ii.seller_id = me.seller GROUP BY 1)
  SELECT p.id, p.sku, p.name, c.name, p.sale_price, CASE WHEN me.owner THEN p.cost_price END, p.is_active,
         coalesce(stock.on_hand, 0), coalesce(sold.n30, 0), sold.last_at, p.reorder_point, p.target_stock
  FROM public.products p CROSS JOIN me
  LEFT JOIN public.product_categories c ON c.seller_id = p.seller_id AND c.id = p.category_id
  LEFT JOIN stock ON stock.product_id = p.id LEFT JOIN sold ON sold.product_id = p.id
  WHERE p.seller_id = me.seller AND (p_include_inactive OR p.is_active)
    AND (nullif(btrim(p_q), '') IS NULL OR p.name ILIKE '%' || btrim(p_q) || '%' OR p.sku ILIKE '%' || btrim(p_q) || '%')
  ORDER BY p.is_active DESC, coalesce(sold.n30, 0) DESC, p.name
  LIMIT 1000
$function$;

CREATE OR REPLACE FUNCTION public.system_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sees the system status' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  RETURN jsonb_build_object(
    'worker_stale_after', app.worker_stale_after(),
    'sms_credit', app.sms_credit_state(now()),
    'worker_minutes', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'jobs', coalesce((
      SELECT jsonb_agg(jsonb_build_object('job', l.job, 'slot', l.slot, 'status', l.status, 'attempts', l.attempts,
               'started_at', l.started_at, 'finished_at', l.finished_at,
               'last_success_at', (SELECT max(x.finished_at) FROM public.scheduler_runs x WHERE x.job = l.job AND x.status = 'succeeded')) ORDER BY l.job)
        FROM (SELECT DISTINCT ON (r.job) r.job, r.slot, r.status, r.attempts, r.started_at, r.finished_at
                FROM public.scheduler_runs r WHERE r.job <> '_worker' ORDER BY r.job, r.started_at DESC) l), '[]'::jsonb),
    'health', public.ops_health(now()),
    'pending', public.pending_decisions_summary(),
    'books', app.acc_digest_items(v_seller, (now() AT TIME ZONE app.business_tz())::date),
    'last_sale_at', (SELECT max(i.created_at) FROM public.invoices i WHERE i.seller_id = v_seller),
    'messaging_enabled', coalesce(s.messaging_enabled, false),
    'owner_notify_enabled', coalesce(s.owner_notify_enabled AND s.owner_notify_phone IS NOT NULL, false));
END $function$;

CREATE OR REPLACE FUNCTION public.worker_stopped_minutes()
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT m FROM (SELECT round((extract(epoch FROM now() - max(r.finished_at)) / 60)::numeric) AS m
                   FROM public.scheduler_runs r WHERE r.job = '_worker') x
   WHERE coalesce(app.current_seller_role(), '') = 'owner' AND x.m > app.worker_stale_after()
$function$;

CREATE OR REPLACE FUNCTION public.team_scoreboard(p_from date, p_to date)
 RETURNS TABLE(user_id uuid, display_name text, role text, is_me boolean, invoices integer, revenue numeric, net_profit numeric,
               profit_share numeric, avg_invoice numeric, identified_share numeric, addons_shown integer, addons_accepted integer,
               manual_discount numeric, discount_share numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH inv AS (
    SELECT i.id, i.customer_id, i.total_amount, i.net_profit, i.discount_amount,
           CASE WHEN m.user_id IS NOT NULL THEN r.recorded_by END AS member
      FROM public.v_valid_invoices i
      JOIN public.invoices r ON r.seller_id = i.seller_id AND r.id = i.id          -- the view predates recorded_by
      LEFT JOIN public.seller_members m ON m.seller_id = r.seller_id AND m.user_id = r.recorded_by
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_from) AND i.purchased_at < app.day_start(p_to + 1)
  ), lines AS (    -- discounts given on the lines by hand (the invoice's own discount is counted once, above)
    SELECT it.invoice_id, sum(it.discount_amount) AS d FROM public.invoice_items it WHERE it.invoice_id IN (SELECT id FROM inv) GROUP BY 1
  ), ad AS (
    SELECT a.invoice_id, count(*) AS shown, count(*) FILTER (WHERE a.accepted) AS accepted FROM public.till_addons a
     WHERE a.invoice_id IN (SELECT id FROM inv) GROUP BY 1
  ), per AS (
    SELECT inv.member, count(*)::integer AS invoices, sum(inv.total_amount) AS revenue, sum(inv.net_profit) AS net_profit,
           count(*) FILTER (WHERE inv.customer_id IS NOT NULL)::numeric / count(*) AS identified,
           coalesce(sum(ad.shown), 0)::integer AS shown, coalesce(sum(ad.accepted), 0)::integer AS accepted,
           sum(inv.discount_amount + coalesce(lines.d, 0)) AS discount
      FROM inv LEFT JOIN lines ON lines.invoice_id = inv.id LEFT JOIN ad ON ad.invoice_id = inv.id
     GROUP BY inv.member
  ), tot AS (SELECT sum(net_profit) AS np FROM per)
  SELECT per.member, m.display_name, m.role, per.member = app.current_user_id(), per.invoices, round(per.revenue), round(per.net_profit),
         CASE WHEN tot.np > 0 THEN round(per.net_profit / tot.np, 4) END, round(per.revenue / per.invoices), round(per.identified, 4),
         per.shown, per.accepted, round(per.discount), CASE WHEN per.revenue > 0 THEN round(per.discount / (per.revenue + per.discount), 4) END
    FROM per CROSS JOIN tot
    LEFT JOIN public.seller_members m ON m.seller_id = app.current_seller_id() AND m.user_id = per.member
   WHERE coalesce(app.current_seller_role(), '') = 'owner' OR per.member = app.current_user_id()
   ORDER BY per.member IS NULL, per.net_profit DESC
$function$;

CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff') THEN RAISE EXCEPTION 'نقش باید «مالک» یا «کارمند» باشد.' USING ERRCODE = '22023'; END IF;
  -- an email or a mobile number (0120)
  IF position('@' IN coalesce(v_email, '')) > 0 THEN
    IF v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' OR length(v_email) > 254 THEN
      RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  ELSIF app.normalize_phone(v_email) IS NOT NULL THEN
    INSERT INTO public.local_users (phone) VALUES (app.normalize_phone(v_email)) ON CONFLICT (phone) DO NOTHING;
  ELSE
    RAISE EXCEPTION 'ایمیل یا شماره همراه درست نیست.' USING ERRCODE = '22023';
  END IF;
  v_user := app.local_user_by(v_email);
  IF v_user = app.current_user_id() THEN
    RAISE EXCEPTION 'نقش خودتان را از اینجا نمی‌توانید تغییر دهید.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_user, p_role, 'active',
          NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
  ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active';
  PERFORM app.audit_append(v_seller, 'team.invited', 'team', v_user, NULL, jsonb_build_object('role', p_role));
  RETURN v_user;
END
$function$;

DROP FUNCTION IF EXISTS app.sees_owner_views();
ALTER TABLE public.seller_members DROP CONSTRAINT seller_members_role_check;
ALTER TABLE public.seller_members ADD CONSTRAINT seller_members_role_check CHECK (role IN ('owner', 'staff'));
