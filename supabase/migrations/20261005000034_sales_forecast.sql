-- =============================================================================
-- 20261005000034_sales_forecast
-- Phase 4 (part 3): sales forecast, seasonal analysis and event effect (PDF §6
-- "seasonal analysis: connect product/category demand to the Events Calendar
-- and seasonality", §21 "seasonal forecast"; each model with definition,
-- training, split, validation, metric, version, fallback, minimum data,
-- explanation).
--
-- public.sales_weekly(as_of, weeks)  weekly actuals (Iranian week: Saturday to
--   Friday, Tehran time) of the seller, each category and each product:
--   revenue, net profit, units; valid completed invoices only (GR-08); only
--   complete weeks before as_of; weeks without sales are 0. INVOKER: RLS.
-- sales_forecasts / sales_forecast_backtests  written by the forecast job
--   (store_sales_forecast, worker only): per scope and metric the chosen method,
--   point forecast and an 80% band from backtest errors; the backtest of every
--   method (WAPE, MASE, bias) on rolling origins, and why one was chosen.
-- public.sales_forecast_accuracy(as_of)  live check: stored forecasts whose
--   week has passed vs what was sold.
-- public.seasonal_profile(as_of)  per category: demand rate in each Persian
--   season vs its average, how many times each season was observed, and the
--   declared product season (products.season) vs the observed peak.
-- public.event_effect(as_of)  past calendar events: daily revenue during the
--   event vs the 28 days before; upcoming events with the mean past effect of
--   their type (no number is claimed without a past occurrence).
-- public.forecast_restock_signals(as_of)  4-week unit forecast vs on hand per
--   product: expected shortfall / risk within the 80% band (dashboard only).
-- public.sales_history_for_forecast(as_of, weeks)  the same history for the
--   worker (definer; the worker cannot read invoices).
-- Down: refused while forecasts exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

/** Start of the Iranian week (Saturday) of a day. */
CREATE FUNCTION app.week_start_sat(p_day date)
RETURNS date
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT p_day - ((extract(dow FROM p_day)::integer + 1) % 7) $$;

/** Persian season of a day (solar-calendar boundaries, Gregorian approximation ±1 day). */
CREATE FUNCTION app.persian_season(p_day date)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN to_char(p_day, 'MM-DD') BETWEEN '03-21' AND '06-21' THEN 'spring'
    WHEN to_char(p_day, 'MM-DD') BETWEEN '06-22' AND '09-22' THEN 'summer'
    WHEN to_char(p_day, 'MM-DD') BETWEEN '09-23' AND '12-21' THEN 'autumn'
    ELSE 'winter' END
$$;

