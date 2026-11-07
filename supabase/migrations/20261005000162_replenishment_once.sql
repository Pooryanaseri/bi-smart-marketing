-- =============================================================================
-- 20261005000162_replenishment_once
-- The home page's goal card (public.goal_levers) took 12.7 s on a store with
-- 20k customers, 150k invoices and 500 products whenever its 30-minute copy
-- was missing; 7.9 s of it was public.replenishment_report: last_buy (each
-- customer's last purchase of each product) is read once, inside the per-
-- product count of customers due, so the planner inlined it there and joined
-- two years of invoice lines once per product (500 times).
-- - last_buy AS MATERIALIZED: built once. 7.9 s -> 0.77 s, the same 500 rows
--   (same md5); the query is otherwise as before (0084).
-- Down: the previous definition.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.replenishment_report(p_as_of date)
 RETURNS TABLE(product_id uuid, product_name text, sku text, is_active boolean, replenish_days smallint, buyers integer, repeat_buyers integer, intervals integer, median_days numeric, cv numeric, verdict text, cycle_days integer, source text, due_customers integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH c AS (SELECT * FROM app.replenishment_cycles(app.require_seller(), p_as_of)),
  last_buy AS MATERIALIZED (   -- 0162: built once, not once per product by the count below
    SELECT i.customer_id, it.product_id, max((i.purchased_at AT TIME ZONE app.business_tz())::date) AS last_d
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < app.day_start(p_as_of)
      AND it.product_id IN (SELECT c.product_id FROM c WHERE c.cycle_days IS NOT NULL)
    GROUP BY 1, 2
  )
  SELECT c.product_id, p.name, p.sku, p.is_active, p.replenish_days, c.buyers, c.repeat_buyers, c.intervals, c.median_days,
         c.cv, c.verdict, c.cycle_days, c.source,
         (SELECT count(*)::int FROM last_buy l WHERE l.product_id = c.product_id
             AND p_as_of - l.last_d >= c.cycle_days AND p_as_of - l.last_d < 1.5 * c.cycle_days)
  FROM c JOIN public.products p ON p.id = c.product_id
  ORDER BY (c.cycle_days IS NULL), c.intervals DESC, p.name
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.replenishment_report(p_as_of date)
 RETURNS TABLE(product_id uuid, product_name text, sku text, is_active boolean, replenish_days smallint, buyers integer, repeat_buyers integer, intervals integer, median_days numeric, cv numeric, verdict text, cycle_days integer, source text, due_customers integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH c AS (SELECT * FROM app.replenishment_cycles(app.require_seller(), p_as_of)),
  last_buy AS (
    SELECT i.customer_id, it.product_id, max((i.purchased_at AT TIME ZONE app.business_tz())::date) AS last_d
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < app.day_start(p_as_of)
      AND it.product_id IN (SELECT c.product_id FROM c WHERE c.cycle_days IS NOT NULL)
    GROUP BY 1, 2
  )
  SELECT c.product_id, p.name, p.sku, p.is_active, p.replenish_days, c.buyers, c.repeat_buyers, c.intervals, c.median_days,
         c.cv, c.verdict, c.cycle_days, c.source,
         (SELECT count(*)::int FROM last_buy l WHERE l.product_id = c.product_id
             AND p_as_of - l.last_d >= c.cycle_days AND p_as_of - l.last_d < 1.5 * c.cycle_days)
  FROM c JOIN public.products p ON p.id = c.product_id
  ORDER BY (c.cycle_days IS NULL), c.intervals DESC, p.name
$function$;
