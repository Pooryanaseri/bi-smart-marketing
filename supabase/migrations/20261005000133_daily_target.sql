-- =============================================================================
-- 20261005000133_daily_target
-- «هدف امروز»: how much to sell today so that this month's fixed costs (rent,
-- salaries, …) are covered, and the day the month turned profitable.
-- - analytics_settings.monthly_fixed_costs: the owner's figure (set_fixed_costs,
--   owner only, audited). Without it, the books' own expenses (accounts of kind
--   'expense', not the cost of goods) over the last 90 days / 3 are used, and
--   the page says which one it is.
-- - public.daily_target(month_start, month_end, day): the month's fixed costs,
--   the margin left per toman of sales (net profit / revenue of valid completed
--   invoices, 90 days; GR-08), the month's net profit up to yesterday, today's
--   sales, and today's target = what is still missing / margin / days left
--   (today included). Evidence for every number (GR-09).
-- Down: drops the column (the owner's figure is lost; allowed, it is a setting).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.analytics_settings ADD COLUMN monthly_fixed_costs numeric(14, 2)
  CONSTRAINT analytics_settings_monthly_fixed_costs_check CHECK (monthly_fixed_costs >= 0);
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order,holding_cost_pct_month,inflation_adjust,monthly_fixed_costs');

CREATE OR REPLACE FUNCTION public.set_fixed_costs(p_amount numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه هزینه‌های ثابت را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_amount IS NOT NULL AND (p_amount < 0 OR p_amount > 1e13) THEN RAISE EXCEPTION 'مبلغ نامعتبر است.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.analytics_settings (seller_id, monthly_fixed_costs) VALUES (v_seller, round(p_amount))
  ON CONFLICT (seller_id) DO UPDATE SET monthly_fixed_costs = EXCLUDED.monthly_fixed_costs;
END
$function$;
ALTER FUNCTION public.set_fixed_costs(numeric) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_fixed_costs(numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_fixed_costs(numeric) TO authenticated;

CREATE OR REPLACE FUNCTION public.daily_target(p_month_start date, p_month_end date, p_day date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_fixed numeric; v_basis text; v_books numeric; v_rev90 numeric; v_np90 numeric; v_n90 integer; v_margin numeric;
  v_mtd numeric; v_today_rev numeric; v_today_np numeric; v_left integer; v_need numeric; v_target numeric; v_crossed date;
BEGIN
  IF p_month_start IS NULL OR p_month_end < p_month_start OR p_day NOT BETWEEN p_month_start AND p_month_end THEN
    RAISE EXCEPTION 'invalid month' USING ERRCODE = '22023';
  END IF;
  SELECT monthly_fixed_costs INTO v_fixed FROM public.analytics_settings LIMIT 1;
  SELECT round(sum(l.debit - l.credit) / 3) INTO v_books
    FROM public.acc_lines l JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
    JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
   WHERE a.kind = 'expense' AND e.entry_date > p_day - 90 AND e.entry_date <= p_day;
  v_basis := CASE WHEN v_fixed IS NOT NULL THEN 'owner' WHEN coalesce(v_books, 0) > 0 THEN 'books' ELSE 'none' END;
  v_fixed := coalesce(v_fixed, nullif(v_books, 0));

  SELECT coalesce(sum(total_amount), 0), coalesce(sum(net_profit), 0), count(*) INTO v_rev90, v_np90, v_n90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_day) - interval '90 days' AND purchased_at < app.day_start(p_day + 1);
  v_margin := CASE WHEN v_rev90 > 0 AND v_np90 > 0 THEN v_np90 / v_rev90 END;
  SELECT coalesce(sum(net_profit), 0) INTO v_mtd FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_month_start) AND purchased_at < app.day_start(p_day);
  SELECT coalesce(sum(total_amount), 0), coalesce(sum(net_profit), 0) INTO v_today_rev, v_today_np FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_day) AND purchased_at < app.day_start(p_day + 1);
  v_left := p_month_end - p_day + 1;
  v_need := greatest(coalesce(v_fixed, 0) - v_mtd, 0);
  v_target := CASE WHEN v_fixed IS NOT NULL AND v_margin IS NOT NULL THEN round(v_need / v_margin / v_left, -3) END;
  -- the first day of the month on which the month's net profit reached its fixed costs
  IF v_fixed IS NOT NULL THEN
    SELECT d INTO v_crossed FROM (
      SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS d,
             sum(sum(i.net_profit)) OVER (ORDER BY (i.purchased_at AT TIME ZONE app.business_tz())::date) AS cum
        FROM public.v_valid_invoices i
       WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_month_start) AND i.purchased_at < app.day_start(p_day + 1)
       GROUP BY 1) x
     WHERE x.cum >= v_fixed ORDER BY d LIMIT 1;
  END IF;
  RETURN jsonb_build_object('fixed', v_fixed, 'basis', v_basis, 'books_monthly', v_books, 'margin', round(v_margin, 4),
    'revenue_90', v_rev90, 'profit_90', v_np90, 'orders_90', v_n90, 'month_profit_before_today', v_mtd, 'today_revenue', v_today_rev, 'today_profit', v_today_np,
    'days_left', v_left, 'still_needed', v_need, 'target_today', v_target, 'covered_on', v_crossed);
END
$function$;
REVOKE ALL ON FUNCTION public.daily_target(date, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.daily_target(date, date, date) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.daily_target(date, date, date);
DROP FUNCTION IF EXISTS public.set_fixed_costs(numeric);
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order,holding_cost_pct_month,inflation_adjust');
ALTER TABLE public.analytics_settings DROP COLUMN IF EXISTS monthly_fixed_costs;
