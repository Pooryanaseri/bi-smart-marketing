-- =============================================================================
-- 20261005000144_calendar_forecast
-- The weekly forecast learns the calendar of a southern bazaar, and each
-- product gets a reorder point that pages read as one stored row.
-- - analytics_settings: tourist_peak_months (Jalali months, default Dey and
--   Bahman: the southern coast's winter; the Nowruz holidays always count),
--   payday_from_day (salaries in hand from this day of the Jalali month,
--   default 25), subsidy_day (the day the cash subsidy usually lands; none
--   until the owner sets it), reorder_lead_days (supplier lead time, default 7).
--   public.forecast_calendar_settings() gives them to the forecast job.
-- - the forecast job (scripts/jobs/forecast-sales.mjs) flags each week (share
--   of its days in Nowruz, the tourist season, paydays, the subsidy day) and
--   a fourth method, calendar_holt, competes in the same rolling backtest:
--   Holt on the series with each flag's effect taken out (the effect is the
--   store's own: weeks with the flag against the centred 9-week level, 2+
--   weeks needed), put back for the weeks ahead. It is chosen only when its
--   backtest error is 2% lower than the moving average's, like the others.
-- - product_reorder_points + public.store_reorder_points(doc): per product,
--   the latest run: weekly demand, demand over the lead time, safety stock
--   (the 80% band over the same days), reorder point, order-up-to level, the
--   stock now and the quantity to order (0 above the reorder point), with the
--   calendar effects inside the window as evidence (GR-09).
-- Down: drops the table, the functions and the settings; restores the method
--   checks (refused while calendar_holt rows exist; --allow-data-loss deletes
--   those forecast rows, which the next weekly run recomputes).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.sales_forecasts DROP CONSTRAINT sales_forecasts_method_check;
ALTER TABLE public.sales_forecasts ADD CONSTRAINT sales_forecasts_method_check
  CHECK (method = ANY (ARRAY['moving_average'::text, 'holt_damped'::text, 'seasonal_ratio'::text, 'calendar_holt'::text]));
ALTER TABLE public.sales_forecast_backtests DROP CONSTRAINT sales_forecast_backtests_method_check;
ALTER TABLE public.sales_forecast_backtests ADD CONSTRAINT sales_forecast_backtests_method_check
  CHECK (method = ANY (ARRAY['moving_average'::text, 'holt_damped'::text, 'seasonal_ratio'::text, 'calendar_holt'::text, 'none'::text]));

ALTER TABLE public.analytics_settings
  ADD COLUMN tourist_peak_months smallint[] NOT NULL DEFAULT '{10,11}' CONSTRAINT analytics_settings_tourist_months_check
    CHECK (cardinality(tourist_peak_months) <= 12 AND tourist_peak_months <@ ARRAY[1,2,3,4,5,6,7,8,9,10,11,12]::smallint[]),
  ADD COLUMN payday_from_day smallint NOT NULL DEFAULT 25 CONSTRAINT analytics_settings_payday_check CHECK (payday_from_day BETWEEN 1 AND 31),
  ADD COLUMN subsidy_day smallint CONSTRAINT analytics_settings_subsidy_day_check CHECK (subsidy_day BETWEEN 1 AND 31),
  ADD COLUMN reorder_lead_days smallint NOT NULL DEFAULT 7 CONSTRAINT analytics_settings_reorder_lead_check CHECK (reorder_lead_days BETWEEN 1 AND 90);
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order,holding_cost_pct_month,inflation_adjust,monthly_fixed_costs,wholesale_min_units,tourist_max_span_days,local_mobile_prefixes,tourist_peak_months,payday_from_day,subsidy_day,reorder_lead_days');

CREATE OR REPLACE FUNCTION public.forecast_calendar_settings()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('tourist_months', coalesce(a.tourist_peak_months, '{10,11}'), 'payday_from_day', coalesce(a.payday_from_day, 25),
                            'subsidy_day', a.subsidy_day, 'lead_days', coalesce(a.reorder_lead_days, 7))
    FROM (SELECT app.current_seller_id() AS sid) s LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
