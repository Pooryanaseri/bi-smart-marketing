-- =============================================================================
-- 20261005000160_basket_rules_plan
-- Measured on a store with 20k customers, 150k invoices, 300k lines and 500
-- products, as the app runs it (role authenticated, under RLS):
-- public.market_basket_rules (180 days of baskets) ran for more than 9 minutes.
-- /kpi and /report hit their 60 s statement limit whenever no stored copy of
-- that day's rules existed (a store without the nightly worker, or a day the
-- nightly run had not reached), and the nightly basket job took as long.
-- The plan recounted all baskets (n_tx) once per product pair (9,616 times
-- for 45 days; ~110k for 180), and joined the one-row-estimated CTEs row by row.
-- - n_tx AS MATERIALIZED: counted once.
-- - SET enable_nestloop = off for this function only: its CTEs are hashed.
-- 45 days: 13.9 s -> under 1 s; 180 days: > 9 min -> 3.2 s. Same rows, same
-- order: the query is otherwise byte for byte the 0013 definition.
-- Down: the 0013 definition (without the two changes).
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.market_basket_rules(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS TABLE(seller_id uuid, antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, consequent_unit_profit numeric, consequent_in_stock boolean, is_active boolean, score numeric, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
 SET enable_nestloop TO 'off'
AS $function$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.mb_window_days, 180)    AS w,
         coalesce(s.mb_min_pair_count, 5)   AS n_min,
         coalesce(s.mb_w_profit, 0.4)       AS w_profit,
         coalesce(s.mb_w_confidence, 0.4)   AS w_conf,
         coalesce(s.mb_w_stock, 0.2)        AS w_stock
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
lines AS (
  SELECT it.seller_id, it.invoice_id, it.product_id, it.quantity, it.net_profit
  FROM public.v_valid_invoices inv
  JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  JOIN cfg c ON c.seller_id = inv.seller_id
  CROSS JOIN params
  WHERE inv.status = 'completed'
    AND inv.purchased_at <  params.cutoff
    AND inv.purchased_at >= params.cutoff - make_interval(days => c.w)
),
tx AS (
  SELECT DISTINCT l.seller_id, l.invoice_id, l.product_id FROM lines l
),
n_tx AS MATERIALIZED (   -- 0160: counted once, not once per product pair
  SELECT t.seller_id, count(DISTINCT t.invoice_id)::integer AS n FROM tx t GROUP BY t.seller_id
),
item_n AS (
  SELECT t.seller_id, t.product_id, count(*)::integer AS n FROM tx t GROUP BY t.seller_id, t.product_id
),
pairs AS (
  SELECT a.seller_id, a.product_id AS ant, b.product_id AS con, count(*)::integer AS n_ab
  FROM tx a
  JOIN tx b ON b.seller_id = a.seller_id AND b.invoice_id = a.invoice_id AND b.product_id <> a.product_id
  GROUP BY a.seller_id, a.product_id, b.product_id
),
unit_profit AS (
  SELECT l.seller_id, l.product_id, sum(l.net_profit) / nullif(sum(l.quantity), 0) AS up
  FROM lines l GROUP BY l.seller_id, l.product_id
),
stock AS (
  SELECT e.seller_id, e.product_id, sum(e.quantity) AS on_hand
  FROM public.inventory_events e CROSS JOIN params
  WHERE e.occurred_at < params.cutoff
  GROUP BY e.seller_id, e.product_id
),
metrics AS (
  SELECT p.seller_id, p.ant, p.con, p.n_ab,
         nt.n AS n_t, ia.n AS n_a, ib.n AS n_b,
         c.w, c.n_min, c.w_profit, c.w_conf, c.w_stock,
         p.n_ab::numeric / nt.n                                 AS sup,
         p.n_ab::numeric / ia.n                                 AS conf,
         (p.n_ab::numeric / ia.n) / (ib.n::numeric / nt.n)      AS lft,
         round(coalesce(up.up, 0), 0)                           AS unit_profit,
         coalesce(st.on_hand, 0) > 0                            AS in_stock
  FROM pairs p
  JOIN n_tx nt   ON nt.seller_id = p.seller_id
  JOIN item_n ia ON ia.seller_id = p.seller_id AND ia.product_id = p.ant
  JOIN item_n ib ON ib.seller_id = p.seller_id AND ib.product_id = p.con
  JOIN cfg c     ON c.seller_id = p.seller_id
  LEFT JOIN unit_profit up ON up.seller_id = p.seller_id AND up.product_id = p.con
  LEFT JOIN stock st       ON st.seller_id = p.seller_id AND st.product_id = p.con
),
ranked AS (
  SELECT m.*,
         (m.n_ab >= m.n_min AND m.lft > 1) AS active,
         max(greatest(m.unit_profit, 0)) OVER (PARTITION BY m.seller_id) AS max_profit
  FROM metrics m
)
SELECT
  r.seller_id, r.ant, pa.sku, pa.name, r.con, pb.sku, pb.name,
  r.n_t, r.n_a, r.n_b, r.n_ab,
  round(r.sup, 6), round(r.conf, 6), round(r.lft, 4),
  r.unit_profit, r.in_stock, r.active,
  round(
    r.w_profit * CASE WHEN r.max_profit > 0 THEN greatest(r.unit_profit, 0) / r.max_profit ELSE 0 END
    + r.w_conf * r.conf
    + r.w_stock * CASE WHEN r.in_stock THEN 1 ELSE 0 END, 4),
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed)',
    'window_days', r.w,
    'counts', jsonb_build_object('transactions', r.n_t, 'antecedent', r.n_a, 'consequent', r.n_b, 'pair', r.n_ab),
    'formulas', jsonb_build_object(
      'support', format('%s / %s', r.n_ab, r.n_t),
      'confidence', format('%s / %s', r.n_ab, r.n_a),
      'lift', format('(%s / %s) / (%s / %s)', r.n_ab, r.n_a, r.n_b, r.n_t)),
    'activation', jsonb_build_object(
      'min_pair_count', r.n_min, 'pair_count_ok', r.n_ab >= r.n_min, 'lift_above_1', r.lft > 1),
    'score_weights', jsonb_build_object('profit', r.w_profit, 'confidence', r.w_conf, 'in_stock', r.w_stock),
    'consequent_unit_net_profit', r.unit_profit,
    'consequent_in_stock', r.in_stock)
