-- =============================================================================
-- 20261005000076_basket_snapshot
-- The basket page ran the market basket statistics (every pair of products in
-- the window, a Fisher test per pair) three times and the 365-day unit profit
-- of every product twice per view; /today, the KPI page and the nightly
-- suggestions run them too. Measured on a store with 300k invoices (same
-- database without / with this migration, production build): /basket 8.2 ->
-- 3.1 s, /today 3.8 -> 1.3 s; basket_rule_significance 3.0 s -> 0.26 s,
-- category_basket_rules 0.75 s -> 2 ms, bundle_candidates 2.5 -> 0.25 s. The
-- nightly refresh takes ~2.5 s more; a 5,000-invoice import is unchanged
-- (12.6-14.0 s without the new triggers, 13.5-14.0 s with them).
-- - basket_snapshots: one row per seller and day with the product- and
--   category-level statistics and the unit profits, filled by the nightly
--   refresh_analytics_snapshots (kept 7 days).
-- - basket_stats_fast / basket_unit_profit: the snapshot while nothing it was
--   computed from changed (app.sales_snapshot_current: invoices, their lines,
--   analytics settings, and products for the category level; 15-minute
--   margin; new orders dated on or after as_of do not count), else live.
--   basket_rule_significance and category_basket_rules use them; results are
--   the same rows as live.
-- - invoice_items: adding, changing or removing a line now changes its
--   invoice's updated_at (one statement-level update; invoices already changed
--   in the same transaction are skipped). Before, a line edit on an unposted
--   invoice did not reach the 0074 RFM freshness check.
-- Down: previous definitions; table, functions and triggers dropped.
-- =============================================================================

-- +migrate Up
-- 1. a line added, changed or removed changes its invoice (updated_at), so every snapshot freshness check sees it
CREATE FUNCTION app.touch_invoices_of_items() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  -- once per statement; an invoice already changed in this transaction (a new invoice with its lines) is left alone
  IF TG_OP IN ('INSERT', 'UPDATE') THEN
    UPDATE public.invoices i SET updated_at = now() WHERE i.id IN (SELECT n.invoice_id FROM new_items n) AND i.updated_at < now();
  END IF;
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    UPDATE public.invoices i SET updated_at = now() WHERE i.id IN (SELECT o.invoice_id FROM old_items o) AND i.updated_at < now();
  END IF;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION app.touch_invoices_of_items() FROM PUBLIC;
CREATE TRIGGER invoice_items_touch_invoice_ins AFTER INSERT ON public.invoice_items
  REFERENCING NEW TABLE AS new_items FOR EACH STATEMENT EXECUTE FUNCTION app.touch_invoices_of_items();
CREATE TRIGGER invoice_items_touch_invoice_upd AFTER UPDATE ON public.invoice_items
  REFERENCING OLD TABLE AS old_items NEW TABLE AS new_items FOR EACH STATEMENT EXECUTE FUNCTION app.touch_invoices_of_items();
CREATE TRIGGER invoice_items_touch_invoice_del AFTER DELETE ON public.invoice_items
  REFERENCING OLD TABLE AS old_items FOR EACH STATEMENT EXECUTE FUNCTION app.touch_invoices_of_items();

-- 2. the nightly market basket snapshot: one row per seller and day (an empty day is a row too, unlike "not computed")
CREATE TABLE public.basket_snapshots (
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  as_of          date NOT NULL,
  product_stats  jsonb NOT NULL,   -- app.basket_stats(as_of, 'product') rows
  category_stats jsonb NOT NULL,   -- app.basket_stats(as_of, 'category') rows
  unit_profit    jsonb NOT NULL,   -- product id -> net profit per unit sold in the 365 days before as_of
  job_run_id     uuid NOT NULL,
  computed_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT basket_snapshots_pkey PRIMARY KEY (seller_id, as_of),
  CONSTRAINT basket_snapshots_job_fk FOREIGN KEY (seller_id, job_run_id) REFERENCES public.job_runs (seller_id, id)
);
CREATE INDEX idx_basket_snapshots_job_run ON public.basket_snapshots (seller_id, job_run_id);
ALTER TABLE public.basket_snapshots ENABLE ROW LEVEL SECURITY;
CREATE POLICY basket_snapshots_tenant_select ON public.basket_snapshots FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY basket_snapshots_definer_tenant ON public.basket_snapshots FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.basket_snapshots FROM anon, authenticated;
GRANT SELECT ON public.basket_snapshots TO authenticated;
GRANT SELECT, INSERT, DELETE ON public.basket_snapshots TO app_definer;