CREATE FUNCTION public.sales_weekly(p_as_of date, p_weeks integer DEFAULT 104)
RETURNS TABLE (scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH bounds AS (
    SELECT app.week_start_sat(p_as_of) - 7 AS last_week,                       -- the last complete week
           app.week_start_sat(p_as_of) - 7 * greatest(1, least(p_weeks, 260)) AS first_week
  ), lines AS (
    SELECT i.seller_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, i.id AS invoice_id,
           i.total_amount, i.net_profit AS invoice_profit, it.product_id, p.category_id,
           it.quantity, it.quantity * it.unit_price - it.discount_amount AS line_revenue, it.net_profit AS line_profit
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN bounds b
    WHERE i.status = 'completed'
      AND i.purchased_at >= app.day_start(b.first_week) AND i.purchased_at < app.day_start(b.last_week + 7)
  ), facts AS (
    -- seller: invoice totals (after wallet) once per invoice; units from the items
    SELECT 'seller' AS scope, NULL::uuid AS scope_id, app.week_start_sat(day) AS wk,
           sum(total_amount) AS revenue, sum(invoice_profit) AS profit, 0::numeric AS units
      FROM (SELECT DISTINCT seller_id, invoice_id, day, total_amount, invoice_profit FROM lines) inv GROUP BY 3
    UNION ALL SELECT 'seller', NULL, app.week_start_sat(day), 0, 0, sum(quantity) FROM lines GROUP BY 3
    UNION ALL SELECT 'category', category_id, app.week_start_sat(day), sum(line_revenue), sum(line_profit), sum(quantity) FROM lines WHERE category_id IS NOT NULL GROUP BY 2, 3
    UNION ALL SELECT 'product', product_id, app.week_start_sat(day), sum(line_revenue), sum(line_profit), sum(quantity) FROM lines GROUP BY 2, 3
  ), agg AS (
    SELECT scope, scope_id, wk, sum(revenue) AS revenue, sum(profit) AS profit, sum(units) AS units FROM facts GROUP BY 1, 2, 3
  ), scopes AS (
    -- each scope from its first week with a sale, so a new product is not padded with zeros
    SELECT scope, scope_id, min(wk) AS first_wk FROM agg GROUP BY 1, 2
  ), grid AS (
    SELECT s.scope, s.scope_id, g::date AS wk
    FROM scopes s CROSS JOIN bounds b CROSS JOIN LATERAL generate_series(s.first_wk, b.last_week, interval '7 days') g
  )
  SELECT g.scope, g.scope_id,
         CASE g.scope WHEN 'seller' THEN NULL
                      WHEN 'category' THEN (SELECT c.name FROM public.product_categories c WHERE c.id = g.scope_id)
                      ELSE (SELECT p.name FROM public.products p WHERE p.id = g.scope_id) END,
         m.metric, g.wk,
         coalesce(CASE m.metric WHEN 'revenue' THEN a.revenue WHEN 'net_profit' THEN a.profit ELSE a.units END, 0)
  FROM grid g
  LEFT JOIN agg a ON a.scope = g.scope AND a.scope_id IS NOT DISTINCT FROM g.scope_id AND a.wk = g.wk
  CROSS JOIN (VALUES ('revenue'), ('net_profit'), ('units')) m(metric)
  ORDER BY 1, 2, 4, 5
$$;

CREATE TABLE public.sales_forecasts (
  id            uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  as_of         date NOT NULL,
  scope         text NOT NULL CHECK (scope IN ('seller', 'category', 'product')),
  scope_id      uuid,
  metric        text NOT NULL CHECK (metric IN ('revenue', 'net_profit', 'units')),
  week_start    date NOT NULL,
  horizon_weeks integer NOT NULL CHECK (horizon_weeks BETWEEN 1 AND 26),
  method        text NOT NULL CHECK (method IN ('moving_average', 'holt_damped', 'seasonal_ratio')),
  yhat          numeric(16, 2) NOT NULL,
  lo            numeric(16, 2) NOT NULL,
  hi            numeric(16, 2) NOT NULL,
  model_version text NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sales_forecasts_scope_id CHECK ((scope = 'seller') = (scope_id IS NULL)),
  CONSTRAINT sales_forecasts_band CHECK (lo <= yhat AND yhat <= hi AND (metric = 'net_profit' OR lo >= 0))
);
CREATE UNIQUE INDEX sales_forecasts_unique ON public.sales_forecasts
  (seller_id, as_of, scope, coalesce(scope_id, '00000000-0000-0000-0000-000000000000'::uuid), metric, week_start);
CREATE INDEX idx_sales_forecasts_seller_week ON public.sales_forecasts (seller_id, scope, metric, week_start);
CREATE INDEX idx_sales_forecasts_seller_created ON public.sales_forecasts (seller_id, created_at DESC);

CREATE TABLE public.sales_forecast_backtests (
  id            uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  as_of         date NOT NULL,
  scope         text NOT NULL CHECK (scope IN ('seller', 'category', 'product')),
  scope_id      uuid,
  metric        text NOT NULL CHECK (metric IN ('revenue', 'net_profit', 'units')),
  method        text NOT NULL CHECK (method IN ('moving_average', 'holt_damped', 'seasonal_ratio', 'none')),
  chosen        boolean NOT NULL DEFAULT false,
  wape          numeric(10, 4),
  mase          numeric(10, 4),
  bias          numeric(10, 4),
  n             integer NOT NULL DEFAULT 0 CHECK (n >= 0),
  detail        jsonb NOT NULL DEFAULT '{}'::jsonb,
  model_version text NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sales_forecast_backtests_scope_id CHECK ((scope = 'seller') = (scope_id IS NULL))
);
CREATE UNIQUE INDEX sales_forecast_backtests_unique ON public.sales_forecast_backtests
  (seller_id, as_of, scope, coalesce(scope_id, '00000000-0000-0000-0000-000000000000'::uuid), metric, method);
CREATE INDEX idx_sales_forecast_backtests_seller_created ON public.sales_forecast_backtests (seller_id, created_at DESC);

ALTER TABLE public.sales_forecasts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sales_forecast_backtests ENABLE ROW LEVEL SECURITY;
CREATE POLICY sales_forecasts_tenant_select ON public.sales_forecasts FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY sales_forecast_backtests_tenant_select ON public.sales_forecast_backtests FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY sales_forecasts_definer_tenant ON public.sales_forecasts FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY sales_forecast_backtests_definer_tenant ON public.sales_forecast_backtests FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER sales_forecasts_enforce_seller_id BEFORE INSERT OR UPDATE ON public.sales_forecasts FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER sales_forecast_backtests_enforce_seller_id BEFORE INSERT OR UPDATE ON public.sales_forecast_backtests FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.sales_forecasts, public.sales_forecast_backtests FROM anon, authenticated;
GRANT SELECT ON public.sales_forecasts, public.sales_forecast_backtests TO authenticated;
GRANT SELECT, INSERT ON public.sales_forecasts, public.sales_forecast_backtests TO app_definer;

/**
 * Stores one forecast run of the caller's seller: {as_of, model_version, duration_ms, forecasts: [...], backtests: [...]}.
 * Idempotent per (seller, as_of): a second run of the same day stores nothing. Every category / product id must be
 * the seller's own. Worker only.
 */
CREATE FUNCTION public.store_sales_forecast(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_as_of  date := (p ->> 'as_of')::date;
  v_ver    text := p ->> 'model_version';
  v_f      integer;
  v_b      integer;
BEGIN
  IF v_as_of IS NULL OR coalesce(v_ver, '') = '' THEN
    RAISE EXCEPTION 'as_of and model_version are required' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.sales_forecast_backtests WHERE seller_id = v_seller AND as_of = v_as_of) THEN
    RETURN jsonb_build_object('duplicate', true, 'as_of', v_as_of);
  END IF;
  IF EXISTS (
    SELECT 1 FROM (SELECT x ->> 'scope' AS scope, (x ->> 'scope_id')::uuid AS sid FROM jsonb_array_elements(coalesce(p -> 'forecasts', '[]') || coalesce(p -> 'backtests', '[]')) x) s
    WHERE (s.scope = 'category' AND NOT EXISTS (SELECT 1 FROM public.product_categories c WHERE c.seller_id = v_seller AND c.id = s.sid))
       OR (s.scope = 'product' AND NOT EXISTS (SELECT 1 FROM public.products pr WHERE pr.seller_id = v_seller AND pr.id = s.sid))) THEN
    RAISE EXCEPTION 'a category or product is not the seller''s' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.sales_forecast_backtests (seller_id, as_of, scope, scope_id, metric, method, chosen, wape, mase, bias, n, detail, model_version)
  SELECT v_seller, v_as_of, x ->> 'scope', (x ->> 'scope_id')::uuid, x ->> 'metric', x ->> 'method', coalesce((x ->> 'chosen')::boolean, false),
         (x ->> 'wape')::numeric, (x ->> 'mase')::numeric, (x ->> 'bias')::numeric, coalesce((x ->> 'n')::integer, 0),
         coalesce(x -> 'detail', '{}'::jsonb), v_ver
  FROM jsonb_array_elements(coalesce(p -> 'backtests', '[]')) x;
  GET DIAGNOSTICS v_b = ROW_COUNT;
  INSERT INTO public.sales_forecasts (seller_id, as_of, scope, scope_id, metric, week_start, horizon_weeks, method, yhat, lo, hi, model_version)
  SELECT v_seller, v_as_of, x ->> 'scope', (x ->> 'scope_id')::uuid, x ->> 'metric', (x ->> 'week_start')::date, (x ->> 'horizon_weeks')::integer,
         x ->> 'method', round((x ->> 'yhat')::numeric, 2), round((x ->> 'lo')::numeric, 2), round((x ->> 'hi')::numeric, 2), v_ver
  FROM jsonb_array_elements(coalesce(p -> 'forecasts', '[]')) x;
  GET DIAGNOSTICS v_f = ROW_COUNT;
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, duration_ms, rows, detail)
  VALUES (v_seller, 'sales_forecast', 'score', v_as_of, (p ->> 'duration_ms')::integer, v_f,
          jsonb_build_object('model_version', v_ver, 'backtests', v_b, 'source', 'model'));
  RETURN jsonb_build_object('duplicate', false, 'as_of', v_as_of, 'forecasts', v_f, 'backtests', v_b);