FROM ranked r
JOIN public.products pa ON pa.seller_id = r.seller_id AND pa.id = r.ant
JOIN public.products pb ON pb.seller_id = r.seller_id AND pb.id = r.con
ORDER BY r.seller_id, r.active DESC, 18 DESC, pa.sku, pb.sku
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.market_basket_rules(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS TABLE(seller_id uuid, antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text, consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer, support numeric, confidence numeric, lift numeric, consequent_unit_profit numeric, consequent_in_stock boolean, is_active boolean, score numeric, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.mb_window_days, 180)    AS w,
         coalesce(s.mb_min_pair_count, 5)   AS n_min,
         coalesce(s.mb_w_profit, 0.4)       AS w_profit,
         coalesce(s.mb_w_confidence, 0.4)   AS w_conf,
         coalesce(s.mb_w_stock, 0.2)        AS w_stock
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
lines AS (
  SELECT it.seller_id, it.invoice_id, it.product_id, it.quantity, it.net_profit
  FROM public.v_valid_invoices inv
  JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  JOIN cfg c ON c.seller_id = inv.seller_id
  CROSS JOIN params
  WHERE inv.status = 'completed'
    AND inv.purchased_at <  params.cutoff
    AND inv.purchased_at >= params.cutoff - make_interval(days => c.w)
),
tx AS (
  SELECT DISTINCT l.seller_id, l.invoice_id, l.product_id FROM lines l
),
n_tx AS (
  SELECT t.seller_id, count(DISTINCT t.invoice_id)::integer AS n FROM tx t GROUP BY t.seller_id
),
item_n AS (
  SELECT t.seller_id, t.product_id, count(*)::integer AS n FROM tx t GROUP BY t.seller_id, t.product_id
),
pairs AS (
  SELECT a.seller_id, a.product_id AS ant, b.product_id AS con, count(*)::integer AS n_ab
  FROM tx a
  JOIN tx b ON b.seller_id = a.seller_id AND b.invoice_id = a.invoice_id AND b.product_id <> a.product_id
  GROUP BY a.seller_id, a.product_id, b.product_id
),
unit_profit AS (
  SELECT l.seller_id, l.product_id, sum(l.net_profit) / nullif(sum(l.quantity), 0) AS up
  FROM lines l GROUP BY l.seller_id, l.product_id
),
stock AS (
  SELECT e.seller_id, e.product_id, sum(e.quantity) AS on_hand
  FROM public.inventory_events e CROSS JOIN params
  WHERE e.occurred_at < params.cutoff
  GROUP BY e.seller_id, e.product_id
),
metrics AS (
  SELECT p.seller_id, p.ant, p.con, p.n_ab,
         nt.n AS n_t, ia.n AS n_a, ib.n AS n_b,
         c.w, c.n_min, c.w_profit, c.w_conf, c.w_stock,
         p.n_ab::numeric / nt.n                                 AS sup,
         p.n_ab::numeric / ia.n                                 AS conf,
         (p.n_ab::numeric / ia.n) / (ib.n::numeric / nt.n)      AS lft,
         round(coalesce(up.up, 0), 0)                           AS unit_profit,
         coalesce(st.on_hand, 0) > 0                            AS in_stock
  FROM pairs p
  JOIN n_tx nt   ON nt.seller_id = p.seller_id
  JOIN item_n ia ON ia.seller_id = p.seller_id AND ia.product_id = p.ant
  JOIN item_n ib ON ib.seller_id = p.seller_id AND ib.product_id = p.con
  JOIN cfg c     ON c.seller_id = p.seller_id
  LEFT JOIN unit_profit up ON up.seller_id = p.seller_id AND up.product_id = p.con
  LEFT JOIN stock st       ON st.seller_id = p.seller_id AND st.product_id = p.con
),
ranked AS (
  SELECT m.*,
         (m.n_ab >= m.n_min AND m.lft > 1) AS active,
         max(greatest(m.unit_profit, 0)) OVER (PARTITION BY m.seller_id) AS max_profit
  FROM metrics m
)
SELECT
  r.seller_id, r.ant, pa.sku, pa.name, r.con, pb.sku, pb.name,
  r.n_t, r.n_a, r.n_b, r.n_ab,
  round(r.sup, 6), round(r.conf, 6), round(r.lft, 4),
  r.unit_profit, r.in_stock, r.active,
  round(
    r.w_profit * CASE WHEN r.max_profit > 0 THEN greatest(r.unit_profit, 0) / r.max_profit ELSE 0 END
    + r.w_conf * r.conf
    + r.w_stock * CASE WHEN r.in_stock THEN 1 ELSE 0 END, 4),
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed)',
    'window_days', r.w,
    'counts', jsonb_build_object('transactions', r.n_t, 'antecedent', r.n_a, 'consequent', r.n_b, 'pair', r.n_ab),
    'formulas', jsonb_build_object(
      'support', format('%s / %s', r.n_ab, r.n_t),
      'confidence', format('%s / %s', r.n_ab, r.n_a),
      'lift', format('(%s / %s) / (%s / %s)', r.n_ab, r.n_a, r.n_b, r.n_t)),
    'activation', jsonb_build_object(
      'min_pair_count', r.n_min, 'pair_count_ok', r.n_ab >= r.n_min, 'lift_above_1', r.lft > 1),
    'score_weights', jsonb_build_object('profit', r.w_profit, 'confidence', r.w_conf, 'in_stock', r.w_stock),
    'consequent_unit_net_profit', r.unit_profit,
    'consequent_in_stock', r.in_stock)
FROM ranked r
JOIN public.products pa ON pa.seller_id = r.seller_id AND pa.id = r.ant
JOIN public.products pb ON pb.seller_id = r.seller_id AND pb.id = r.con
ORDER BY r.seller_id, r.active DESC, 18 DESC, pa.sku, pb.sku
$function$;
