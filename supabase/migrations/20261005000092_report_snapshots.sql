-- =============================================================================
-- 20261005000092_report_snapshots
-- Three pages computed a year of sales live on every view: returns
-- (return_rates, 7 groupings), repeat purchase (replenishment_report) and
-- discount response (product_discount_response). On a store with 50k
-- customers / 300k invoices that is 2.4-4.4 s a view; on a small store
-- under 0.1 s. Like RFM and the basket (0072-0077) they are now computed
-- each night and read back while still true.
-- - report_snapshots: one row per (seller, report, as_of, params) with the
--   result as rows of jsonb. No names or contact details: the returns
--   report's per-customer rows are stored without a label, which is read
--   live (so an erased customer never shows from a snapshot).
-- - Still true = app.sales_snapshot_current (no invoice, item, product or
--   analysis setting changed since; 15-minute margin), and for returns also
--   no customer changed and the return reasons are the same in number and
--   none edited since. Otherwise the page computes live, as before.
-- - public.store_report_snapshots(as_of) (worker only, app_definer) computes
--   them for the day: returns for the page's 90/180/365 days, the other two
--   with their defaults; drops snapshots older than 90 days. Nightly step
--   scripts/jobs/refresh-reports.mjs.
-- - public.return_rates_fast / replenishment_report_fast /
--   product_discount_response_fast: the same columns and order as the live
--   functions; the pages call these.
-- Down: drops the snapshots (recomputed from the data; nothing is lost).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.report_snapshots (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  report      text NOT NULL CONSTRAINT report_snapshots_report_check
                CHECK (report IN ('return_rates', 'replenishment', 'product_discount_response')),
  as_of       date NOT NULL,
  params      text NOT NULL DEFAULT '',
  computed_at timestamptz NOT NULL DEFAULT now(),
  basis       jsonb NOT NULL DEFAULT '{}'::jsonb,
  rows        jsonb NOT NULL,
  PRIMARY KEY (seller_id, report, as_of, params)
);
CREATE INDEX idx_report_snapshots_seller_computed ON public.report_snapshots (seller_id, computed_at);
ALTER TABLE public.report_snapshots ENABLE ROW LEVEL SECURITY;
CREATE POLICY report_snapshots_tenant_select ON public.report_snapshots FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY report_snapshots_definer_tenant ON public.report_snapshots FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.report_snapshots FROM anon, authenticated;
GRANT SELECT ON public.report_snapshots TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.report_snapshots TO app_definer;

-- the row shapes of the three reports (to read the stored rows back with their types)
CREATE TYPE app.return_rate_row AS (dimension text, key text, label text, orders integer, returned integer, rate numeric,
  lo numeric, hi numeric, verdict text, return_cost numeric, reasons jsonb);
CREATE TYPE app.replenishment_row AS (product_id uuid, product_name text, sku text, is_active boolean, replenish_days smallint,
  buyers integer, repeat_buyers integer, intervals integer, median_days numeric, cv numeric, verdict text, cycle_days integer,
  source text, due_customers integer);
CREATE TYPE app.discount_response_row AS (product_id uuid, sku text, product_name text, category_id uuid, weeks integer,
  discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, source text,
  base_weekly_units numeric, price numeric, cost numeric, recommended_depth_pct numeric, delta_np_per_week numeric, verdict text,
  evidence jsonb);
GRANT USAGE ON TYPE app.return_rate_row, app.replenishment_row, app.discount_response_row TO authenticated, app_definer;