END
$$;

REVOKE ALL ON FUNCTION public.store_sales_forecast(jsonb) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.store_sales_forecast(jsonb) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.store_sales_forecast(jsonb) TO app_worker;

/** Live check: stored forecasts (latest run that predicted each week) for weeks that are over, against the actuals. */
CREATE FUNCTION public.sales_forecast_accuracy(p_as_of date)
RETURNS TABLE (scope text, metric text, horizon_weeks integer, weeks integer, wape numeric, bias numeric, inside_band numeric)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH f AS (
    SELECT DISTINCT ON (sf.scope, sf.scope_id, sf.metric, sf.week_start) sf.*
    FROM public.sales_forecasts sf
    WHERE sf.week_start + 7 <= p_as_of AND sf.as_of < sf.week_start + 7          -- made before the week was over
    ORDER BY sf.scope, sf.scope_id, sf.metric, sf.week_start, sf.as_of DESC
  ), j AS (
    SELECT f.scope, f.metric, f.horizon_weeks, f.yhat, f.lo, f.hi, a.value AS y
    FROM f JOIN public.sales_weekly(p_as_of, 260) a
      ON a.scope = f.scope AND a.scope_id IS NOT DISTINCT FROM f.scope_id AND a.metric = f.metric AND a.week_start = f.week_start
  )
  SELECT scope, metric, horizon_weeks, count(*)::integer,
         round(sum(abs(yhat - y)) / nullif(sum(abs(y)), 0), 4),
         round(sum(yhat - y) / nullif(sum(abs(y)), 0), 4),
         round(avg(CASE WHEN y BETWEEN lo AND hi THEN 1 ELSE 0 END), 4)
  FROM j GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
