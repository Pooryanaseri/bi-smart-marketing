-- =============================================================================
-- 20261005000161_basket_speed
-- «سبد و بسته» (/basket) took 35-38 s on a store with 20k customers, 150k
-- invoices and 500 products whenever the nightly basket snapshot was missing
-- or stale: app.basket_stats (product level) ran twice per view (significant
-- rules, then bundle candidates), 12.6 s each, 9.1 s of it in 55,351 one-sided
-- Fisher tests (~10M terms). Same results, faster:
-- - app.fisher_greater: the same terms in the same order and float arithmetic
--   (identical p, checked bit for bit on 34,632 real and 127,930 synthetic
--   tables), stopping once past the peak and below e^-700, where no term was
--   ever added. plpgsql instead of one SQL query.
-- - app.basket_stats: one test per distinct table of counts (34,632 of 55,351).
-- - basket_stats_cache + app.basket_stats_keep (SECURITY DEFINER, app_definer)
--   + app.basket_stats_fast: without a current nightly copy, the live result is
--   kept per store, role, date and level and read while the store's sales are
--   unchanged (app.sales_snapshot_current, the nightly snapshot's own rule).
--   VOLATILE now (it may write the cache); not in a read-only transaction.
--   RLS: a member reads the store's rows; only app.basket_stats_keep writes.
-- - bundle_candidates: its rows are recommendable, hence significant: it reads
--   app.basket_rule_significance_rows(as_of, true), the 0098 body of
--   basket_rule_significance with the significant pairs taken first (the same
--   rows, without building the other 99%); basket_rule_significance reads
--   (as_of, false), every pair as before.
-- Down: the previous five functions, the rows function dropped; the table and app.basket_stats_keep dropped (a cache only).
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;
GRANT CREATE ON SCHEMA app TO app_definer;

CREATE TABLE public.basket_stats_cache (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  as_of       date NOT NULL,
  level       text NOT NULL CONSTRAINT basket_stats_cache_level_check CHECK (level IN ('product', 'category')),
  role        text NOT NULL CONSTRAINT basket_stats_cache_role_check CHECK (role IN ('owner', 'staff')),
  stats       jsonb NOT NULL,
  computed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, as_of, level, role)
);
CREATE INDEX idx_basket_stats_cache_seller_computed ON public.basket_stats_cache (seller_id, computed_at);
ALTER TABLE public.basket_stats_cache ENABLE ROW LEVEL SECURITY;
CREATE POLICY basket_stats_cache_tenant_select ON public.basket_stats_cache FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY basket_stats_cache_definer_tenant ON public.basket_stats_cache FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.basket_stats_cache FROM anon, authenticated;
GRANT SELECT ON public.basket_stats_cache TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.basket_stats_cache TO app_definer;
COMMENT ON TABLE public.basket_stats_cache IS 'live app.basket_stats kept per store, role, date and level while the sales are unchanged (0161); a cache';

