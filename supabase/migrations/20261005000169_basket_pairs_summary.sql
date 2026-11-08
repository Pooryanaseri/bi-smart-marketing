-- =============================================================================
-- 20261005000169_basket_pairs_summary
-- «سبد و بسته» (/basket) shows 15 pairs, the number of significant ones and the
-- window of the test; it built the whole significance table for that (110k
-- rows on a store with 20k customers and 500 products, each with its evidence
-- object): 3.5 s per view with a current nightly copy.
-- - public.basket_pairs_summary(as_of): the same rows the page computed from
--   basket_rule_significance (the 15 strongest unordered pairs with 2+
--   co-purchases, the first direction in that function's own order, then q
--   ascending and lift descending, that order breaking ties; the significant
--   row count; the first row's evidence), ordering narrow rows and building
--   the evidence only for the rows returned. Same columns as
--   basket_rule_significance, plus ordinality, significant_rows and
--   first_evidence on every row (a store with no pairs: one row of NULLs with
--   the count). VOLATILE: app.basket_stats_fast may keep its live result (0161).
-- Down: the function dropped (the page falls back to its previous query).
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.basket_pairs_summary(p_as_of date)
 RETURNS TABLE(antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean, consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric, recommendable boolean, evidence jsonb, ordinality bigint, significant_rows bigint, first_evidence jsonb)
 LANGUAGE sql
 VOLATILE
 SET search_path TO ''
AS $function$
  WITH st AS MATERIALIZED (SELECT * FROM app.basket_stats_fast(p_as_of, 'product')
  ), stock AS (
    SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of) GROUP BY 1
  ), demand AS (
    SELECT f.scope_id, sum(f.yhat) AS units FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.horizon_weeks <= 4
      AND f.as_of = (SELECT max(as_of) FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of)
    GROUP BY 1
  ), profit AS (
    SELECT u.product_id, u.up FROM app.basket_unit_profit(p_as_of) u
  ), r AS MATERIALIZED (
    -- app.basket_rule_significance_rows (0161), every pair, without its evidence object: the same values and order
    SELECT st.ant, pa.sku AS a_sku, pa.name AS a_name, st.con, pb.sku AS b_sku, pb.name AS b_name, st.n, st.n_a, st.n_b, st.n_ab,
           st.support, st.confidence, st.lift, st.lift_lo, st.lift_hi, st.leverage, st.conviction, st.p_value, st.q_value,
           st.lift_older, st.lift_recent, st.stable, st.significant,
           coalesce(sk.on_hand, 0) AS on_hand,
           round(CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                      WHEN dm.units IS NULL OR dm.units <= 0 THEN 1
                      ELSE least(1, sk.on_hand / dm.units) END, 4) AS avail,
           round(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0) AS unit_profit,
           round(greatest(coalesce(pf.up, pb.sale_price - pb.decision_cost), 0) * st.confidence
                 * CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                        WHEN dm.units IS NULL OR dm.units <= 0 THEN 1 ELSE least(1, sk.on_hand / dm.units) END, 0) AS rank_score,
           st.significant AND pa.is_active AND pb.is_active AND coalesce(sk.on_hand, 0) > 0 AS recommendable,
           (st.significant AND pb.is_active AND coalesce(sk.on_hand, 0) > 0) AS first_key,
           pb.is_active AS b_active, dm.units, st.evidence AS st_evidence
      FROM st
      JOIN public.products pa ON pa.id = st.ant
      JOIN public.products pb ON pb.id = st.con
      LEFT JOIN stock sk ON sk.product_id = st.con
      LEFT JOIN demand dm ON dm.scope_id = st.con
      LEFT JOIN profit pf ON pf.product_id = st.con
  ), o AS MATERIALIZED (
    SELECT r.*, row_number() OVER (ORDER BY r.first_key DESC, r.rank_score DESC, r.p_value, r.a_sku, r.b_sku) AS ord FROM r
  ), one AS (
    SELECT DISTINCT ON (least(o.ant, o.con), greatest(o.ant, o.con)) o.*
      FROM o WHERE o.n_ab >= 2
     ORDER BY least(o.ant, o.con), greatest(o.ant, o.con), o.ord
  ), top AS (
    SELECT * FROM one ORDER BY coalesce(one.q_value, 0), coalesce(one.lift, 0) DESC, one.ord LIMIT 15
  ), summary AS (
    SELECT count(*) FILTER (WHERE o.significant) AS significant_rows,
           (SELECT o1.st_evidence || jsonb_build_object('consequent_active', o1.b_active, 'consequent_on_hand', o1.on_hand,
                     'consequent_4w_forecast_units', round(o1.units, 1),
                     'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer')
              FROM o o1 WHERE o1.ord = 1) AS first_evidence
      FROM o
  )
  SELECT t.ant, t.a_sku, t.a_name, t.con, t.b_sku, t.b_name, t.n, t.n_a, t.n_b, t.n_ab, t.support, t.confidence, t.lift,
         t.lift_lo, t.lift_hi, t.leverage, t.conviction, t.p_value, t.q_value, t.lift_older, t.lift_recent, t.stable, t.significant,
         t.on_hand, t.avail, t.unit_profit, t.rank_score, t.recommendable,
         t.st_evidence || jsonb_build_object('consequent_active', t.b_active, 'consequent_on_hand', t.on_hand,
           'consequent_4w_forecast_units', round(t.units, 1),
           'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer'),
         t.ord, s.significant_rows, s.first_evidence
    FROM summary s LEFT JOIN top t ON true
   ORDER BY coalesce(t.q_value, 0), coalesce(t.lift, 0) DESC, t.ord
$function$;
REVOKE ALL ON FUNCTION public.basket_pairs_summary(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.basket_pairs_summary(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.basket_pairs_summary(date);