$function$;
ALTER FUNCTION public.forecast_calendar_settings() OWNER TO app_definer;   -- the worker reads its seller's row (RLS by claim)
REVOKE ALL ON FUNCTION public.forecast_calendar_settings() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.forecast_calendar_settings() TO authenticated, app_worker;

CREATE TABLE public.product_reorder_points (
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  product_id    uuid NOT NULL,
  as_of         date NOT NULL,
  method        text NOT NULL,
  weekly_demand numeric(14, 2) NOT NULL CONSTRAINT product_reorder_points_demand_check CHECK (weekly_demand >= 0),
  lead_days     smallint NOT NULL,
  lead_demand   numeric(14, 2) NOT NULL,
  safety_stock  numeric(14, 2) NOT NULL,
  reorder_point integer NOT NULL CONSTRAINT product_reorder_points_rop_check CHECK (reorder_point >= 0),
  order_up_to   integer NOT NULL,
  on_hand       integer,
  order_qty     integer,
  evidence      jsonb NOT NULL,
  model_version text NOT NULL,
  updated_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, product_id),
  CONSTRAINT product_reorder_points_product_fk FOREIGN KEY (seller_id, product_id) REFERENCES public.products (seller_id, id) ON DELETE CASCADE
);
COMMENT ON TABLE public.product_reorder_points IS 'the latest reorder point per product from the weekly forecast, with calendar effects (0144)';
CREATE INDEX idx_product_reorder_points_seller_as_of ON public.product_reorder_points (seller_id, as_of);
ALTER TABLE public.product_reorder_points ENABLE ROW LEVEL SECURITY;
CREATE POLICY product_reorder_points_tenant_select ON public.product_reorder_points FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_reorder_points_definer_tenant ON public.product_reorder_points FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.product_reorder_points FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.product_reorder_points TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_reorder_points TO app_definer;
CREATE TRIGGER product_reorder_points_enforce_seller_id BEFORE INSERT OR UPDATE ON public.product_reorder_points
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