-- keep the caller's statistics for the store and role in the claims (computed by the caller, under its RLS)
CREATE OR REPLACE FUNCTION app.basket_stats_keep(p_as_of date, p_level text, p_stats jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_role text := CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END;
BEGIN
  INSERT INTO public.basket_stats_cache (seller_id, as_of, level, role, stats, computed_at) VALUES (v_seller, p_as_of, p_level, v_role, p_stats, now())
  ON CONFLICT (seller_id, as_of, level, role) DO UPDATE SET stats = EXCLUDED.stats, computed_at = EXCLUDED.computed_at;
  DELETE FROM public.basket_stats_cache WHERE seller_id = v_seller AND as_of < p_as_of - 2;
END
$function$;
ALTER FUNCTION app.basket_stats_keep(date, text, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.basket_stats_keep(date, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION app.basket_stats_keep(date, text, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
 RETURNS double precision
 LANGUAGE plpgsql
 IMMUTABLE STRICT
 SET search_path TO ''
AS $function$
-- 0161: the same terms, added in the same order with the same float arithmetic as the 0074 query (the same p, bit for
-- bit), but the walk stops once it is past the peak (each later term is smaller) and below e^-700, the level under
-- which a term was never added (0072). Most tables start past the peak: their tail ends long before min(na, nb).
DECLARE
  v_lo integer := greatest(p_a, p_nb - (p_n - p_na), 0); v_hi integer := least(p_na, p_nb);
  v_lp0 float8; v_cum float8 := 0; v_lp float8; v_step float8; v_sum float8; x integer;
BEGIN
  IF v_lo > v_hi THEN RETURN 0; END IF;
  v_lp0 := (app.ln_gamma(p_na + 1) - app.ln_gamma(v_lo + 1) - app.ln_gamma(p_na - v_lo + 1))
         + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - v_lo + 1) - app.ln_gamma(p_n - p_na - p_nb + v_lo + 1))
         - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1));
  FOR x IN v_lo .. v_hi LOOP
    v_lp := v_lp0 + v_cum;
    IF v_lp > -700 THEN v_sum := CASE WHEN v_sum IS NULL THEN exp(v_lp) ELSE v_sum + exp(v_lp) END; END IF;
    v_step := CASE WHEN x < v_hi THEN ln((p_na - x)::float8) + ln((p_nb - x)::float8) - ln((x + 1)::float8)
                                      - ln((p_n - p_na - p_nb + x + 1)::float8) ELSE 0 END;
    EXIT WHEN v_step < 0 AND v_lp <= -700;
    v_cum := v_cum + v_step;
  END LOOP;
  RETURN least(1, coalesce(v_sum, 0));
END
$function$;

