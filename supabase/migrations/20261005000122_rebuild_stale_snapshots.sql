-- =============================================================================
-- 20261005000122_rebuild_stale_snapshots
-- Found by the load test (docs/operations.md): a nightly snapshot made while
-- the day's sales were still changing (an invoice changed in the 15 minutes
-- before it) is not "current", so the dashboard, KPI and basket pages computed
-- live all day (3-4 s each, >10 s under load), and running the job again did
-- not help: it reused the run by its idempotency key.
-- - refresh_analytics_snapshots and refresh_product_affinity_rules reuse a
--   run only while app.sales_snapshot_current() still holds for it; otherwise
--   they compute again under the same key (the run row is updated, GR-04).
--   The worker's next tick after a late change therefore repairs the day.
-- Down: the previous definitions.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.refresh_analytics_snapshots(p_as_of date, p_force boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- reused only while it still matches the sales it was computed from (0122): a change in the 15 minutes before
  -- the run (an import, an edited invoice) would otherwise leave the pages computing live all day
  IF FOUND AND NOT p_force AND app.sales_snapshot_current(v_seller, p_as_of, v_run.started_at, true) THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'analytics_snapshot', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;
  DELETE FROM public.basket_snapshots WHERE seller_id = v_seller AND as_of = p_as_of;

  INSERT INTO public.customer_metrics_daily
    (seller_id, as_of, customer_id, first_purchase_at, last_purchase_at, lifetime_orders, recency_days,
     frequency, monetary, net_profit, aov, ipi_days, return_rate, discount_ratio, expected_next_purchase,
     churn_probability, clv, satisfaction_score, monetary_threshold, r_score, f_score, m_score, m_value,
     segment, evidence, job_run_id)
  SELECT r.seller_id, p_as_of, r.customer_id, r.first_purchase_at, r.last_purchase_at, r.lifetime_orders,
         r.recency_days, r.frequency, r.monetary, r.net_profit, r.aov, r.ipi_days, r.return_rate,
         r.discount_ratio, r.expected_next_purchase, r.churn_probability, r.clv, r.satisfaction_score,
         r.monetary_threshold, r.r_score, r.f_score, r.m_score, r.m_value, r.segment, r.evidence, v_run.id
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

  -- 0076: market basket statistics (both levels) and unit profits, read while current by basket_stats_fast / basket_unit_profit
  INSERT INTO public.basket_snapshots (seller_id, as_of, product_stats, category_stats, unit_profit, job_run_id)
  SELECT v_seller, p_as_of,
         coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, 'product') s), '[]'),
         coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, 'category') s), '[]'),
         coalesce((SELECT jsonb_object_agg(u.product_id, u.up) FROM app.basket_unit_profit_live(p_as_of) u), '{}'),
         v_run.id;

  -- Retention: keep 90 days of history before this snapshot.
  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  GET DIAGNOSTICS v_pruned = ROW_COUNT;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  DELETE FROM public.basket_snapshots WHERE seller_id = v_seller AND as_of < p_as_of - 7;   -- only the latest days are read

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key, 'as_of', p_as_of,
                                 'customers', v_customers, 'products', v_products, 'pruned_customer_rows', v_pruned,
                                 'duration_ms', round(extract(epoch FROM clock_timestamp() - v_started) * 1000));
  UPDATE public.job_runs SET status = 'succeeded', finished_at = now(), result = v_result WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$function$;