-- doc: {as_of, model_version, rows: [{product_id, method, weekly_demand, lead_days, lead_demand, safety_stock, reorder_point, order_up_to, events}]}
CREATE OR REPLACE FUNCTION public.store_reorder_points(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := (p ->> 'as_of')::date; v_ver text := p ->> 'model_version'; n integer; d integer;
BEGIN
  IF v_as_of IS NULL OR coalesce(v_ver, '') = '' OR jsonb_typeof(p -> 'rows') <> 'array' THEN
    RAISE EXCEPTION 'as_of, model_version and rows are required' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p -> 'rows') x
              WHERE NOT EXISTS (SELECT 1 FROM public.products pr WHERE pr.seller_id = v_seller AND pr.id::text = x ->> 'product_id')) THEN
    RAISE EXCEPTION 'a product is not the seller''s' USING ERRCODE = '42501';
  END IF;
  WITH x AS (
    SELECT (r ->> 'product_id')::uuid AS product_id, r ->> 'method' AS method, greatest((r ->> 'weekly_demand')::numeric, 0) AS weekly_demand,
           (r ->> 'lead_days')::smallint AS lead_days, (r ->> 'lead_demand')::numeric AS lead_demand, (r ->> 'safety_stock')::numeric AS safety_stock,
           greatest((r ->> 'reorder_point')::integer, 0) AS rop, greatest((r ->> 'order_up_to')::integer, 0) AS up_to, coalesce(r -> 'events', '[]') AS events
      FROM jsonb_array_elements(p -> 'rows') r
  ), s AS (      -- stock now: the sum of inventory events; none recorded = not tracked
    SELECT x.*, (SELECT sum(e.quantity)::integer FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = x.product_id) AS on_hand
      FROM x
  )
  INSERT INTO public.product_reorder_points (seller_id, product_id, as_of, method, weekly_demand, lead_days, lead_demand, safety_stock,
    reorder_point, order_up_to, on_hand, order_qty, evidence, model_version, updated_at)
  SELECT v_seller, s.product_id, v_as_of, s.method, round(s.weekly_demand, 2), s.lead_days, round(s.lead_demand, 2), round(s.safety_stock, 2),
         s.rop, s.up_to, s.on_hand,
         CASE WHEN s.on_hand IS NULL THEN NULL WHEN s.on_hand <= s.rop THEN greatest(s.up_to - s.on_hand, 0) ELSE 0 END,
         jsonb_build_object('calendar_effects', s.events, 'rule',
           'reorder point = forecast demand over the lead time + the 80% band over the same days (safety); order up to the demand over lead + 7 days + its band, when stock <= reorder point'),
         v_ver, now()
    FROM s
  ON CONFLICT (seller_id, product_id) DO UPDATE SET as_of = EXCLUDED.as_of, method = EXCLUDED.method, weekly_demand = EXCLUDED.weekly_demand,
    lead_days = EXCLUDED.lead_days, lead_demand = EXCLUDED.lead_demand, safety_stock = EXCLUDED.safety_stock, reorder_point = EXCLUDED.reorder_point,
    order_up_to = EXCLUDED.order_up_to, on_hand = EXCLUDED.on_hand, order_qty = EXCLUDED.order_qty, evidence = EXCLUDED.evidence,
    model_version = EXCLUDED.model_version, updated_at = now();
  GET DIAGNOSTICS n = ROW_COUNT;
  -- a product no longer forecast (too little history now, deactivated…) keeps no stale point
  DELETE FROM public.product_reorder_points r WHERE r.seller_id = v_seller
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p -> 'rows') x WHERE x ->> 'product_id' = r.product_id::text);
  GET DIAGNOSTICS d = ROW_COUNT;
  RETURN jsonb_build_object('as_of', v_as_of, 'stored', n, 'removed', d);
END
$function$;
ALTER FUNCTION public.store_reorder_points(jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.store_reorder_points(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.store_reorder_points(jsonb) TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF (EXISTS (SELECT 1 FROM public.sales_forecasts WHERE method = 'calendar_holt')
      OR EXISTS (SELECT 1 FROM public.sales_forecast_backtests WHERE method = 'calendar_holt'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'calendar_holt forecasts exist; rerun with --allow-data-loss to delete them (the next weekly run recomputes)';
  END IF;
END $$;
DELETE FROM public.sales_forecasts WHERE method = 'calendar_holt';
DELETE FROM public.sales_forecast_backtests WHERE method = 'calendar_holt';
DROP FUNCTION IF EXISTS public.store_reorder_points(jsonb);
DROP TABLE IF EXISTS public.product_reorder_points;
DROP FUNCTION IF EXISTS public.forecast_calendar_settings();
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order,holding_cost_pct_month,inflation_adjust,monthly_fixed_costs,wholesale_min_units,tourist_max_span_days,local_mobile_prefixes');
ALTER TABLE public.analytics_settings DROP COLUMN IF EXISTS reorder_lead_days, DROP COLUMN IF EXISTS subsidy_day,
  DROP COLUMN IF EXISTS payday_from_day, DROP COLUMN IF EXISTS tourist_peak_months;
ALTER TABLE public.sales_forecast_backtests DROP CONSTRAINT sales_forecast_backtests_method_check;
ALTER TABLE public.sales_forecast_backtests ADD CONSTRAINT sales_forecast_backtests_method_check
  CHECK (method = ANY (ARRAY['moving_average'::text, 'holt_damped'::text, 'seasonal_ratio'::text, 'none'::text]));
ALTER TABLE public.sales_forecasts DROP CONSTRAINT sales_forecasts_method_check;
ALTER TABLE public.sales_forecasts ADD CONSTRAINT sales_forecasts_method_check
  CHECK (method = ANY (ARRAY['moving_average'::text, 'holt_damped'::text, 'seasonal_ratio'::text]));
