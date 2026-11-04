-- =============================================================================
-- 20261005000142_market_segments
-- Southern bazaar customers: local, tourist or wholesaler. Explainable rules,
-- no model (GR-09); per seller; valid completed invoices only (GR-08).
-- - analytics_settings: wholesale_min_units (units per order; NULL = 4x the
--   store's own median order, at least 6), tourist_max_span_days (7) and
--   local_mobile_prefixes (e.g. {0917,0916}; NULL = derived: the region-coded
--   MCI prefixes 0911-0918 that make up 20%+ of the phones of established
--   customers, i.e. those who bought in 2+ different months).
-- - public.market_segments(as_of): per customer, in this order:
--     wholesaler   2+ orders on 2+ days, median units per order >= the threshold;
--     tourist      every purchase within tourist_max_span_days, one season only
--                  (Jalali quarters), and a region-coded mobile prefix that is
--                  not local; «high» confidence with 2+ orders in that span;
--     local        purchases in 2+ different months over 30+ days, ordinary
--                  basket size;
--     unclassified otherwise (one visit with a local or non-regional number…),
--                  with the reason.
--   Irancell/Rightel numbers (090x, 093x, 099x…) carry no region: the prefix is
--   then «unknown» and never makes a tourist.
-- - customer_market_segments: the nightly result per customer (written by
--   public.refresh_market_segments, called from the analytics job), so pages
--   and /api/v1/analytics/segments read it without recomputing.
-- Down: drops the table, the functions and the settings (recomputable).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.analytics_settings
  ADD COLUMN wholesale_min_units numeric(10, 2) CONSTRAINT analytics_settings_wholesale_min_units_check CHECK (wholesale_min_units > 0),
  ADD COLUMN tourist_max_span_days smallint NOT NULL DEFAULT 7 CONSTRAINT analytics_settings_tourist_span_check CHECK (tourist_max_span_days BETWEEN 1 AND 30),
  ADD COLUMN local_mobile_prefixes text[] CONSTRAINT analytics_settings_local_prefixes_check
    CHECK (local_mobile_prefixes IS NULL OR (cardinality(local_mobile_prefixes) <= 20 AND array_to_string(local_mobile_prefixes, ',') ~ '^(09[0-9]{2})(,09[0-9]{2})*$'));
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order,holding_cost_pct_month,inflation_adjust,monthly_fixed_costs,wholesale_min_units,tourist_max_span_days,local_mobile_prefixes');

CREATE TABLE public.customer_market_segments (
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  customer_id    uuid NOT NULL,
  market_segment text NOT NULL CONSTRAINT customer_market_segments_segment_check
    CHECK (market_segment IN ('local', 'tourist', 'wholesaler', 'unclassified')),
  confidence     text NOT NULL CONSTRAINT customer_market_segments_confidence_check CHECK (confidence IN ('high', 'medium', 'low')),
  evidence       jsonb NOT NULL,
  as_of          date NOT NULL,
  updated_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, customer_id),
  CONSTRAINT customer_market_segments_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id) ON DELETE CASCADE
);
COMMENT ON TABLE public.customer_market_segments IS 'local / tourist / wholesaler per customer, with the evidence; rebuilt nightly (0142)';
CREATE INDEX idx_customer_market_segments_seller_segment ON public.customer_market_segments (seller_id, market_segment);
CREATE INDEX idx_customer_market_segments_seller_updated ON public.customer_market_segments (seller_id, updated_at);
ALTER TABLE public.customer_market_segments ENABLE ROW LEVEL SECURITY;
CREATE POLICY customer_market_segments_tenant_select ON public.customer_market_segments FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customer_market_segments_definer_tenant ON public.customer_market_segments FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.customer_market_segments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.customer_market_segments TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.customer_market_segments TO app_definer;
CREATE TRIGGER customer_market_segments_enforce_seller_id BEFORE INSERT OR UPDATE ON public.customer_market_segments
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