CREATE OR REPLACE FUNCTION public.refresh_product_affinity_rules(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_key    text := 'market_basket:' || p_as_of::text;
  v_run    public.job_runs%ROWTYPE;
  v_rules  integer;
  v_result jsonb;
BEGIN
  IF v_seller IS NULL THEN
    RAISE EXCEPTION 'refresh_product_affinity_rules requires a seller_id claim' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_run FROM public.job_runs j
  WHERE j.seller_id = v_seller AND j.idempotency_key = v_key AND j.status = 'succeeded';
  -- reused only while it still matches the sales it was computed from (0122)
  IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_run.started_at, false) THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'market_basket', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  INSERT INTO public.product_affinity_rules AS r
    (seller_id, as_of, antecedent_product_id, consequent_product_id,
     support, confidence, lift, sample_size, score, evidence, job_run_id)
  SELECT m.seller_id, p_as_of, m.antecedent_product_id, m.consequent_product_id,
         m.support, m.confidence, m.lift, m.pair_count, m.score, m.evidence, v_run.id
  FROM public.market_basket_rules(p_as_of) m
  WHERE m.seller_id = v_seller AND m.is_active
  ON CONFLICT (seller_id, as_of, antecedent_product_id, consequent_product_id) DO UPDATE
    SET support = EXCLUDED.support, confidence = EXCLUDED.confidence, lift = EXCLUDED.lift,
        sample_size = EXCLUDED.sample_size, score = EXCLUDED.score, evidence = EXCLUDED.evidence,
        job_run_id = EXCLUDED.job_run_id, computed_at = now();
  GET DIAGNOSTICS v_rules = ROW_COUNT;

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key,
                                 'as_of', p_as_of, 'active_rules', v_rules);
  UPDATE public.job_runs
     SET status = 'succeeded', finished_at = now(), result = v_result
   WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.refresh_analytics_snapshots(p_as_of date, p_force boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  DELETE FROM public.basket_snapshots WHERE seller_id = v_seller AND as_of = p_as_of;

  INSERT INTO public.customer_metrics_daily
    (seller_id, as_of, customer_id, first_purchase_at, last_purchase_at, lifetime_orders, recency_days,
     frequency, monetary, net_profit, aov, ipi_days, return_rate, discount_ratio, expected_next_purchase,
     churn_probability, clv, satisfaction_score, monetary_threshold, r_score, f_score, m_score, m_value,
     segment, evidence, job_run_id)
  SELECT r.seller_id, p_as_of, r.customer_id, r.first_purchase_at, r.last_purchase_at, r.lifetime_orders,
         r.recency_days, r.frequency, r.monetary, r.net_profit, r.aov, r.ipi_days, r.return_rate,
         r.discount_ratio, r.expected_next_purchase, r.churn_probability, r.clv, r.satisfaction_score,
         r.monetary_threshold, r.r_score, r.f_score, r.m_score, r.m_value, r.segment, r.evidence, v_run.id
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

  -- 0076: market basket statistics (both levels) and unit profits, read while current by basket_stats_fast / basket_unit_profit
  INSERT INTO public.basket_snapshots (seller_id, as_of, product_stats, category_stats, unit_profit, job_run_id)
  SELECT v_seller, p_as_of,
         coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, 'product') s), '[]'),
         coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, 'category') s), '[]'),
         coalesce((SELECT jsonb_object_agg(u.product_id, u.up) FROM app.basket_unit_profit_live(p_as_of) u), '{}'),
         v_run.id;

  -- Retention: keep 90 days of history before this snapshot.
  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  GET DIAGNOSTICS v_pruned = ROW_COUNT;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  DELETE FROM public.basket_snapshots WHERE seller_id = v_seller AND as_of < p_as_of - 7;   -- only the latest days are read

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key, 'as_of', p_as_of,
                                 'customers', v_customers, 'products', v_products, 'pruned_customer_rows', v_pruned,
                                 'duration_ms', round(extract(epoch FROM clock_timestamp() - v_started) * 1000));
  UPDATE public.job_runs SET status = 'succeeded', finished_at = now(), result = v_result WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$function$;

CREATE OR REPLACE FUNCTION public.refresh_product_affinity_rules(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_key    text := 'market_basket:' || p_as_of::text;
  v_run    public.job_runs%ROWTYPE;
  v_rules  integer;
  v_result jsonb;
BEGIN
  IF v_seller IS NULL THEN
    RAISE EXCEPTION 'refresh_product_affinity_rules requires a seller_id claim' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_run FROM public.job_runs j
  WHERE j.seller_id = v_seller AND j.idempotency_key = v_key AND j.status = 'succeeded';
  IF FOUND THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'market_basket', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  INSERT INTO public.product_affinity_rules AS r
    (seller_id, as_of, antecedent_product_id, consequent_product_id,
     support, confidence, lift, sample_size, score, evidence, job_run_id)
  SELECT m.seller_id, p_as_of, m.antecedent_product_id, m.consequent_product_id,
         m.support, m.confidence, m.lift, m.pair_count, m.score, m.evidence, v_run.id
  FROM public.market_basket_rules(p_as_of) m
  WHERE m.seller_id = v_seller AND m.is_active
  ON CONFLICT (seller_id, as_of, antecedent_product_id, consequent_product_id) DO UPDATE
    SET support = EXCLUDED.support, confidence = EXCLUDED.confidence, lift = EXCLUDED.lift,
        sample_size = EXCLUDED.sample_size, score = EXCLUDED.score, evidence = EXCLUDED.evidence,
        job_run_id = EXCLUDED.job_run_id, computed_at = now();
  GET DIAGNOSTICS v_rules = ROW_COUNT;

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key,
                                 'as_of', p_as_of, 'active_rules', v_rules);
  UPDATE public.job_runs
     SET status = 'succeeded', finished_at = now(), result = v_result
   WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$function$;