CREATE OR REPLACE FUNCTION app.basket_stats(p_as_of date, p_level text)
 RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT s.mb_min_pair_count FROM public.analytics_settings s), 5) AS n_min,
           coalesce((SELECT s.mb_max_q FROM public.analytics_settings s), 0.05) AS max_q
  ), c AS (SELECT * FROM app.basket_counts(p_as_of, p_level)
  ), u0 AS (
    -- the test is symmetric: one p per unordered pair; the family is every pair of items sold in the window
    SELECT least(c.ant, c.con) AS i1, greatest(c.ant, c.con) AS i2, max(c.items) AS items,
           max(c.n_ab) AS t_a, max(c.n_a) FILTER (WHERE c.ant < c.con) AS t_na, max(c.n_b) FILTER (WHERE c.ant < c.con) AS t_nb, max(c.n) AS t_n
    FROM c GROUP BY 1, 2
  ), pv AS (
    -- 0161: one test per distinct table of counts (a third of the pairs share theirs); the same function, the same p
    SELECT d.t_a, d.t_na, d.t_nb, d.t_n, app.fisher_greater(d.t_a, d.t_na, d.t_nb, d.t_n) AS p
    FROM (SELECT DISTINCT u0.t_a, u0.t_na, u0.t_nb, u0.t_n FROM u0) d
  ), u AS (
    SELECT u0.i1, u0.i2, u0.items, pv.p
    FROM u0 JOIN pv ON coalesce(pv.t_a, -1) = coalesce(u0.t_a, -1) AND coalesce(pv.t_na, -1) = coalesce(u0.t_na, -1)
                   AND coalesce(pv.t_nb, -1) = coalesce(u0.t_nb, -1) AND coalesce(pv.t_n, -1) = coalesce(u0.t_n, -1)
  ), bh AS (
    SELECT u.i1, u.i2, u.p, (u.items * (u.items - 1) / 2) AS m,
           row_number() OVER (ORDER BY u.p, u.i1, u.i2) AS rnk
    FROM u
  ), q AS (
    -- Benjamini-Hochberg: q_i = min over j >= i of p_j · m / j
    SELECT bh.i1, bh.i2, bh.p, bh.m,
           least(1, min(bh.p * bh.m / bh.rnk) OVER (ORDER BY bh.rnk DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS q
    FROM bh
  ), s AS (
    SELECT c.*, q.p, q.q, q.m,
           c.n_ab::numeric / c.n AS sup, c.n_ab::numeric / c.n_a AS conf,
           (c.n_ab::numeric / c.n_a) / (c.n_b::numeric / c.n) AS lft,
           -- Wilson 95% interval of the confidence P(B | A); lift bounds = those bounds ÷ P(B)
           ((c.n_ab::numeric / c.n_a + 1.9208 / c.n_a)
             - 1.96 * sqrt((c.n_ab::numeric / c.n_a) * (1 - c.n_ab::numeric / c.n_a) / c.n_a + 0.9604 / (c.n_a::numeric * c.n_a))) / (1 + 3.8416 / c.n_a) AS conf_lo,
           ((c.n_ab::numeric / c.n_a + 1.9208 / c.n_a)
             + 1.96 * sqrt((c.n_ab::numeric / c.n_a) * (1 - c.n_ab::numeric / c.n_a) / c.n_a + 0.9604 / (c.n_a::numeric * c.n_a))) / (1 + 3.8416 / c.n_a) AS conf_hi,
           CASE WHEN c.n_ab_old > 0 THEN (c.n_ab_old::numeric / c.n_a_old) / (c.n_b_old::numeric / c.n_old) ELSE 0 END AS l_old,
           CASE WHEN c.n_ab_new > 0 THEN (c.n_ab_new::numeric / c.n_a_new) / (c.n_b_new::numeric / c.n_new) ELSE 0 END AS l_new
    FROM c JOIN q ON q.i1 = least(c.ant, c.con) AND q.i2 = greatest(c.ant, c.con)
  )
  SELECT s.ant, s.con, s.n, s.n_a, s.n_b, s.n_ab, round(s.sup, 6), round(s.conf, 6), round(s.lft, 4),
         round(s.conf_lo / (s.n_b::numeric / s.n), 4), round(s.conf_hi / (s.n_b::numeric / s.n), 4),
         round(s.sup - (s.n_a::numeric / s.n) * (s.n_b::numeric / s.n), 6),
         CASE WHEN s.conf < 1 THEN round((1 - s.n_b::numeric / s.n) / (1 - s.conf), 4) END,
         round(s.p::numeric, 6), round(s.q::numeric, 6), round(s.l_old, 4), round(s.l_new, 4),
         s.l_old > 1 AND s.l_new > 1,
         s.n_ab >= cfg.n_min AND s.q <= cfg.max_q AND s.conf_lo / (s.n_b::numeric / s.n) > 1,
         s.m::integer,
         jsonb_build_object('window_days', s.window_days, 'level', p_level,
           'counts', jsonb_build_object('transactions', s.n, 'antecedent', s.n_a, 'consequent', s.n_b, 'pair', s.n_ab),
           'halves', jsonb_build_object('older', jsonb_build_object('transactions', s.n_old, 'pair', s.n_ab_old),
                                        'recent', jsonb_build_object('transactions', s.n_new, 'pair', s.n_ab_new)),
           'test', 'one-sided Fisher exact; Benjamini-Hochberg q over ' || s.m || ' pairs; 95% lift interval = Wilson interval of P(B|A) ÷ P(B)',
           'thresholds', jsonb_build_object('min_pair_count', cfg.n_min, 'max_q', cfg.max_q, 'lift_lower_bound_above', 1))
  FROM s CROSS JOIN cfg
$function$;

CREATE OR REPLACE FUNCTION app.basket_stats_fast(p_as_of date, p_level text)
 RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id(); v_snap public.basket_snapshots%ROWTYPE; v_role text; v_kept public.basket_stats_cache%ROWTYPE; v_stats jsonb;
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
    -- 0161: no current nightly copy -> the copy this store, role and date computed live, while its sales are unchanged
    -- (the nightly rule, app.sales_snapshot_current); else computed now and kept (the /basket page asks twice per view)
    v_role := CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END;
    SELECT * INTO v_kept FROM public.basket_stats_cache k
     WHERE k.seller_id = v_seller AND k.as_of = p_as_of AND k.level = p_level AND k.role = v_role;
    IF FOUND AND app.sales_snapshot_current(v_seller, p_as_of, v_kept.computed_at, p_level = 'category') THEN
      RETURN QUERY SELECT * FROM jsonb_to_recordset(v_kept.stats) AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
      RETURN;
    END IF;
    v_stats := coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM app.basket_stats(p_as_of, p_level) s), '[]');
    -- kept only where it may be: not in a read-only transaction, not by a caller without the right (a definer job)
    IF current_setting('transaction_read_only') <> 'on' AND has_function_privilege('app.basket_stats_keep(date, text, jsonb)', 'EXECUTE') THEN
      PERFORM app.basket_stats_keep(p_as_of, p_level, v_stats);
    END IF;
    RETURN QUERY SELECT * FROM jsonb_to_recordset(v_stats) AS x(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
           lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric,
           lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb);
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM app.basket_stats(p_as_of, p_level);
END $function$;

