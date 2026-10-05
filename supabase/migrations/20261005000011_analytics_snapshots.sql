-- =============================================================================
-- 20261005000011_analytics_snapshots
-- Nightly analytics snapshots (review F4: live RFM took ~2.8 s per page load
-- at 300k invoices per seller).
--
-- customer_metrics_daily / inventory_metrics_daily hold the output of
-- customer_rfm() / inventory_intelligence() per (seller, as_of).
--   * Written only by refresh_analytics_snapshots(as_of): worker-only,
--     SECURITY DEFINER owned by app_definer, so RLS limits it to the job's
--     seller; idempotent per seller via job_runs key 'analytics:<as_of>'
--     (GR-04); p_force recomputes a day after late data arrives.
--   * Names, contact data and marketing consent are NOT copied: readers join
--     customers live, so an opt-out is never hidden behind a stale snapshot.
--   * Retention: snapshots older than 90 days before as_of are removed by the job.
--   * Tenants can read their own rows; nobody but the job can write.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.customer_metrics_daily (
  seller_id              uuid NOT NULL REFERENCES public.sellers (id),
  as_of                  date NOT NULL,
  customer_id            uuid NOT NULL,
  first_purchase_at      timestamptz,
  last_purchase_at       timestamptz,
  lifetime_orders        integer,
  recency_days           integer,
  frequency              integer,
  monetary               numeric,
  net_profit             numeric,
  aov                    numeric,
  ipi_days               numeric,
  return_rate            numeric,
  discount_ratio         numeric,
  expected_next_purchase date,
  churn_probability      numeric,
  clv                    numeric,
  satisfaction_score     integer,
  monetary_threshold     numeric,
  segment                text NOT NULL,
  evidence               jsonb NOT NULL,
  job_run_id             uuid NOT NULL,
  computed_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT customer_metrics_daily_pkey PRIMARY KEY (seller_id, as_of, customer_id),
  CONSTRAINT customer_metrics_daily_customer_fk FOREIGN KEY (seller_id, customer_id)
    REFERENCES public.customers (seller_id, id),
  CONSTRAINT customer_metrics_daily_job_fk FOREIGN KEY (seller_id, job_run_id)
    REFERENCES public.job_runs (seller_id, id)
);
CREATE INDEX idx_customer_metrics_daily_seller_as_of_segment
  ON public.customer_metrics_daily (seller_id, as_of, segment, monetary DESC);

CREATE TABLE public.inventory_metrics_daily (
  seller_id          uuid NOT NULL REFERENCES public.sellers (id),
  as_of              date NOT NULL,
  product_id         uuid NOT NULL,
  category_id        uuid,
  on_hand            integer,
  units_sold_window  integer,
  window_days        integer,
  velocity           numeric,
  days_of_cover      numeric,
  last_sale_at       timestamptz,
  days_no_sale       integer,
  days_in_stock      integer,
  dead_ratio         numeric,
  trend              text,
  velocity_threshold numeric,
  is_dead_stock      boolean,
  needs_restock      boolean,
  is_low_velocity    boolean,
  primary_signal     text NOT NULL,
  evidence           jsonb NOT NULL,
  job_run_id         uuid NOT NULL,
  computed_at        timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inventory_metrics_daily_pkey PRIMARY KEY (seller_id, as_of, product_id),
  CONSTRAINT inventory_metrics_daily_product_fk FOREIGN KEY (seller_id, product_id)
    REFERENCES public.products (seller_id, id),
  CONSTRAINT inventory_metrics_daily_job_fk FOREIGN KEY (seller_id, job_run_id)
    REFERENCES public.job_runs (seller_id, id)
);
CREATE INDEX idx_inventory_metrics_daily_seller_as_of_signal
  ON public.inventory_metrics_daily (seller_id, as_of, primary_signal);

ALTER TABLE public.customer_metrics_daily ENABLE ROW LEVEL SECURITY;
CREATE POLICY customer_metrics_daily_tenant_select ON public.customer_metrics_daily FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customer_metrics_daily_definer_tenant ON public.customer_metrics_daily FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.customer_metrics_daily FROM anon, authenticated;
GRANT SELECT ON public.customer_metrics_daily TO authenticated;
GRANT SELECT, INSERT, DELETE ON public.customer_metrics_daily TO app_definer;