$$;

/**
 * Seasonality per category: units per covered day in each Persian season vs the category's overall rate
 * (index 1 = average). seasons_observed says how often each season appears in the history; with one
 * occurrence a season index mixes trend and season and is marked low confidence.
 */
CREATE FUNCTION public.seasonal_profile(p_as_of date)
RETURNS TABLE (category_id uuid, category_name text, season text, units numeric, revenue numeric, covered_days integer,
               occurrences integer, units_per_day numeric, season_index numeric, declared_season text, confidence text)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH sales AS (
    SELECT p.category_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, it.quantity,
           it.quantity * it.unit_price - it.discount_amount AS revenue
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) AND p.category_id IS NOT NULL
  ), span AS (
    SELECT min(day) AS first_day FROM sales
  ), days AS (
    SELECT d::date AS day, app.persian_season(d::date) AS season,
           -- a season occurrence = the solar year it starts in (winter spans two Gregorian years)
           extract(year FROM d::date - 79)::integer AS solar_year
    FROM span CROSS JOIN LATERAL generate_series(span.first_day, p_as_of - 1, interval '1 day') d
  ), cover AS (
    -- an occurrence needs at least 30 covered days of that season in that solar year
    SELECT season, sum(n)::integer AS covered_days, count(*) FILTER (WHERE n >= 30)::integer AS occurrences
    FROM (SELECT season, solar_year, count(*) AS n FROM days GROUP BY 1, 2) y GROUP BY 1
  ), cats AS (
    SELECT c.id, c.name,
           (SELECT mode() WITHIN GROUP (ORDER BY pr.season) FROM public.products pr WHERE pr.seller_id = c.seller_id AND pr.category_id = c.id AND pr.season IS NOT NULL) AS declared
    FROM public.product_categories c WHERE EXISTS (SELECT 1 FROM sales s WHERE s.category_id = c.id)
  ), per AS (
    SELECT ca.id, ca.name, cv.season, cv.covered_days, cv.occurrences, ca.declared,
           coalesce(sum(s.quantity), 0)::numeric AS units, coalesce(sum(s.revenue), 0) AS revenue
    FROM cats ca CROSS JOIN cover cv
    LEFT JOIN sales s ON s.category_id = ca.id AND app.persian_season(s.day) = cv.season
    GROUP BY ca.id, ca.name, cv.season, cv.covered_days, cv.occurrences, ca.declared
  )
  SELECT id, name, season, units, revenue, covered_days, occurrences,
         round(units / nullif(covered_days, 0), 4),
         round((units / nullif(covered_days, 0)) / nullif(sum(units) OVER (PARTITION BY id) / nullif(sum(covered_days) OVER (PARTITION BY id), 0), 0), 3),
         declared,
         CASE WHEN covered_days < 45 THEN 'insufficient' WHEN occurrences < 2 THEN 'low' ELSE 'medium' END
  FROM per ORDER BY name, CASE season WHEN 'spring' THEN 1 WHEN 'summer' THEN 2 WHEN 'autumn' THEN 3 ELSE 4 END