-- 3. is a snapshot computed at p_computed_at still what a live computation would give? Nothing it reads changed since
--    (15-minute margin for transactions that committed while it ran): no invoice changed (lines included, see 1) except
--    new orders dated on or after as_of, which no as-of analysis counts; no analytics setting changed; for the category
--    level also no product changed (its category).
CREATE FUNCTION app.sales_snapshot_current(p_seller uuid, p_as_of date, p_computed_at timestamptz, p_products boolean)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH t AS (SELECT p_computed_at - interval '15 minutes' AS t, app.day_start(p_as_of) AS d0)
  SELECT p_computed_at IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.seller_id = p_seller AND i.updated_at > t.t
                        AND NOT (i.created_at > t.t AND i.purchased_at >= t.d0))
     AND NOT EXISTS (SELECT 1 FROM public.analytics_settings s WHERE s.seller_id = p_seller AND s.updated_at > t.t)
     AND (NOT p_products OR NOT EXISTS (SELECT 1 FROM public.products p WHERE p.seller_id = p_seller AND p.updated_at > t.t))
  FROM t
$$;

-- 4. basket statistics: the snapshot while current, else live (same rows either way)
CREATE FUNCTION app.basket_stats_fast(p_as_of date, p_level text)
RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id(); v_snap public.basket_snapshots%ROWTYPE;
BEGIN
  IF v_seller IS NOT NULL AND p_level IN ('product', 'category') THEN
    SELECT * INTO v_snap FROM public.basket_snapshots b WHERE b.seller_id = v_seller AND b.as_of = p_as_of;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_snap.computed_at, p_level = 'category') THEN
      RETURN QUERY SELECT * FROM jsonb_to_recordset(CASE p_level WHEN 'category' THEN v_snap.category_stats ELSE v_snap.product_stats END)
        AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
      RETURN;
    END IF;
  END IF;
  RETURN QUERY SELECT * FROM app.basket_stats(p_as_of, p_level);
END $$;

-- 5. net profit per unit sold of each product in the 365 days before as_of (the consequent's value in a basket rule)
CREATE FUNCTION app.basket_unit_profit_live(p_as_of date) RETURNS TABLE(product_id uuid, up numeric)
LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT it.product_id, sum(it.net_profit) / nullif(sum(it.quantity), 0)
  FROM public.v_valid_invoices inv JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  WHERE inv.status = 'completed' AND inv.purchased_at < app.day_start(p_as_of) AND inv.purchased_at >= app.day_start(p_as_of) - interval '365 days'
  GROUP BY 1
$$;
CREATE FUNCTION app.basket_unit_profit(p_as_of date) RETURNS TABLE(product_id uuid, up numeric)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id(); v_snap public.basket_snapshots%ROWTYPE;
BEGIN
  IF v_seller IS NOT NULL THEN
    SELECT * INTO v_snap FROM public.basket_snapshots b WHERE b.seller_id = v_seller AND b.as_of = p_as_of;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_snap.computed_at, false) THEN
      RETURN QUERY SELECT e.key::uuid, (e.value #>> '{}')::numeric FROM jsonb_each(v_snap.unit_profit) e;
      RETURN;
    END IF;
  END IF;
  RETURN QUERY SELECT * FROM app.basket_unit_profit_live(p_as_of);
END $$;
REVOKE ALL ON FUNCTION app.sales_snapshot_current(uuid, date, timestamptz, boolean), app.basket_stats_fast(date, text),
  app.basket_unit_profit_live(date), app.basket_unit_profit(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sales_snapshot_current(uuid, date, timestamptz, boolean), app.basket_stats_fast(date, text),
  app.basket_unit_profit_live(date), app.basket_unit_profit(date) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.basket_rule_significance(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH st AS (SELECT * FROM app.basket_stats_fast(p_as_of, 'product')   -- 0076: the nightly snapshot while current
  ), stock AS (
    SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of) GROUP BY 1
  ), demand AS (
    SELECT f.scope_id, sum(f.yhat) AS units FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.horizon_weeks <= 4
      AND f.as_of = (SELECT max(as_of) FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of)
    GROUP BY 1
  ), profit AS (
    SELECT u.product_id, u.up FROM app.basket_unit_profit(p_as_of) u   -- 0076: the nightly snapshot while current
  )
  SELECT st.ant, pa.sku, pa.name, st.con, pb.sku, pb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift,
         st.lift_lo, st.lift_hi, st.leverage, st.conviction, st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant,
         coalesce(sk.on_hand, 0),
         round(CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                    WHEN dm.units IS NULL OR dm.units <= 0 THEN 1
                    ELSE least(1, sk.on_hand / dm.units) END, 4),
         round(coalesce(pf.up, pb.sale_price - pb.cost_price), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.cost_price), 0) * st.confidence
               * CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                      WHEN dm.units IS NULL OR dm.units <= 0 THEN 1 ELSE least(1, sk.on_hand / dm.units) END, 0),
         st.significant AND pa.is_active AND pb.is_active AND coalesce(sk.on_hand, 0) > 0,
         st.evidence || jsonb_build_object('consequent_active', pb.is_active, 'consequent_on_hand', coalesce(sk.on_hand, 0),
           'consequent_4w_forecast_units', round(dm.units, 1),
           'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer')
  FROM st
  JOIN public.products pa ON pa.id = st.ant
  JOIN public.products pb ON pb.id = st.con
  LEFT JOIN stock sk ON sk.product_id = st.con
  LEFT JOIN demand dm ON dm.scope_id = st.con
  LEFT JOIN profit pf ON pf.product_id = st.con
  ORDER BY (st.significant AND pb.is_active AND coalesce(sk.on_hand, 0) > 0) DESC, 27 DESC, st.p_value, pa.sku, pb.sku
