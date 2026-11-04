-- =============================================================================
-- 20261005000141_goal_horizons
-- «هدف سود»، همه ابزارها و افق‌های ۳، ۶ و ۱۲ ماهه.
-- - public.goal_levers(as_of): every tool of the app that can add profit, each
--   with its basis (measured / observed / estimated / assumed / none) and its
--   evidence (GR-09): calls, win-back, the till add-on (0140), plus price
--   increases (price_increase_suggestions, halfway between expected and worst
--   case, never below zero), «buy again»
--   reminders (replenishment due customers, 15% assumed), open inquiries
--   (the store's conversion when 20+, else 15%), unpaid website checkouts
--   (measured recovery when 20+ reminded, else 10%), new customers from gift /
--   story / partner links (their net profit after commission, 90 days) and
--   every other campaign kind that paid against its control group in a year
--   (VIP, birthday, cross-sell…). The dead-stock markdown plan's expected gain
--   is one-off; dead stock itself stays cash, not profit.
-- - public.goal_period_proposal(start, end, as_of, levers): a period of 1, 3, 6
--   or 12 Jalali months: run rate (90-day net profit per day x days) x the
--   season (last year's same period against its preceding 90 days, clamped
--   0.5–2, only with a full year of history) + levers x months + one-offs,
--   extra capped at 30% of the baseline; growth % against the baseline and
--   against last year's same period.
-- - profit_goals.horizon_months; set_profit_goal(horizon, start, end, as_of,
--   target); goal_period_status / goal_status(horizon, …): % of the goal
--   reached against % of time gone, projected %, the growth aimed and the
--   growth at the current pace, against last year so far; past periods with
--   their achievement %. goal_plan(as_of, periods): all horizons, levers once.
-- Down: refused while 3/6/12-month goals exist (--allow-data-loss drops them);
--   restores the 0140 functions.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- goals for 1, 3, 6 or 12 Jalali months, each starting with the month that contains the analysis date
ALTER TABLE public.profit_goals ADD COLUMN horizon_months smallint NOT NULL DEFAULT 1
  CONSTRAINT profit_goals_horizon_check CHECK (horizon_months IN (1, 3, 6, 12));
ALTER TABLE public.profit_goals DROP CONSTRAINT profit_goals_month_unique;
ALTER TABLE public.profit_goals ADD CONSTRAINT profit_goals_period_unique UNIQUE (seller_id, horizon_months, month_start);
ALTER TABLE public.profit_goals DROP CONSTRAINT profit_goals_month_check;
ALTER TABLE public.profit_goals ADD CONSTRAINT profit_goals_period_check CHECK (month_end >= month_start AND month_end - month_start <= 372);
DROP TRIGGER profit_goals_audit ON public.profit_goals;
CREATE TRIGGER profit_goals_audit AFTER INSERT OR DELETE OR UPDATE ON public.profit_goals
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('profit_goals', 'seller_id', 'horizon_months,month_start,month_end,target_profit,proposed');

-- every tool of the app that can add profit in a month, each with its basis (GR-09). Shared by every horizon.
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
REVOKE ALL ON FUNCTION public.goal_levers(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_levers(date) TO authenticated, app_definer;

-- the proposal for a period of 1/3/6/12 months, from given levers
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
  v_sum := (p_levers ->> 'monthly_total')::numeric * v_months + (p_levers ->> 'once_total')::numeric;
  v_cap := CASE WHEN v_base > 0 THEN round(v_base * 0.3) END;
  v_extra := CASE WHEN v_cap IS NULL THEN v_sum ELSE least(v_sum, v_cap) END;
  v_proposed := CASE WHEN greatest(v_base, 0) + v_extra > 0 THEN greatest(round(greatest(v_base, 0) + v_extra, -5), 100000) END;
  RETURN (p_levers - 'monthly_total' - 'once_total') || jsonb_build_object('start', p_start, 'end', p_end, 'days', v_days, 'horizon_months', v_months,
    'run_rate', v_run, 'season_index', round(v_season, 3), 'season_basis', v_season_basis, 'baseline', v_base, 'months', v_chunks,
    'last_year', v_ly, 'levers_total', v_sum, 'monthly_total', (p_levers ->> 'monthly_total')::numeric, 'once_total', (p_levers ->> 'once_total')::numeric,
    'cap', v_cap, 'extra', v_extra, 'proposed', v_proposed,
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;
REVOKE ALL ON FUNCTION public.goal_period_proposal(date, date, date, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_period_proposal(date, date, date, jsonb) TO authenticated, app_definer;

-- kept for the month: the same proposal, levers computed here
CREATE OR REPLACE FUNCTION public.goal_proposal(p_month_start date, p_month_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT public.goal_period_proposal(p_month_start, p_month_end, p_as_of, public.goal_levers(p_as_of))
$function$;

DROP FUNCTION public.set_profit_goal(date, date, date, numeric);
CREATE OR REPLACE FUNCTION public.set_profit_goal(p_horizon integer, p_start date, p_end date, p_as_of date, p_target numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_today date := (now() AT TIME ZONE app.business_tz())::date; v_p jsonb; v_base numeric;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه هدف سود را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_horizon IS NULL OR p_horizon NOT IN (1, 3, 6, 12) THEN RAISE EXCEPTION 'دوره هدف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF p_start IS NULL OR p_end < p_start OR p_end - p_start + 1 NOT BETWEEN p_horizon * 29 AND p_horizon * 31 + 1
     OR p_as_of NOT BETWEEN p_start AND p_end OR p_as_of NOT BETWEEN v_today - 62 AND v_today + 1 THEN
    RAISE EXCEPTION 'دوره نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_target IS NULL OR p_target <= 0 OR p_target > 1e13 THEN RAISE EXCEPTION 'مبلغ هدف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  v_p := public.goal_period_proposal(p_start, p_end, p_as_of, public.goal_levers(p_as_of));
  v_base := (v_p ->> 'baseline')::numeric;
  INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal, set_by)
  VALUES (v_seller, p_horizon, p_start, p_end, round(p_target), v_base, (v_p ->> 'proposed')::numeric, v_p, app.current_user_id())
  ON CONFLICT (seller_id, horizon_months, month_start) DO UPDATE SET month_end = EXCLUDED.month_end, target_profit = EXCLUDED.target_profit,
    baseline = EXCLUDED.baseline, proposed = EXCLUDED.proposed, proposal = EXCLUDED.proposal, set_by = EXCLUDED.set_by, updated_at = now();
  RETURN jsonb_build_object('horizon', p_horizon, 'target', round(p_target), 'baseline', v_base, 'proposed', (v_p ->> 'proposed')::numeric,
    'growth_pct', CASE WHEN v_base > 0 THEN round((round(p_target) / v_base - 1) * 100, 1) END,
    'too_high', v_base > 0 AND p_target > 1.5 * v_base);
END
$function$;
ALTER FUNCTION public.set_profit_goal(integer, date, date, date, numeric) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_profit_goal(integer, date, date, date, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_profit_goal(integer, date, date, date, numeric) TO authenticated;

-- where a period stands: profit so far, % of the goal reached against % of time gone, growth aimed and growth so far
CREATE OR REPLACE FUNCTION public.goal_period_status(p_horizon integer, p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE g public.profit_goals; v_mtd numeric; v_today numeric; v_total integer; v_elapsed integer; v_left integer; v_pace numeric; v_proj numeric;
  v_hist jsonb; v_ly_sofar numeric; v_prop jsonb;
BEGIN
  IF p_horizon NOT IN (1, 3, 6, 12) OR p_start IS NULL OR p_end < p_start OR p_end - p_start > 372 OR p_as_of NOT BETWEEN p_start AND p_end THEN
    RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO g FROM public.profit_goals WHERE horizon_months = p_horizon AND month_start = p_start LIMIT 1;
  SELECT coalesce(sum(net_profit), 0), coalesce(sum(net_profit) FILTER (WHERE purchased_at >= app.day_start(p_as_of)), 0) INTO v_mtd, v_today
    FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_start) AND purchased_at < app.day_start(p_as_of + 1);
  SELECT sum(net_profit) INTO v_ly_sofar FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_as_of - interval '1 year')::date + 1);
  v_total := p_end - p_start + 1;
  v_elapsed := p_as_of - p_start + 1;
  v_left := p_end - p_as_of;
  v_pace := CASE WHEN g.id IS NOT NULL THEN round(g.target_profit * v_elapsed / v_total) END;
  v_proj := round(v_mtd / v_elapsed * v_total);
  v_prop := public.goal_period_proposal(p_start, p_end, p_as_of, p_levers);
  SELECT coalesce(jsonb_agg(jsonb_build_object('month_start', h.month_start, 'month_end', h.month_end, 'target', h.target_profit,
           'baseline', h.baseline, 'actual', a.actual,
           'achieved_pct', CASE WHEN h.target_profit > 0 THEN round(a.actual / h.target_profit * 100) END,
           'growth_pct', CASE WHEN h.baseline > 0 THEN round((a.actual / h.baseline - 1) * 100, 1) END) ORDER BY h.month_start DESC), '[]')
    INTO v_hist
    FROM (SELECT * FROM public.profit_goals WHERE horizon_months = p_horizon AND month_end < p_start ORDER BY month_start DESC LIMIT 6) h
    CROSS JOIN LATERAL (SELECT coalesce(sum(i.net_profit), 0) AS actual FROM public.v_valid_invoices i WHERE i.status = 'completed'
              AND i.purchased_at >= app.day_start(h.month_start) AND i.purchased_at < app.day_start(h.month_end + 1)) a;
  RETURN jsonb_build_object('horizon', p_horizon, 'month_start', p_start, 'month_end', p_end, 'as_of', p_as_of,
    'goal', CASE WHEN g.id IS NOT NULL THEN jsonb_build_object('target', g.target_profit, 'baseline', g.baseline, 'proposed', g.proposed,
                 'set_at', g.updated_at, 'evidence', g.proposal,
                 'growth_pct', CASE WHEN g.baseline > 0 THEN round((g.target_profit / g.baseline - 1) * 100, 1) END) END,
    'profit_so_far', v_mtd, 'profit_today', v_today, 'days_total', v_total, 'days_elapsed', v_elapsed, 'days_left', v_left,
    'pace', v_pace, 'projection', v_proj,
    'time_pct', round(v_elapsed * 100.0 / v_total),
    'achieved_pct', CASE WHEN g.id IS NOT NULL AND g.target_profit > 0 THEN round(v_mtd / g.target_profit * 100, 1) END,
    'projected_pct', CASE WHEN g.id IS NOT NULL AND g.target_profit > 0 THEN round(v_proj / g.target_profit * 100) END,
    'growth_so_far_pct', CASE WHEN g.id IS NOT NULL AND g.baseline > 0 THEN round((v_proj / g.baseline - 1) * 100, 1) END,
    'last_year_so_far', v_ly_sofar,
    'vs_last_year_pct', CASE WHEN coalesce(v_ly_sofar, 0) > 0 THEN round((v_mtd / v_ly_sofar - 1) * 100, 1) END,
    'state', CASE WHEN g.id IS NULL THEN 'none' WHEN v_mtd >= g.target_profit THEN 'reached' WHEN v_mtd >= v_pace THEN 'ahead' ELSE 'behind' END,
    'remaining', CASE WHEN g.id IS NOT NULL THEN greatest(g.target_profit - v_mtd, 0) END,
    'per_day_needed', CASE WHEN g.id IS NOT NULL AND v_left > 0 THEN round(greatest(g.target_profit - v_mtd, 0) / v_left, -3) END,
    'proposal', v_prop,
    'history', v_hist);
END
$function$;
REVOKE ALL ON FUNCTION public.goal_period_status(integer, date, date, date, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_period_status(integer, date, date, date, jsonb) TO authenticated;

DROP FUNCTION public.goal_status(date, date, date);
CREATE OR REPLACE FUNCTION public.goal_status(p_horizon integer, p_start date, p_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT public.goal_period_status(p_horizon, p_start, p_end, p_as_of, public.goal_levers(p_as_of))
$function$;
REVOKE ALL ON FUNCTION public.goal_status(integer, date, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_status(integer, date, date, date) TO authenticated;

-- every horizon at once (the levers computed once): p_periods = [{"horizon": 1, "start": "…", "end": "…"}, …]
CREATE OR REPLACE FUNCTION public.goal_plan(p_as_of date, p_periods jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_levers jsonb; v_out jsonb := '[]';  x jsonb;
BEGIN
  IF jsonb_typeof(p_periods) <> 'array' OR jsonb_array_length(p_periods) > 4 THEN RAISE EXCEPTION 'invalid periods' USING ERRCODE = '22023'; END IF;
  v_levers := public.goal_levers(p_as_of);
  FOR x IN SELECT * FROM jsonb_array_elements(p_periods) LOOP
    v_out := v_out || jsonb_build_array(public.goal_period_status((x ->> 'horizon')::integer, (x ->> 'start')::date, (x ->> 'end')::date, p_as_of, v_levers));
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'periods', v_out);
END
$function$;
REVOKE ALL ON FUNCTION public.goal_plan(date, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_plan(date, jsonb) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

-- app_definer owns functions in schema public again: CREATE while ownership moves, revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;   -- ownership moves back to app_definer (see Up)
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.profit_goals WHERE horizon_months <> 1) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION '3/6/12-month goals exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DELETE FROM public.profit_goals WHERE horizon_months <> 1;
DROP FUNCTION IF EXISTS public.goal_plan(date, jsonb);
DROP FUNCTION IF EXISTS public.goal_status(integer, date, date, date);
DROP FUNCTION IF EXISTS public.goal_period_status(integer, date, date, date, jsonb);
DROP FUNCTION IF EXISTS public.set_profit_goal(integer, date, date, date, numeric);
DROP FUNCTION IF EXISTS public.goal_proposal(date, date, date);
DROP FUNCTION IF EXISTS public.goal_period_proposal(date, date, date, jsonb);
DROP FUNCTION IF EXISTS public.goal_levers(date);
CREATE OR REPLACE FUNCTION public.goal_proposal(p_month_start date, p_month_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_base numeric; v_per_order numeric; v_months jsonb; v_last_year numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer;
  t_val numeric; t_basis text; v_levers jsonb; v_sum numeric; v_cap numeric; v_extra numeric; v_dead integer; v_cash numeric;
BEGIN
  IF p_month_start IS NULL OR p_as_of IS NULL OR p_month_end < p_month_start OR p_month_end - p_month_start > 31 THEN
    RAISE EXCEPTION 'invalid month' USING ERRCODE = '22023';
  END IF;
  -- baseline: the last 90 days, valid completed invoices only (GR-08)
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_base := round(v_np90 / 3);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 END;
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_months FROM generate_series(0, 2) k;
  SELECT sum(net_profit) INTO v_last_year FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_month_start - interval '1 year')::date) AND purchased_at < app.day_start((p_month_end - interval '1 year')::date + 1);

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- 1. win-back message
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated;
    w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10;
    w_val := round(v_reach * 0.10 * coalesce(v_per_order, 0));
  END IF;

  -- 2. calls to late regulars
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE coalesce(v_per_order, 0) END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := coalesce(v_per_order, 0);
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- 3. the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    v_ta := public.till_addon_results(90);
    IF (v_ta ->> 'shown')::integer >= 20 THEN
      t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE
      t_basis := 'assumed'; v_acc := 0.10;
    END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(coalesce(v_per_order, 0)), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)));
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric DESC) INTO v_levers FROM jsonb_array_elements(v_levers) x;
  v_sum := c_val + w_val + t_val;
  v_cap := CASE WHEN v_base > 0 THEN round(v_base * 0.3) END;
  v_extra := CASE WHEN v_cap IS NULL THEN v_sum ELSE least(v_sum, v_cap) END;

  -- dead stock: cash to free, not profit
  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'baseline', v_base, 'months', v_months, 'orders_90', v_n90, 'revenue_90', v_rev90,
    'profit_90', v_np90, 'per_order', round(coalesce(v_per_order, 0)), 'last_year', v_last_year, 'levers', v_levers,
    'levers_total', v_sum, 'cap', v_cap, 'extra', v_extra,
    'proposed', CASE WHEN greatest(v_base, 0) + v_extra > 0 THEN greatest(round(greatest(v_base, 0) + v_extra, -5), 100000) END,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;
REVOKE ALL ON FUNCTION public.goal_proposal(date, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_proposal(date, date, date) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.set_profit_goal(p_month_start date, p_month_end date, p_as_of date, p_target numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_today date := (now() AT TIME ZONE app.business_tz())::date; v_p jsonb; v_base numeric;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه هدف سود را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_month_start IS NULL OR p_month_end < p_month_start OR p_month_end - p_month_start NOT BETWEEN 28 AND 31
     OR p_as_of NOT BETWEEN p_month_start AND p_month_end OR p_as_of NOT BETWEEN v_today - 62 AND v_today + 1 THEN
    RAISE EXCEPTION 'ماه نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_target IS NULL OR p_target <= 0 OR p_target > 1e13 THEN RAISE EXCEPTION 'مبلغ هدف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  v_p := public.goal_proposal(p_month_start, p_month_end, p_as_of);
  v_base := (v_p ->> 'baseline')::numeric;
  INSERT INTO public.profit_goals (seller_id, month_start, month_end, target_profit, baseline, proposed, proposal, set_by)
  VALUES (v_seller, p_month_start, p_month_end, round(p_target), v_base, (v_p ->> 'proposed')::numeric, v_p, app.current_user_id())
  ON CONFLICT (seller_id, month_start) DO UPDATE SET month_end = EXCLUDED.month_end, target_profit = EXCLUDED.target_profit,
    baseline = EXCLUDED.baseline, proposed = EXCLUDED.proposed, proposal = EXCLUDED.proposal, set_by = EXCLUDED.set_by, updated_at = now();
  RETURN jsonb_build_object('target', round(p_target), 'baseline', v_base, 'proposed', (v_p ->> 'proposed')::numeric,
    'stretch', CASE WHEN v_base > 0 THEN round(p_target / v_base, 2) END,
    'too_high', v_base > 0 AND p_target > 1.5 * v_base);
END
$function$;
ALTER FUNCTION public.set_profit_goal(date, date, date, numeric) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_profit_goal(date, date, date, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_profit_goal(date, date, date, numeric) TO authenticated;

CREATE OR REPLACE FUNCTION public.goal_status(p_month_start date, p_month_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE g public.profit_goals; v_mtd numeric; v_today numeric; v_total integer; v_elapsed integer; v_left integer; v_pace numeric; v_proj numeric;
  v_hist jsonb;
BEGIN
  IF p_month_start IS NULL OR p_month_end < p_month_start OR p_month_end - p_month_start > 31 OR p_as_of NOT BETWEEN p_month_start AND p_month_end THEN
    RAISE EXCEPTION 'invalid month' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO g FROM public.profit_goals WHERE month_start = p_month_start LIMIT 1;
  SELECT coalesce(sum(net_profit), 0), coalesce(sum(net_profit) FILTER (WHERE purchased_at >= app.day_start(p_as_of)), 0) INTO v_mtd, v_today
    FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_month_start) AND purchased_at < app.day_start(p_as_of + 1);
  v_total := p_month_end - p_month_start + 1;
  v_elapsed := p_as_of - p_month_start + 1;
  v_left := p_month_end - p_as_of;            -- days after today
  v_pace := CASE WHEN g.id IS NOT NULL THEN round(g.target_profit * v_elapsed / v_total) END;
  v_proj := round(v_mtd / v_elapsed * v_total);
  SELECT coalesce(jsonb_agg(jsonb_build_object('month_start', h.month_start, 'month_end', h.month_end, 'target', h.target_profit,
           'baseline', h.baseline, 'actual', coalesce((SELECT sum(i.net_profit) FROM public.v_valid_invoices i WHERE i.status = 'completed'
              AND i.purchased_at >= app.day_start(h.month_start) AND i.purchased_at < app.day_start(h.month_end + 1)), 0)) ORDER BY h.month_start DESC), '[]')
    INTO v_hist FROM (SELECT * FROM public.profit_goals WHERE month_start < p_month_start ORDER BY month_start DESC LIMIT 6) h;
  RETURN jsonb_build_object('month_start', p_month_start, 'month_end', p_month_end, 'as_of', p_as_of,
    'goal', CASE WHEN g.id IS NOT NULL THEN jsonb_build_object('target', g.target_profit, 'baseline', g.baseline, 'proposed', g.proposed,
                 'set_at', g.updated_at, 'evidence', g.proposal) END,
    'profit_so_far', v_mtd, 'profit_today', v_today, 'days_total', v_total, 'days_elapsed', v_elapsed, 'days_left', v_left,
    'pace', v_pace, 'projection', v_proj,
    'state', CASE WHEN g.id IS NULL THEN 'none' WHEN v_mtd >= g.target_profit THEN 'reached' WHEN v_mtd >= v_pace THEN 'ahead' ELSE 'behind' END,
    'remaining', CASE WHEN g.id IS NOT NULL THEN greatest(g.target_profit - v_mtd, 0) END,
    'per_day_needed', CASE WHEN g.id IS NOT NULL AND v_left > 0 THEN round(greatest(g.target_profit - v_mtd, 0) / v_left, -3) END,
    'proposal', public.goal_proposal(p_month_start, p_month_end, p_as_of),
    'history', v_hist);
END
$function$;
REVOKE ALL ON FUNCTION public.goal_status(date, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_status(date, date, date) TO authenticated;

DROP TRIGGER profit_goals_audit ON public.profit_goals;
CREATE TRIGGER profit_goals_audit AFTER INSERT OR DELETE OR UPDATE ON public.profit_goals
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('profit_goals', 'seller_id', 'month_start,month_end,target_profit,proposed');
ALTER TABLE public.profit_goals DROP CONSTRAINT profit_goals_period_check;
ALTER TABLE public.profit_goals ADD CONSTRAINT profit_goals_month_check CHECK (month_end >= month_start AND month_end - month_start <= 31);
ALTER TABLE public.profit_goals DROP CONSTRAINT profit_goals_period_unique;
ALTER TABLE public.profit_goals ADD CONSTRAINT profit_goals_month_unique UNIQUE (seller_id, month_start);
ALTER TABLE public.profit_goals DROP COLUMN horizon_months;

REVOKE CREATE ON SCHEMA public FROM app_definer;