-- the stored rows of a report while they still hold, else NULL
CREATE OR REPLACE FUNCTION app.report_snapshot(p_report text, p_as_of date, p_params text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT s.rows
  FROM public.report_snapshots s
  WHERE s.seller_id = (SELECT app.current_seller_id()) AND s.report = p_report AND s.as_of = p_as_of AND s.params = p_params
    AND app.sales_snapshot_current(s.seller_id, p_as_of, s.computed_at, true)
    AND (s.report <> 'return_rates' OR (
          NOT EXISTS (SELECT 1 FROM public.customers c WHERE c.seller_id = s.seller_id AND c.updated_at > s.computed_at - interval '15 minutes')
      AND NOT EXISTS (SELECT 1 FROM public.return_reasons r WHERE r.seller_id = s.seller_id AND r.updated_at > s.computed_at - interval '15 minutes')
      AND (SELECT count(*) FROM public.return_reasons r WHERE r.seller_id = s.seller_id) = (s.basis ->> 'return_reasons')::bigint))
$function$;
REVOKE ALL ON FUNCTION app.report_snapshot(text, date, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.report_snapshot(text, date, text) TO authenticated, app_definer;

-- the pages' reads: the night's rows while they hold (same columns, same order), else live
CREATE OR REPLACE FUNCTION public.return_rates_fast(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(dimension text, key text, label text, orders integer, returned integer, rate numeric, lo numeric, hi numeric,
               verdict text, return_cost numeric, reasons jsonb)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v jsonb := app.report_snapshot('return_rates', p_as_of, p_days::text);
BEGIN
  IF v IS NULL THEN
    RETURN QUERY SELECT * FROM public.return_rates(p_as_of, p_days);
    RETURN;
  END IF;
  -- a customer's name is never stored: read now
  RETURN QUERY
    SELECT r.dimension, r.key,
           CASE WHEN r.dimension = 'customer'
                THEN (SELECT coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code)
                        FROM public.customers cu WHERE cu.id = r.key::uuid)
                ELSE r.label END,
           r.orders, r.returned, r.rate, r.lo, r.hi, r.verdict, r.return_cost, r.reasons
    FROM jsonb_populate_recordset(NULL::app.return_rate_row, v) WITH ORDINALITY AS r
    ORDER BY r.ordinality;
END $function$;

CREATE OR REPLACE FUNCTION public.replenishment_report_fast(p_as_of date)
 RETURNS TABLE(product_id uuid, product_name text, sku text, is_active boolean, replenish_days smallint, buyers integer,
               repeat_buyers integer, intervals integer, median_days numeric, cv numeric, verdict text, cycle_days integer,
               source text, due_customers integer)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v jsonb := app.report_snapshot('replenishment', p_as_of, '');
BEGIN
  IF v IS NULL THEN
    RETURN QUERY SELECT * FROM public.replenishment_report(p_as_of);
    RETURN;
  END IF;
  RETURN QUERY
    SELECT r.product_id, r.product_name, r.sku, r.is_active, r.replenish_days, r.buyers, r.repeat_buyers, r.intervals,
           r.median_days, r.cv, r.verdict, r.cycle_days, r.source, r.due_customers
    FROM jsonb_populate_recordset(NULL::app.replenishment_row, v) WITH ORDINALITY AS r
    ORDER BY r.ordinality;
END $function$;

CREATE OR REPLACE FUNCTION public.product_discount_response_fast(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(product_id uuid, sku text, product_name text, category_id uuid, weeks integer, discounted_weeks integer,
               avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, source text, base_weekly_units numeric,
               price numeric, cost numeric, recommended_depth_pct numeric, delta_np_per_week numeric, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v jsonb := app.report_snapshot('product_discount_response', p_as_of, p_days::text);
BEGIN
  IF v IS NULL THEN
    RETURN QUERY SELECT * FROM public.product_discount_response(p_as_of, p_days);
    RETURN;
  END IF;
  RETURN QUERY
    SELECT r.product_id, r.sku, r.product_name, r.category_id, r.weeks, r.discounted_weeks, r.avg_discount_pct, r.slope,
           r.slope_lo, r.slope_hi, r.source, r.base_weekly_units, r.price, r.cost, r.recommended_depth_pct, r.delta_np_per_week,
           r.verdict, r.evidence
    FROM jsonb_populate_recordset(NULL::app.discount_response_row, v) WITH ORDINALITY AS r
    ORDER BY r.ordinality;
END $function$;
REVOKE ALL ON FUNCTION public.return_rates_fast(date, integer), public.replenishment_report_fast(date),
  public.product_discount_response_fast(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.return_rates_fast(date, integer), public.replenishment_report_fast(date),
  public.product_discount_response_fast(date, integer) TO authenticated, app_definer;

-- the nightly step: the three reports of the day for the seller of the claim
CREATE OR REPLACE FUNCTION public.store_report_snapshots(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_days   integer;
  v_n      integer := 0;
  v_purged integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  FOREACH v_days IN ARRAY ARRAY[90, 180, 365] LOOP          -- the returns page's periods
    INSERT INTO public.report_snapshots (seller_id, report, as_of, params, computed_at, basis, rows)
    SELECT v_seller, 'return_rates', p_as_of, v_days::text, now(),
           jsonb_build_object('return_reasons', (SELECT count(*) FROM public.return_reasons r WHERE r.seller_id = v_seller)),
           coalesce(jsonb_agg(to_jsonb(t) - 'ord' || CASE WHEN t.dimension = 'customer' THEN '{"label": null}'::jsonb ELSE '{}'::jsonb END
                              ORDER BY t.ord), '[]'::jsonb)
    FROM public.return_rates(p_as_of, v_days) WITH ORDINALITY AS t(dimension, key, label, orders, returned, rate, lo, hi, verdict,
                                                                     return_cost, reasons, ord)
    ON CONFLICT (seller_id, report, as_of, params) DO UPDATE
      SET computed_at = EXCLUDED.computed_at, basis = EXCLUDED.basis, rows = EXCLUDED.rows;
    v_n := v_n + 1;
  END LOOP;
  INSERT INTO public.report_snapshots (seller_id, report, as_of, params, computed_at, rows)
  SELECT v_seller, 'replenishment', p_as_of, '', now(), coalesce(jsonb_agg(to_jsonb(t) - 'ord' ORDER BY t.ord), '[]'::jsonb)
  FROM public.replenishment_report(p_as_of) WITH ORDINALITY AS t(product_id, product_name, sku, is_active, replenish_days, buyers,
       repeat_buyers, intervals, median_days, cv, verdict, cycle_days, source, due_customers, ord)
  ON CONFLICT (seller_id, report, as_of, params) DO UPDATE SET computed_at = EXCLUDED.computed_at, rows = EXCLUDED.rows;
  INSERT INTO public.report_snapshots (seller_id, report, as_of, params, computed_at, rows)
  SELECT v_seller, 'product_discount_response', p_as_of, '365', now(), coalesce(jsonb_agg(to_jsonb(t) - 'ord' ORDER BY t.ord), '[]'::jsonb)
  FROM public.product_discount_response(p_as_of, 365) WITH ORDINALITY AS t(product_id, sku, product_name, category_id, weeks,
       discounted_weeks, avg_discount_pct, slope, slope_lo, slope_hi, source, base_weekly_units, price, cost, recommended_depth_pct,
       delta_np_per_week, verdict, evidence, ord)
  ON CONFLICT (seller_id, report, as_of, params) DO UPDATE SET computed_at = EXCLUDED.computed_at, rows = EXCLUDED.rows;
  v_n := v_n + 2;
  DELETE FROM public.report_snapshots WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  GET DIAGNOSTICS v_purged = ROW_COUNT;
  RETURN jsonb_build_object('as_of', p_as_of, 'stored', v_n, 'purged', v_purged);
END $function$;
ALTER FUNCTION public.store_report_snapshots(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.store_report_snapshots(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.store_report_snapshots(date) TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.store_report_snapshots(date);
DROP FUNCTION IF EXISTS public.product_discount_response_fast(date, integer);
DROP FUNCTION IF EXISTS public.replenishment_report_fast(date);
DROP FUNCTION IF EXISTS public.return_rates_fast(date, integer);
DROP FUNCTION IF EXISTS app.report_snapshot(text, date, text);
DROP TYPE IF EXISTS app.discount_response_row;
DROP TYPE IF EXISTS app.replenishment_row;
DROP TYPE IF EXISTS app.return_rate_row;
DROP TABLE IF EXISTS public.report_snapshots;