CREATE OR REPLACE FUNCTION public.market_segments(p_as_of date)
 RETURNS TABLE(customer_id uuid, market_segment text, confidence text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT a.wholesale_min_units, coalesce(a.tourist_max_span_days, 7) AS span_max, a.local_mobile_prefixes
      FROM (SELECT app.current_seller_id() AS sid) s LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
  ), ord AS (
    SELECT i.customer_id, i.id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, coalesce(q.units, 0) AS units
      FROM public.v_valid_invoices i
      LEFT JOIN (SELECT it.invoice_id, sum(it.quantity) AS units FROM public.invoice_items it GROUP BY it.invoice_id) q ON q.invoice_id = i.id
     WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < app.day_start(p_as_of + 1)
  ), store AS (
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY units) AS median_units FROM ord
  ), thr AS (
    SELECT coalesce(cfg.wholesale_min_units, greatest(6, ceil(4 * coalesce(store.median_units, 1))))::numeric AS units,
           cfg.wholesale_min_units IS NOT NULL AS set_by_owner, cfg.span_max, cfg.local_mobile_prefixes, store.median_units
      FROM cfg CROSS JOIN store
  ), ord2 AS (
    SELECT o.*, max(o.d) OVER (PARTITION BY o.customer_id) AS last_seen FROM ord o
  ), per AS (
    SELECT o.customer_id, count(*) AS orders, count(DISTINCT o.d) AS days, min(o.d) AS first_d, max(o.d) AS last_d,
           count(DISTINCT date_trunc('month', o.d)) AS months,
           -- Jalali seasons start around 21 Mar / Jun / Sep / Dec: quarters of the date moved back 79 days
           count(DISTINCT date_trunc('quarter', o.d - 79)) AS seasons,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY o.units) AS median_units,
           count(*) FILTER (WHERE o.d >= o.last_seen - thr.span_max) AS orders_in_span
      FROM ord2 o CROSS JOIN thr GROUP BY o.customer_id
  ), ph AS (
    SELECT c.id AS customer_id,
           CASE WHEN c.phone ~ '^\+989[0-9]{9}$' THEN '0' || substr(c.phone, 4, 3)
                WHEN c.phone ~ '^09[0-9]{9}$' THEN substr(c.phone, 1, 4) END AS prefix
      FROM public.customers c WHERE c.erased_at IS NULL
  ), loc AS (            -- local prefixes: the owner's list, else the region-coded ones most established customers have
    SELECT coalesce((SELECT local_mobile_prefixes FROM thr),
             (SELECT array_agg(prefix ORDER BY prefix) FROM (
                SELECT ph.prefix, count(*) AS n, sum(count(*)) OVER () AS total
                  FROM per JOIN ph ON ph.customer_id = per.customer_id
                 WHERE per.months >= 2 AND ph.prefix BETWEEN '0911' AND '0918'
                 GROUP BY ph.prefix) z WHERE z.n >= 0.2 * z.total)) AS prefixes,
           (SELECT local_mobile_prefixes FROM thr) IS NOT NULL AS set_by_owner
  ), f AS (
    SELECT per.*, ph.prefix, thr.units AS w_units, thr.set_by_owner AS w_owner, thr.span_max, thr.median_units AS store_median,
           loc.prefixes, loc.set_by_owner AS p_owner, (per.last_d - per.first_d) AS span_days,
           CASE WHEN ph.prefix IS NULL OR NOT (ph.prefix BETWEEN '0911' AND '0918') OR coalesce(cardinality(loc.prefixes), 0) = 0 THEN NULL
                ELSE ph.prefix = ANY (loc.prefixes) END AS prefix_local
      FROM per JOIN ph ON ph.customer_id = per.customer_id CROSS JOIN thr CROSS JOIN loc
  )
  SELECT f.customer_id, s.seg, s.conf,
         jsonb_build_object(
           'orders', f.orders, 'active_days', f.days, 'first', f.first_d, 'last', f.last_d, 'span_days', f.span_days,
           'months', f.months, 'seasons', f.seasons, 'median_units_per_order', round(f.median_units::numeric, 2),
           'orders_in_last_span', f.orders_in_span,
           'wholesale_min_units', f.w_units, 'wholesale_threshold_source', CASE WHEN f.w_owner THEN 'owner' ELSE '4x store median order (min 6)' END,
           'store_median_units_per_order', round(f.store_median::numeric, 2),
           'mobile_prefix', f.prefix, 'prefix_local', f.prefix_local, 'local_prefixes', f.prefixes,
           'local_prefixes_source', CASE WHEN f.p_owner THEN 'owner' ELSE 'derived: region-coded MCI prefixes with 20%+ of established customers' END,
           'tourist_max_span_days', f.span_max, 'reason', s.reason,
           'rule', 'wholesaler: 2+ orders on 2+ days and median units/order >= threshold; tourist: all purchases within the span, one season, non-local region prefix; local: 2+ months over 30+ days')
    FROM f
    CROSS JOIN LATERAL (SELECT
      CASE WHEN f.orders >= 2 AND f.days >= 2 AND f.median_units >= f.w_units THEN 'wholesaler'
           WHEN f.span_days <= f.span_max AND f.seasons = 1 AND f.prefix_local IS FALSE THEN 'tourist'
           WHEN f.months >= 2 AND f.span_days >= 30 THEN 'local'
           ELSE 'unclassified' END AS seg,
      CASE WHEN f.orders >= 2 AND f.days >= 2 AND f.median_units >= f.w_units THEN CASE WHEN f.orders >= 4 THEN 'high' ELSE 'medium' END
           WHEN f.span_days <= f.span_max AND f.seasons = 1 AND f.prefix_local IS FALSE THEN CASE WHEN f.orders_in_span >= 2 THEN 'high' ELSE 'medium' END
           WHEN f.months >= 2 AND f.span_days >= 30 THEN CASE WHEN f.months >= 4 THEN 'high' ELSE 'medium' END
           ELSE 'low' END AS conf,
      CASE WHEN f.orders >= 2 AND f.days >= 2 AND f.median_units >= f.w_units THEN 'large_repeat_orders'
           WHEN f.span_days <= f.span_max AND f.seasons = 1 AND f.prefix_local IS FALSE THEN 'short_visit_non_local_number'
           WHEN f.months >= 2 AND f.span_days >= 30 THEN 'repeat_over_months'
           WHEN f.prefix_local IS NULL AND f.span_days <= f.span_max THEN 'short_visit_number_without_region'
           WHEN f.span_days <= f.span_max THEN 'short_visit_local_number'
           ELSE 'not_enough_history' END AS reason) s