CREATE OR REPLACE FUNCTION app.basket_rule_significance_rows(p_as_of date, p_significant_only boolean)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH st AS (SELECT * FROM app.basket_stats_fast(p_as_of, 'product') x WHERE NOT p_significant_only OR x.significant   -- 0161: only the significant pairs when the caller keeps only those; 0076: the nightly snapshot while current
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
         round(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0) * st.confidence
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
REVOKE ALL ON FUNCTION app.basket_rule_significance_rows(date, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION app.basket_rule_significance_rows(date, boolean) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.basket_rule_significance(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT * FROM app.basket_rule_significance_rows(p_as_of, false)   -- 0161: the body moved there, every pair
$function$;

CREATE OR REPLACE FUNCTION public.bundle_candidates(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, confidence numeric, lift numeric, q_value numeric, antecedent_price numeric, consequent_price numeric, consequent_unit_profit numeric, consequent_dead_stock boolean, antecedent_orders_per_week numeric, uplift_cap numeric, ladder jsonb, recommended_discount_pct numeric, recommendation text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (SELECT * FROM app.basket_rule_significance_rows(p_as_of, true) WHERE recommendable   -- 0161: recommendable implies significant: the same rows, without building the other 99%
  ), cfg AS (
    SELECT coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100 AS cap,
           coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) AS max_d
  ), inv AS (
    SELECT ii.product_id, ii.is_dead_stock FROM public.inventory_intelligence(p_as_of) ii
  ), ords AS (
    SELECT it.product_id, count(DISTINCT i.id) / 8.0 AS per_week
    FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) AND i.purchased_at >= app.day_start(p_as_of - 56)
    GROUP BY 1
  ), base AS (
    SELECT r.*, pa.sale_price AS p_a, pb.sale_price AS p_b, greatest(r.consequent_unit_profit, 0) AS m_b,
           coalesce(iv.is_dead_stock, false) AS dead, coalesce(o.per_week, 0) AS a_week, cfg.cap, cfg.max_d
    FROM r JOIN public.products pa ON pa.id = r.antecedent_product_id JOIN public.products pb ON pb.id = r.consequent_product_id
    LEFT JOIN inv iv ON iv.product_id = r.consequent_product_id
    LEFT JOIN ords o ON o.product_id = r.antecedent_product_id
    CROSS JOIN cfg
  ), lad AS (
    SELECT b.antecedent_product_id AS a, b.consequent_product_id AS bb, d.pct,
           d.pct / 100 * b.p_b AS money,
           CASE WHEN b.m_b > d.pct / 100 * b.p_b THEN b.confidence * (d.pct / 100 * b.p_b) / (b.m_b - d.pct / 100 * b.p_b) END AS breakeven,
           (b.confidence + b.cap) * (b.m_b - d.pct / 100 * b.p_b) - b.confidence * b.m_b AS delta
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15), (20), (25), (30)) d(pct)
    WHERE d.pct <= b.max_d
  ), agg AS (
    SELECT a, bb,
           jsonb_agg(jsonb_build_object('discount_pct', pct, 'discount_toman', round(money, 0),
                     'breakeven_uplift_pp', CASE WHEN breakeven IS NOT NULL THEN round(breakeven * 100, 2) END,
                     'delta_net_profit_per_a_order_at_cap', round(delta, 0), 'profitable_at_cap', delta > 0) ORDER BY pct) AS ladder,
           min(pct) FILTER (WHERE delta > 0) AS best
    FROM lad GROUP BY 1, 2
  )
  SELECT b.antecedent_product_id, b.antecedent_sku, b.antecedent_name, b.consequent_product_id, b.consequent_sku, b.consequent_name,
         b.confidence, b.lift, b.q_value, b.p_a, b.p_b, b.consequent_unit_profit, b.dead, round(b.a_week, 2), b.cap,
         coalesce(g.ladder, '[]'::jsonb), coalesce(g.best, 0),
         CASE WHEN g.best IS NULL THEN 'show_together_no_discount' ELSE 'discount_bundle' END,
         jsonb_build_object('formula', 'ΔNetProfit per A order = (c + u)·(m_B − d·p_B) − c·m_B; break-even u* = c·d·p_B / (m_B − d·p_B)',
           'uplift', 'no measured bundle uplift yet: u is the unproven cap ' || round(b.cap * 100, 1) || ' pp (an upper bound, not a promise)',
           'c', b.confidence, 'm_b', b.m_b, 'p_b', b.p_b,
           'expected_delta_4_weeks_at_cap', CASE WHEN g.best IS NOT NULL THEN round(b.a_week * 4 *
             ((b.confidence + b.cap) * (b.m_b - g.best / 100 * b.p_b) - b.confidence * b.m_b), 0) END,
           'dead_stock_note', CASE WHEN b.dead THEN 'the add-on is dead stock: a bundle is one of its clearance routes' END)
  FROM base b LEFT JOIN agg g ON g.a = b.antecedent_product_id AND g.bb = b.consequent_product_id
  ORDER BY (g.best IS NOT NULL) DESC, b.rank_score DESC, b.antecedent_sku, b.consequent_sku