$$;

/**
 * Calendar events: for each past event the mean daily revenue during it vs the 28 days before it
 * (effect = ratio − 1); for each upcoming event (next 90 days) the mean past effect of its type and
 * how many past events that rests on. Nothing is claimed without a past occurrence.
 */
CREATE FUNCTION public.event_effect(p_as_of date)
RETURNS TABLE (event_id uuid, title text, type text, event_date date, end_date date, status text,
               event_daily_revenue numeric, baseline_daily_revenue numeric, effect numeric, past_events_of_type integer)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH ev AS (
    SELECT e.id, e.title, e.type, e.event_date, coalesce(e.end_date, e.event_date) AS end_day,
           CASE WHEN coalesce(e.end_date, e.event_date) < p_as_of THEN 'past'
                WHEN e.event_date <= p_as_of THEN 'ongoing' ELSE 'upcoming' END AS status
    FROM public.events_calendar e
    WHERE e.event_date < p_as_of + 90 AND coalesce(e.end_date, e.event_date) >= p_as_of - 730
  ), daily AS (
    SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(i.total_amount) AS revenue
    FROM public.v_valid_invoices i WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) GROUP BY 1
  ), past AS (
    SELECT ev.id,
           (SELECT coalesce(sum(d.revenue), 0) FROM daily d WHERE d.day BETWEEN ev.event_date AND ev.end_day) / (ev.end_day - ev.event_date + 1) AS during,
           (SELECT coalesce(sum(d.revenue), 0) FROM daily d WHERE d.day BETWEEN ev.event_date - 28 AND ev.event_date - 1) / 28 AS before
    FROM ev WHERE ev.status = 'past'
  ), by_type AS (
    SELECT ev.type, count(*)::integer AS n, avg(p.during / nullif(p.before, 0) - 1) AS mean_effect
    FROM ev JOIN past p ON p.id = ev.id WHERE p.before > 0 GROUP BY 1
  )
  SELECT ev.id, ev.title, ev.type, ev.event_date, CASE WHEN ev.end_day <> ev.event_date THEN ev.end_day END, ev.status,
         round(p.during, 0), round(p.before, 0),
         round(CASE WHEN ev.status = 'past' THEN p.during / nullif(p.before, 0) - 1 ELSE bt.mean_effect END, 3),
         coalesce(bt.n, 0)
  FROM ev LEFT JOIN past p ON p.id = ev.id LEFT JOIN by_type bt ON bt.type = ev.type
  ORDER BY ev.event_date