ALTER TABLE public.inventory_metrics_daily ENABLE ROW LEVEL SECURITY;
CREATE POLICY inventory_metrics_daily_tenant_select ON public.inventory_metrics_daily FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY inventory_metrics_daily_definer_tenant ON public.inventory_metrics_daily FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.inventory_metrics_daily FROM anon, authenticated;
GRANT SELECT ON public.inventory_metrics_daily TO authenticated;
GRANT SELECT, INSERT, DELETE ON public.inventory_metrics_daily TO app_definer;

GRANT EXECUTE ON FUNCTION public.inventory_intelligence(date) TO app_definer;

CREATE FUNCTION public.refresh_analytics_snapshots(p_as_of date, p_force boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller    uuid := app.require_seller();
  v_key       text := 'analytics:' || p_as_of::text;
  v_run       public.job_runs%ROWTYPE;
  v_customers integer;
  v_products  integer;
  v_pruned    integer;
  v_started   timestamptz := clock_timestamp();
  v_result    jsonb;
BEGIN
  IF p_as_of IS NULL THEN
    RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_run FROM public.job_runs j
   WHERE j.seller_id = v_seller AND j.idempotency_key = v_key AND j.status = 'succeeded';
  IF FOUND AND NOT p_force THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'analytics_snapshot', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;

  INSERT INTO public.customer_metrics_daily
    (seller_id, as_of, customer_id, first_purchase_at, last_purchase_at, lifetime_orders, recency_days,
     frequency, monetary, net_profit, aov, ipi_days, return_rate, discount_ratio, expected_next_purchase,
     churn_probability, clv, satisfaction_score, monetary_threshold, segment, evidence, job_run_id)
  SELECT r.seller_id, p_as_of, r.customer_id, r.first_purchase_at, r.last_purchase_at, r.lifetime_orders,
         r.recency_days, r.frequency, r.monetary, r.net_profit, r.aov, r.ipi_days, r.return_rate,
         r.discount_ratio, r.expected_next_purchase, r.churn_probability, r.clv, r.satisfaction_score,
         r.monetary_threshold, r.segment, r.evidence, v_run.id
  FROM public.customer_rfm(p_as_of) r
  WHERE r.seller_id = v_seller;
  GET DIAGNOSTICS v_customers = ROW_COUNT;

  INSERT INTO public.inventory_metrics_daily
    (seller_id, as_of, product_id, category_id, on_hand, units_sold_window, window_days, velocity,
     days_of_cover, last_sale_at, days_no_sale, days_in_stock, dead_ratio, trend, velocity_threshold,
     is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence, job_run_id)
  SELECT i.seller_id, p_as_of, i.product_id, i.category_id, i.on_hand, i.units_sold_window, i.window_days,
         i.velocity, i.days_of_cover, i.last_sale_at, i.days_no_sale, i.days_in_stock, i.dead_ratio, i.trend,
         i.velocity_threshold, i.is_dead_stock, i.needs_restock, i.is_low_velocity, i.primary_signal,
         i.evidence, v_run.id
  FROM public.inventory_intelligence(p_as_of) i
  WHERE i.seller_id = v_seller;
  GET DIAGNOSTICS v_products = ROW_COUNT;

  -- Retention: keep 90 days of history before this snapshot.
  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  GET DIAGNOSTICS v_pruned = ROW_COUNT;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key, 'as_of', p_as_of,
                                 'customers', v_customers, 'products', v_products, 'pruned_customer_rows', v_pruned,
                                 'duration_ms', round(extract(epoch FROM clock_timestamp() - v_started) * 1000));
  UPDATE public.job_runs SET status = 'succeeded', finished_at = now(), result = v_result WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$$;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.refresh_analytics_snapshots(date, boolean) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.refresh_analytics_snapshots(date, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_analytics_snapshots(date, boolean) TO app_worker;

-- +migrate Down

-- Snapshots are derived data (recomputable from invoices), so no data guard.
DROP FUNCTION IF EXISTS public.refresh_analytics_snapshots(date, boolean);
REVOKE ALL ON FUNCTION public.inventory_intelligence(date) FROM app_definer;
DROP POLICY IF EXISTS inventory_metrics_daily_definer_tenant ON public.inventory_metrics_daily;
DROP POLICY IF EXISTS inventory_metrics_daily_tenant_select ON public.inventory_metrics_daily;
DROP TABLE IF EXISTS public.inventory_metrics_daily;
DROP POLICY IF EXISTS customer_metrics_daily_definer_tenant ON public.customer_metrics_daily;
DROP POLICY IF EXISTS customer_metrics_daily_tenant_select ON public.customer_metrics_daily;
DROP TABLE IF EXISTS public.customer_metrics_daily;