$function$;

REVOKE CREATE ON SCHEMA app FROM app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE STRICT
 SET search_path TO ''
AS $function$
  -- 0074: terms by the recurrence P(x+1)/P(x) = (na-x)(nb-x) / ((x+1)(n-na-nb+x+1)): ln_gamma (a plpgsql Lanczos loop) only for
  -- the first term instead of six calls per term; the first term is computed once (OFFSET 0 keeps it from being inlined into
  -- every row). Terms below e^-700 add nothing to a probability and are left out (0072).
  SELECT least(1, coalesce(sum(exp(t.lp)) FILTER (WHERE t.lp > -700), 0))
  FROM (SELECT r.lo, r.hi, (app.ln_gamma(p_na + 1) - app.ln_gamma(r.lo + 1) - app.ln_gamma(p_na - r.lo + 1))
                         + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - r.lo + 1) - app.ln_gamma(p_n - p_na - p_nb + r.lo + 1))
                         - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1)) AS lp0
          FROM (SELECT greatest(p_a, p_nb - (p_n - p_na), 0) AS lo, least(p_na, p_nb) AS hi) r
         WHERE r.lo <= r.hi
        OFFSET 0) b,
       LATERAL (SELECT b.lp0 + coalesce(sum(s.step) OVER (ORDER BY s.x ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS lp
                FROM (SELECT x, CASE WHEN x < b.hi THEN ln((p_na - x)::float8) + ln((p_nb - x)::float8) - ln((x + 1)::float8)
                                                         - ln((p_n - p_na - p_nb + x + 1)::float8) ELSE 0 END AS step
                      FROM generate_series(b.lo, b.hi) x) s) t
$function$;

CREATE OR REPLACE FUNCTION app.basket_stats(p_as_of date, p_level text)
 RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce((SELECT s.mb_min_pair_count FROM public.analytics_settings s), 5) AS n_min,
           coalesce((SELECT s.mb_max_q FROM public.analytics_settings s), 0.05) AS max_q
  ), c AS (SELECT * FROM app.basket_counts(p_as_of, p_level)
  ), u AS (
    -- the test is symmetric: one p per unordered pair; the family is every pair of items sold in the window
    SELECT least(c.ant, c.con) AS i1, greatest(c.ant, c.con) AS i2, max(c.items) AS items,
           app.fisher_greater(max(c.n_ab), max(c.n_a) FILTER (WHERE c.ant < c.con), max(c.n_b) FILTER (WHERE c.ant < c.con), max(c.n)) AS p
    FROM c GROUP BY 1, 2
  ), bh AS (
    SELECT u.i1, u.i2, u.p, (u.items * (u.items - 1) / 2) AS m,
           row_number() OVER (ORDER BY u.p, u.i1, u.i2) AS rnk
    FROM u
  ), q AS (
    -- Benjamini-Hochberg: q_i = min over j >= i of p_j · m / j
    SELECT bh.i1, bh.i2, bh.p, bh.m,
           least(1, min(bh.p * bh.m / bh.rnk) OVER (ORDER BY bh.rnk DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS q
    FROM bh
  ), s AS (
    SELECT c.*, q.p, q.q, q.m,
           c.n_ab::numeric / c.n AS sup, c.n_ab::numeric / c.n_a AS conf,
           (c.n_ab::numeric / c.n_a) / (c.n_b::numeric / c.n) AS lft,
           -- Wilson 95% interval of the confidence P(B | A); lift bounds = those bounds ÷ P(B)
           ((c.n_ab::numeric / c.n_a + 1.9208 / c.n_a)
             - 1.96 * sqrt((c.n_ab::numeric / c.n_a) * (1 - c.n_ab::numeric / c.n_a) / c.n_a + 0.9604 / (c.n_a::numeric * c.n_a))) / (1 + 3.8416 / c.n_a) AS conf_lo,
           ((c.n_ab::numeric / c.n_a + 1.9208 / c.n_a)
             + 1.96 * sqrt((c.n_ab::numeric / c.n_a) * (1 - c.n_ab::numeric / c.n_a) / c.n_a + 0.9604 / (c.n_a::numeric * c.n_a))) / (1 + 3.8416 / c.n_a) AS conf_hi,
           CASE WHEN c.n_ab_old > 0 THEN (c.n_ab_old::numeric / c.n_a_old) / (c.n_b_old::numeric / c.n_old) ELSE 0 END AS l_old,
           CASE WHEN c.n_ab_new > 0 THEN (c.n_ab_new::numeric / c.n_a_new) / (c.n_b_new::numeric / c.n_new) ELSE 0 END AS l_new
    FROM c JOIN q ON q.i1 = least(c.ant, c.con) AND q.i2 = greatest(c.ant, c.con)
  )
  SELECT s.ant, s.con, s.n, s.n_a, s.n_b, s.n_ab, round(s.sup, 6), round(s.conf, 6), round(s.lft, 4),
         round(s.conf_lo / (s.n_b::numeric / s.n), 4), round(s.conf_hi / (s.n_b::numeric / s.n), 4),
         round(s.sup - (s.n_a::numeric / s.n) * (s.n_b::numeric / s.n), 6),
         CASE WHEN s.conf < 1 THEN round((1 - s.n_b::numeric / s.n) / (1 - s.conf), 4) END,
         round(s.p::numeric, 6), round(s.q::numeric, 6), round(s.l_old, 4), round(s.l_new, 4),
         s.l_old > 1 AND s.l_new > 1,
         s.n_ab >= cfg.n_min AND s.q <= cfg.max_q AND s.conf_lo / (s.n_b::numeric / s.n) > 1,
         s.m::integer,
         jsonb_build_object('window_days', s.window_days, 'level', p_level,
           'counts', jsonb_build_object('transactions', s.n, 'antecedent', s.n_a, 'consequent', s.n_b, 'pair', s.n_ab),
           'halves', jsonb_build_object('older', jsonb_build_object('transactions', s.n_old, 'pair', s.n_ab_old),
                                        'recent', jsonb_build_object('transactions', s.n_new, 'pair', s.n_ab_new)),
           'test', 'one-sided Fisher exact; Benjamini-Hochberg q over ' || s.m || ' pairs; 95% lift interval = Wilson interval of P(B|A) ÷ P(B)',
           'thresholds', jsonb_build_object('min_pair_count', cfg.n_min, 'max_q', cfg.max_q, 'lift_lower_bound_above', 1))
  FROM s CROSS JOIN cfg
$function$;

CREATE OR REPLACE FUNCTION app.basket_stats_fast(p_as_of date, p_level text)
 RETURNS TABLE(ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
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
END $function$;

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
         round(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0) * st.confidence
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

CREATE OR REPLACE FUNCTION public.bundle_candidates(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, confidence numeric, lift numeric, q_value numeric, antecedent_price numeric, consequent_price numeric, consequent_unit_profit numeric, consequent_dead_stock boolean, antecedent_orders_per_week numeric, uplift_cap numeric, ladder jsonb, recommended_discount_pct numeric, recommendation text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (SELECT * FROM public.basket_rule_significance(p_as_of) WHERE recommendable
  ), cfg AS (
    SELECT coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100 AS cap,
           coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) AS max_d
  ), inv AS (
    SELECT ii.product_id, ii.is_dead_stock FROM public.inventory_intelligence(p_as_of) ii
  ), ords AS (
    SELECT it.product_id, count(DISTINCT i.id) / 8.0 AS per_week
    FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) AND i.purchased_at >= app.day_start(p_as_of - 56)
    GROUP BY 1
  ), base AS (
    SELECT r.*, pa.sale_price AS p_a, pb.sale_price AS p_b, greatest(r.consequent_unit_profit, 0) AS m_b,
           coalesce(iv.is_dead_stock, false) AS dead, coalesce(o.per_week, 0) AS a_week, cfg.cap, cfg.max_d
    FROM r JOIN public.products pa ON pa.id = r.antecedent_product_id JOIN public.products pb ON pb.id = r.consequent_product_id
    LEFT JOIN inv iv ON iv.product_id = r.consequent_product_id
    LEFT JOIN ords o ON o.product_id = r.antecedent_product_id
    CROSS JOIN cfg
  ), lad AS (
    SELECT b.antecedent_product_id AS a, b.consequent_product_id AS bb, d.pct,
           d.pct / 100 * b.p_b AS money,
           CASE WHEN b.m_b > d.pct / 100 * b.p_b THEN b.confidence * (d.pct / 100 * b.p_b) / (b.m_b - d.pct / 100 * b.p_b) END AS breakeven,
           (b.confidence + b.cap) * (b.m_b - d.pct / 100 * b.p_b) - b.confidence * b.m_b AS delta
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15), (20), (25), (30)) d(pct)
    WHERE d.pct <= b.max_d
  ), agg AS (
    SELECT a, bb,
           jsonb_agg(jsonb_build_object('discount_pct', pct, 'discount_toman', round(money, 0),
                     'breakeven_uplift_pp', CASE WHEN breakeven IS NOT NULL THEN round(breakeven * 100, 2) END,
                     'delta_net_profit_per_a_order_at_cap', round(delta, 0), 'profitable_at_cap', delta > 0) ORDER BY pct) AS ladder,
           min(pct) FILTER (WHERE delta > 0) AS best
    FROM lad GROUP BY 1, 2
  )
  SELECT b.antecedent_product_id, b.antecedent_sku, b.antecedent_name, b.consequent_product_id, b.consequent_sku, b.consequent_name,
         b.confidence, b.lift, b.q_value, b.p_a, b.p_b, b.consequent_unit_profit, b.dead, round(b.a_week, 2), b.cap,
         coalesce(g.ladder, '[]'::jsonb), coalesce(g.best, 0),
         CASE WHEN g.best IS NULL THEN 'show_together_no_discount' ELSE 'discount_bundle' END,
         jsonb_build_object('formula', 'ΔNetProfit per A order = (c + u)·(m_B − d·p_B) − c·m_B; break-even u* = c·d·p_B / (m_B − d·p_B)',
           'uplift', 'no measured bundle uplift yet: u is the unproven cap ' || round(b.cap * 100, 1) || ' pp (an upper bound, not a promise)',
           'c', b.confidence, 'm_b', b.m_b, 'p_b', b.p_b,
           'expected_delta_4_weeks_at_cap', CASE WHEN g.best IS NOT NULL THEN round(b.a_week * 4 *
             ((b.confidence + b.cap) * (b.m_b - g.best / 100 * b.p_b) - b.confidence * b.m_b), 0) END,
           'dead_stock_note', CASE WHEN b.dead THEN 'the add-on is dead stock: a bundle is one of its clearance routes' END)
  FROM base b LEFT JOIN agg g ON g.a = b.antecedent_product_id AND g.bb = b.consequent_product_id
  ORDER BY (g.best IS NOT NULL) DESC, b.rank_score DESC, b.antecedent_sku, b.consequent_sku
$function$;

DROP FUNCTION IF EXISTS app.basket_rule_significance_rows(date, boolean);
DROP FUNCTION IF EXISTS app.basket_stats_keep(date, text, jsonb);
DROP TABLE IF EXISTS public.basket_stats_cache;