$$;

/**
 * Restock signal from the forecast (PDF §6: "forecast demand above stock"): per active product, the
 * latest stored 4-week unit forecast vs on hand. expected_shortfall when the point forecast exceeds
 * stock; band_risk when only the upper 80% bound does. A dashboard alert, never a customer message.
 */
CREATE FUNCTION public.forecast_restock_signals(p_as_of date)
RETURNS TABLE (product_id uuid, sku text, product_name text, on_hand integer, forecast_units numeric, forecast_hi numeric,
               weeks integer, method text, signal text, forecast_as_of date)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH run AS (
    SELECT max(as_of) AS as_of FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of
  ), f AS (
    SELECT sf.scope_id, sum(sf.yhat) AS units, sum(sf.hi) AS hi, count(*)::integer AS weeks, min(sf.method) AS method, max(sf.as_of) AS as_of
    FROM public.sales_forecasts sf JOIN run ON sf.as_of = run.as_of
    WHERE sf.scope = 'product' AND sf.metric = 'units' AND sf.horizon_weeks <= 4
    GROUP BY sf.scope_id
  )
  SELECT ii.product_id, ii.sku, ii.product_name, ii.on_hand, round(f.units, 1), round(f.hi, 1), f.weeks, f.method,
         CASE WHEN f.units > ii.on_hand THEN 'expected_shortfall' WHEN f.hi > ii.on_hand THEN 'band_risk' ELSE 'covered' END,
         f.as_of
  FROM public.inventory_intelligence(p_as_of) ii JOIN f ON f.scope_id = ii.product_id
  ORDER BY CASE WHEN f.units > ii.on_hand THEN 0 WHEN f.hi > ii.on_hand THEN 1 ELSE 2 END, f.units - ii.on_hand DESC
$$;

REVOKE ALL ON FUNCTION public.sales_weekly(date, integer), public.sales_forecast_accuracy(date), public.seasonal_profile(date), public.event_effect(date),
  public.forecast_restock_signals(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sales_weekly(date, integer), public.sales_forecast_accuracy(date), public.seasonal_profile(date), public.event_effect(date),
  public.forecast_restock_signals(date) TO authenticated, app_definer;

/** The weekly history for the forecast job (the worker cannot read invoices itself). Worker only; the caller's seller only. */
CREATE FUNCTION public.sales_history_for_forecast(p_as_of date, p_weeks integer DEFAULT 104)
RETURNS TABLE (scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$ SELECT w.* FROM public.sales_weekly(p_as_of, p_weeks) w WHERE app.require_seller() IS NOT NULL $$;

REVOKE ALL ON FUNCTION public.sales_history_for_forecast(date, integer) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.sales_history_for_forecast(date, integer) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.sales_history_for_forecast(date, integer) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.sales_forecasts) OR EXISTS (SELECT 1 FROM public.sales_forecast_backtests))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0034: sales forecasts exist (use --allow-data-loss after exporting)';
  END IF;
END $$;
DELETE FROM public.ml_runs WHERE model_key = 'sales_forecast';
DROP FUNCTION IF EXISTS public.forecast_restock_signals(date);
DROP FUNCTION IF EXISTS public.sales_history_for_forecast(date, integer);
DROP FUNCTION IF EXISTS public.event_effect(date);
DROP FUNCTION IF EXISTS public.seasonal_profile(date);
DROP FUNCTION IF EXISTS public.sales_forecast_accuracy(date);
DROP FUNCTION IF EXISTS public.store_sales_forecast(jsonb);
DROP TABLE IF EXISTS public.sales_forecast_backtests;
DROP TABLE IF EXISTS public.sales_forecasts;
DROP FUNCTION IF EXISTS public.sales_weekly(date, integer);
DROP FUNCTION IF EXISTS app.persian_season(date);
DROP FUNCTION IF EXISTS app.week_start_sat(date);