$function$;
CREATE OR REPLACE FUNCTION public.category_basket_rules(p_as_of date)
 RETURNS TABLE(antecedent_category_id uuid, antecedent_name text, consequent_category_id uuid, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT st.ant, ca.name, st.con, cb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift, st.lift_lo, st.lift_hi,
         st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant, st.evidence
  FROM app.basket_stats_fast(p_as_of, 'category') st   -- 0076: snapshot while current
  JOIN public.product_categories ca ON ca.id = st.ant
  JOIN public.product_categories cb ON cb.id = st.con
  ORDER BY st.significant DESC, st.lift DESC, ca.name, cb.name
$function$;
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

-- +migrate Down

CREATE OR REPLACE FUNCTION public.basket_rule_significance(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH st AS (SELECT * FROM app.basket_stats(p_as_of, 'product')
  ), stock AS (
    SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of) GROUP BY 1
  ), demand AS (
    SELECT f.scope_id, sum(f.yhat) AS units FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.horizon_weeks <= 4
      AND f.as_of = (SELECT max(as_of) FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of)
    GROUP BY 1
  ), profit AS (
    SELECT it.product_id, sum(it.net_profit) / nullif(sum(it.quantity), 0) AS up
    FROM public.v_valid_invoices inv JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
    WHERE inv.status = 'completed' AND inv.purchased_at < app.day_start(p_as_of) AND inv.purchased_at >= app.day_start(p_as_of) - interval '365 days'
    GROUP BY 1
  )
  SELECT st.ant, pa.sku, pa.name, st.con, pb.sku, pb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift,
         st.lift_lo, st.lift_hi, st.leverage, st.conviction, st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant,
         coalesce(sk.on_hand, 0),
         round(CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                    WHEN dm.units IS NULL OR dm.units <= 0 THEN 1
                    ELSE least(1, sk.on_hand / dm.units) END, 4),
         round(coalesce(pf.up, pb.sale_price - pb.cost_price), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.cost_price), 0) * st.confidence
               * CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                      WHEN dm.units IS NULL OR dm.units <= 0 THEN 1 ELSE least(1, sk.on_hand / dm.units) END, 0),
         st.significant AND pa.is_active AND pb.is_active AND coalesce(sk.on_hand, 0) > 0,
         st.evidence || jsonb_build_object('consequent_active', pb.is_active, 'consequent_on_hand', coalesce(sk.on_hand, 0),
           'consequent_4w_forecast_units', round(dm.units, 1),
           'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer')
  FROM st
  JOIN public.products pa ON pa.id = st.ant
  JOIN public.products pb ON pb.id = st.con
  LEFT JOIN stock sk ON sk.product_id = st.con
  LEFT JOIN demand dm ON dm.scope_id = st.con
  LEFT JOIN profit pf ON pf.product_id = st.con
  ORDER BY (st.significant AND pb.is_active AND coalesce(sk.on_hand, 0) > 0) DESC, 27 DESC, st.p_value, pa.sku, pb.sku
$function$;
CREATE OR REPLACE FUNCTION public.category_basket_rules(p_as_of date)
 RETURNS TABLE(antecedent_category_id uuid, antecedent_name text, consequent_category_id uuid, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT st.ant, ca.name, st.con, cb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift, st.lift_lo, st.lift_hi,
         st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant, st.evidence
  FROM app.basket_stats(p_as_of, 'category') st
  JOIN public.product_categories ca ON ca.id = st.ant
  JOIN public.product_categories cb ON cb.id = st.con
  ORDER BY st.significant DESC, st.lift DESC, ca.name, cb.name
$function$;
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
$function$;
DROP FUNCTION IF EXISTS app.basket_unit_profit(date);
DROP FUNCTION IF EXISTS app.basket_unit_profit_live(date);
DROP FUNCTION IF EXISTS app.basket_stats_fast(date, text);
DROP FUNCTION IF EXISTS app.sales_snapshot_current(uuid, date, timestamptz, boolean);
DROP TABLE IF EXISTS public.basket_snapshots;
DROP TRIGGER IF EXISTS invoice_items_touch_invoice_del ON public.invoice_items;
DROP TRIGGER IF EXISTS invoice_items_touch_invoice_upd ON public.invoice_items;
DROP TRIGGER IF EXISTS invoice_items_touch_invoice_ins ON public.invoice_items;
DROP FUNCTION IF EXISTS app.touch_invoices_of_items();
