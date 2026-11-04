-- =============================================================================
-- 20261005000126_history_retention
-- Hundreds of stores on one database: the nightly per-day outputs must not grow
-- without end. ml_predictions alone keeps one row per customer, model and day
-- (400 stores × 600 customers × 3 models = 720k rows a night, ~260M a year).
-- public.purge_history(as_of), nightly per store (job purge-history), keeps
-- what is read and drops the rest; the reference day is the store's latest
-- output (never later than as_of), so a store that stopped scoring keeps the
-- history its last evaluation needs.
-- The rule for days older than 14: the last day of each week is kept for 90
-- days (a page or API call about an older day reads the run before it), longer
-- where something still reads it:
--   ml_predictions: also while an evaluation can reach it (as_of + horizon +
--     35 days) — ml_evaluate scores a prediction against its own window, so an
--     older weekly snapshot is evaluated exactly; and for churn, the very day
--     each campaign's uplift cells read (latest prediction on or before the
--     campaign started), so uplift training sees the same data.
--   sales_forecasts: also the forecasts the accuracy report reads (per week the
--     latest one made before the week ended); none for weeks over 400 days old.
--   customer_metrics_daily, inventory_metrics_daily, sales_forecast_backtests:
--     the rule as it is (the snapshots' own 90-day purge stays as it was).
--   product_affinity_rules 30 days, insight_runs 90, ml_runs 400 (read at their
--     latest only).
-- Measured on 400 synthetic stores (docs/operations.md): about 1 GB of these
-- outputs a night before this; bounded to about 60 MB a store after.
-- Autovacuum: tables rewritten every night are vacuumed and analyzed after 5% /
-- 2% changes (default 20% / 10%: a large table waits too long and the planner
-- works from stale counts); the sales tables are analyzed after 2%.
-- Down: drops the function, takes back the DELETE grants, resets the storage
-- options. Rows already purged do not come back (they were derived outputs:
-- the nightly jobs compute them again from the sales).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

GRANT DELETE ON public.ml_predictions, public.sales_forecasts, public.sales_forecast_backtests, public.insight_runs, public.ml_runs TO app_definer;

CREATE OR REPLACE FUNCTION public.purge_history(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_ref date; v_n bigint; k text;
  n_pred bigint := 0; n_fc bigint := 0; n_cm bigint := 0; n_im bigint := 0; n_rules bigint := 0; n_bt bigint := 0; n_ins bigint := 0; n_runs bigint := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'as_of is required' USING ERRCODE = '22023'; END IF;

  -- predictions, per model (each its own horizon and latest day)
  FOR k IN SELECT DISTINCT p.model_key FROM public.ml_predictions p WHERE p.seller_id = v_seller LOOP
    SELECT least(p_as_of, max(p.as_of)) INTO v_ref FROM public.ml_predictions p WHERE p.seller_id = v_seller AND p.model_key = k;
    WITH week_last AS (
      SELECT max(p.as_of) AS d FROM public.ml_predictions p WHERE p.seller_id = v_seller AND p.model_key = k GROUP BY date_trunc('week', p.as_of)
    ), campaign_day AS (
      SELECT (SELECT max(x.as_of) FROM public.ml_predictions x
               WHERE x.seller_id = v_seller AND x.model_key = k AND x.as_of <= (c.starts_at AT TIME ZONE app.business_tz())::date) AS d
      FROM public.campaigns c WHERE c.seller_id = v_seller AND c.starts_at IS NOT NULL AND k = 'churn_logreg'
    )
    DELETE FROM public.ml_predictions p
     WHERE p.seller_id = v_seller AND p.model_key = k AND p.as_of < v_ref - 14
       AND NOT (p.as_of >= v_ref - greatest(90, p.horizon_days + 35) AND p.as_of IN (SELECT d FROM week_last))
       AND NOT EXISTS (SELECT 1 FROM campaign_day cd WHERE cd.d = p.as_of);
    GET DIAGNOSTICS v_n = ROW_COUNT;
    n_pred := n_pred + v_n;
  END LOOP;

  -- forecasts: older than 14 days, a whole weekly run for 90 days, else only what the accuracy report reads
  SELECT least(p_as_of, max(f.as_of)) INTO v_ref FROM public.sales_forecasts f WHERE f.seller_id = v_seller;
  IF v_ref IS NOT NULL THEN
    DELETE FROM public.sales_forecasts f
     WHERE f.seller_id = v_seller AND f.as_of < v_ref - 14
       AND (f.week_start < v_ref - 400
            OR (NOT (f.as_of >= v_ref - 90 AND f.as_of IN (SELECT max(x.as_of) FROM public.sales_forecasts x WHERE x.seller_id = v_seller GROUP BY date_trunc('week', x.as_of)))
                AND EXISTS (SELECT 1 FROM public.sales_forecasts g
                             WHERE g.seller_id = f.seller_id AND g.scope = f.scope AND g.scope_id IS NOT DISTINCT FROM f.scope_id
                               AND g.metric = f.metric AND g.week_start = f.week_start AND g.as_of > f.as_of AND g.as_of < g.week_start + 7)));
    GET DIAGNOSTICS n_fc = ROW_COUNT;
  END IF;
  SELECT least(p_as_of, max(b.as_of)) INTO v_ref FROM public.sales_forecast_backtests b WHERE b.seller_id = v_seller;
  IF v_ref IS NOT NULL THEN
    DELETE FROM public.sales_forecast_backtests b
     WHERE b.seller_id = v_seller AND b.as_of < v_ref - 14
       AND NOT (b.as_of >= v_ref - 90 AND b.as_of IN (SELECT max(x.as_of) FROM public.sales_forecast_backtests x WHERE x.seller_id = v_seller GROUP BY date_trunc('week', x.as_of)));
    GET DIAGNOSTICS n_bt = ROW_COUNT;
  END IF;

  -- metric snapshots: daily for 14 days, then the last day of each week (the 90-day purge stays)
  SELECT least(p_as_of, max(m.as_of)) INTO v_ref FROM public.customer_metrics_daily m WHERE m.seller_id = v_seller;
  IF v_ref IS NOT NULL THEN
    DELETE FROM public.customer_metrics_daily m
     WHERE m.seller_id = v_seller AND m.as_of < v_ref - 14
       AND m.as_of NOT IN (SELECT max(x.as_of) FROM public.customer_metrics_daily x WHERE x.seller_id = v_seller GROUP BY date_trunc('week', x.as_of));
    GET DIAGNOSTICS n_cm = ROW_COUNT;
  END IF;
  SELECT least(p_as_of, max(m.as_of)) INTO v_ref FROM public.inventory_metrics_daily m WHERE m.seller_id = v_seller;
  IF v_ref IS NOT NULL THEN
    DELETE FROM public.inventory_metrics_daily m
     WHERE m.seller_id = v_seller AND m.as_of < v_ref - 14
       AND m.as_of NOT IN (SELECT max(x.as_of) FROM public.inventory_metrics_daily x WHERE x.seller_id = v_seller GROUP BY date_trunc('week', x.as_of));
    GET DIAGNOSTICS n_im = ROW_COUNT;
  END IF;

  -- read at their latest only
  SELECT least(p_as_of, max(r.as_of)) INTO v_ref FROM public.product_affinity_rules r WHERE r.seller_id = v_seller;
  DELETE FROM public.product_affinity_rules r WHERE r.seller_id = v_seller AND r.as_of < v_ref - 30;
  GET DIAGNOSTICS n_rules = ROW_COUNT;
  SELECT least(p_as_of, max(i.as_of)) INTO v_ref FROM public.insight_runs i WHERE i.seller_id = v_seller;
  DELETE FROM public.insight_runs i WHERE i.seller_id = v_seller AND i.as_of < v_ref - 90;
  GET DIAGNOSTICS n_ins = ROW_COUNT;
  SELECT least(p_as_of, max(r.created_at)::date) INTO v_ref FROM public.ml_runs r WHERE r.seller_id = v_seller;
  DELETE FROM public.ml_runs r WHERE r.seller_id = v_seller AND r.created_at < app.day_start(v_ref - 400);
  GET DIAGNOSTICS n_runs = ROW_COUNT;

  RETURN jsonb_build_object('as_of', p_as_of, 'ml_predictions', n_pred, 'sales_forecasts', n_fc, 'sales_forecast_backtests', n_bt,
    'customer_metrics_daily', n_cm, 'inventory_metrics_daily', n_im, 'product_affinity_rules', n_rules, 'insight_runs', n_ins, 'ml_runs', n_runs);
END
$function$;
ALTER FUNCTION public.purge_history(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.purge_history(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.purge_history(date) TO app_worker;

-- tables rewritten every night: vacuum and analyze sooner than the 20% / 10% default
ALTER TABLE public.customer_metrics_daily SET (autovacuum_vacuum_scale_factor = 0.05, autovacuum_analyze_scale_factor = 0.02);
ALTER TABLE public.inventory_metrics_daily SET (autovacuum_vacuum_scale_factor = 0.05, autovacuum_analyze_scale_factor = 0.02);
ALTER TABLE public.ml_predictions SET (autovacuum_vacuum_scale_factor = 0.05, autovacuum_analyze_scale_factor = 0.02);
ALTER TABLE public.sales_forecasts SET (autovacuum_vacuum_scale_factor = 0.05, autovacuum_analyze_scale_factor = 0.02);
ALTER TABLE public.campaign_assignments SET (autovacuum_vacuum_scale_factor = 0.05, autovacuum_analyze_scale_factor = 0.02);
-- growing sales tables: fresh planner counts per store
ALTER TABLE public.invoices SET (autovacuum_analyze_scale_factor = 0.02);
ALTER TABLE public.invoice_items SET (autovacuum_analyze_scale_factor = 0.02);
ALTER TABLE public.customers SET (autovacuum_analyze_scale_factor = 0.02);

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
ALTER TABLE public.customers RESET (autovacuum_analyze_scale_factor);
ALTER TABLE public.invoice_items RESET (autovacuum_analyze_scale_factor);
ALTER TABLE public.invoices RESET (autovacuum_analyze_scale_factor);
ALTER TABLE public.campaign_assignments RESET (autovacuum_vacuum_scale_factor, autovacuum_analyze_scale_factor);
ALTER TABLE public.sales_forecasts RESET (autovacuum_vacuum_scale_factor, autovacuum_analyze_scale_factor);
ALTER TABLE public.ml_predictions RESET (autovacuum_vacuum_scale_factor, autovacuum_analyze_scale_factor);
ALTER TABLE public.inventory_metrics_daily RESET (autovacuum_vacuum_scale_factor, autovacuum_analyze_scale_factor);
ALTER TABLE public.customer_metrics_daily RESET (autovacuum_vacuum_scale_factor, autovacuum_analyze_scale_factor);
DROP FUNCTION IF EXISTS public.purge_history(date);
REVOKE DELETE ON public.ml_predictions, public.sales_forecasts, public.sales_forecast_backtests, public.insight_runs, public.ml_runs FROM app_definer;