$function$;
REVOKE ALL ON FUNCTION public.market_segments(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.market_segments(date) TO authenticated, app_definer;

-- nightly: the result per customer; rows of customers no longer present (or erased) go
CREATE OR REPLACE FUNCTION public.refresh_market_segments(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); n integer; d integer;
BEGIN
  CREATE TEMP TABLE pg_temp.ms_new ON COMMIT DROP AS SELECT * FROM public.market_segments(p_as_of);
  INSERT INTO public.customer_market_segments (seller_id, customer_id, market_segment, confidence, evidence, as_of, updated_at)
  SELECT v_seller, m.customer_id, m.market_segment, m.confidence, m.evidence, p_as_of, now() FROM pg_temp.ms_new m
  ON CONFLICT (seller_id, customer_id) DO UPDATE SET market_segment = EXCLUDED.market_segment, confidence = EXCLUDED.confidence,
    evidence = EXCLUDED.evidence, as_of = EXCLUDED.as_of, updated_at = now();
  GET DIAGNOSTICS n = ROW_COUNT;
  DELETE FROM public.customer_market_segments c WHERE c.seller_id = v_seller
     AND NOT EXISTS (SELECT 1 FROM pg_temp.ms_new m WHERE m.customer_id = c.customer_id);
  GET DIAGNOSTICS d = ROW_COUNT;
  DROP TABLE pg_temp.ms_new;
  RETURN jsonb_build_object('as_of', p_as_of, 'customers', n, 'removed', d);
END
$function$;
ALTER FUNCTION public.refresh_market_segments(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.refresh_market_segments(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_market_segments(date) TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.refresh_market_segments(date);
DROP FUNCTION IF EXISTS public.market_segments(date);
DROP TABLE IF EXISTS public.customer_market_segments;
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order,holding_cost_pct_month,inflation_adjust,monthly_fixed_costs');
ALTER TABLE public.analytics_settings DROP COLUMN IF EXISTS local_mobile_prefixes, DROP COLUMN IF EXISTS tourist_max_span_days,
  DROP COLUMN IF EXISTS wholesale_min_units;
