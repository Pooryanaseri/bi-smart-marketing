-- =============================================================================
-- 20261005000140_profit_goals
-- «هدف سود این ماه»: a monthly net-profit goal that comes from the store's own
-- numbers, and the way there.
-- - public.goal_proposal(month_start, month_end, as_of): the baseline (net
--   profit of valid completed invoices over the last 90 days / 3; GR-08) plus
--   what each of the app's tools can add in a month, each with its basis:
--   «measured» (a control group), «observed» (what followed, no control group)
--   or «assumed» (a stated cautious rate, used until there is enough data):
--     winback  = reachable At Risk/Churned customers (not already on the call
--                list) x incremental profit per contacted customer of past
--                win-back campaigns (measured, 20+ treated), else 10% x the
--                store's average profit per order;
--     calls    = late regulars (min 130 = 5 a day x 26 days) x buyers/reached
--                of past calls (10+ reached) x their profit per buyer, else
--                15% x the average profit per order;
--     till     = orders a month x share of orders with a product that has an
--                add-on x acceptance (20+ shown, else 10%) x add-on margin.
--   The extra is capped at 30% of the baseline (a goal, not a wish); dead stock
--   is shown as cash to free, not as profit. Same month last year as evidence.
--   Proposed goal = baseline + capped extra, rounded to 100,000 (GR-09).
-- - profit_goals + public.set_profit_goal(month_start, month_end, as_of, target):
--   the owner accepts the proposal or sets their own figure, for the month that
--   contains the analysis date (at most 62 days back: the app may pin it); the
--   proposal is recomputed on the server and kept as the evidence. Audited.
-- - public.goal_status(month_start, month_end, as_of): the month's net profit so
--   far, where it should be by today, the end-of-month projection at the current
--   pace, what is needed per remaining day, the live levers, and past goals
--   against what actually happened.
-- Down: refused while goals exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.profit_goals (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  month_start   date NOT NULL,
  month_end     date NOT NULL,
  target_profit numeric(14, 2) NOT NULL CONSTRAINT profit_goals_target_check CHECK (target_profit > 0 AND target_profit <= 1e13),
  baseline      numeric(14, 2) NOT NULL,
  proposed      numeric(14, 2),
  proposal      jsonb NOT NULL,
  set_by        uuid,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT profit_goals_month_check CHECK (month_end >= month_start AND month_end - month_start <= 31),
  CONSTRAINT profit_goals_month_unique UNIQUE (seller_id, month_start)
);
COMMENT ON TABLE public.profit_goals IS 'the owner''s net-profit goal per Jalali month, with the proposal it came from (0140)';
CREATE INDEX idx_profit_goals_seller_created ON public.profit_goals (seller_id, created_at);
ALTER TABLE public.profit_goals ENABLE ROW LEVEL SECURITY;
CREATE POLICY profit_goals_tenant_select ON public.profit_goals FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY profit_goals_definer_tenant ON public.profit_goals FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.profit_goals FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.profit_goals TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.profit_goals TO app_definer;
CREATE TRIGGER profit_goals_enforce_seller_id BEFORE INSERT OR UPDATE ON public.profit_goals
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER profit_goals_audit AFTER INSERT OR DELETE OR UPDATE ON public.profit_goals
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('profit_goals', 'seller_id', 'month_start,month_end,target_profit,proposed');

-- set_profit_goal (app_definer) recomputes the proposal on the server
GRANT EXECUTE ON FUNCTION public.call_results(integer) TO app_definer;
GRANT EXECUTE ON FUNCTION public.till_addon_rules() TO app_definer;
GRANT EXECUTE ON FUNCTION public.till_addon_results(integer) TO app_definer;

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

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.profit_goals) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'profit goals exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.goal_status(date, date, date);
DROP FUNCTION IF EXISTS public.set_profit_goal(date, date, date, numeric);
DROP FUNCTION IF EXISTS public.goal_proposal(date, date, date);
REVOKE EXECUTE ON FUNCTION public.till_addon_results(integer) FROM app_definer;
REVOKE EXECUTE ON FUNCTION public.till_addon_rules() FROM app_definer;
REVOKE EXECUTE ON FUNCTION public.call_results(integer) FROM app_definer;
DROP TABLE IF EXISTS public.profit_goals;
