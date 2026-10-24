-- =============================================================================
-- 20261005000110_product_pnl
-- Which products really make money once everything is counted? Margins on
-- the price list hide returns, discounts, the cost of holding stock and, with
-- inflation, the gap between what the stock cost and what the next unit will
-- cost.
-- - public.product_pnl(as_of, days): per active product over the period
--   (valid invoices only, GR-08):
--   * revenue and recorded net profit of completed sales (after line and
--     invoice discounts, at the cost each sale was recorded with);
--   * discounts given on its lines;
--   * returns: units returned, and the store's cost per returned order
--     (0078) shared over the returned order's lines by value;
--   * holding: today's stock × decision cost × the monthly holding cost the
--     owner entered (0080) × the period's months (today's stock stands in for
--     the period's average, said in the evidence);
--   * replacement gap: units sold × (today's decision cost − the cost they
--     were sold at), when today's purchase cost is higher (0098): the profit
--     the same sales would make if the shelf is refilled at today's prices;
--   * profit after all of it, its share of revenue, and a verdict: loss,
--     thin (under 5% of revenue) or ok.
--   Evidence per product (GR-09). Nothing is changed.
-- Down: the function is dropped.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.product_pnl(p_as_of date, p_days integer DEFAULT 90)
 RETURNS TABLE (product_id uuid, sku text, product_name text, units integer, revenue numeric, net_profit numeric, discounts numeric,
                returned_units integer, return_costs numeric, holding_cost numeric, replacement_gap numeric, profit_after_all numeric,
                margin_after_all numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT s.return_cost_per_order AS ret_cost, s.holding_cost_pct_month / 100.0 AS h
    FROM (SELECT 1) one LEFT JOIN public.analytics_settings s ON true
  ), lines AS (
    SELECT it.product_id, i.id AS invoice_id, i.status, it.quantity, it.unit_price, coalesce(it.discount_amount, 0) AS disc,
           it.net_profit, it.cost_price, it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS value,
           sum(it.quantity * it.unit_price - coalesce(it.discount_amount, 0)) OVER (PARTITION BY i.id) AS invoice_value
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.status IN ('completed', 'returned') AND it.product_id IS NOT NULL
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), stock AS (
    SELECT e.product_id, greatest(sum(e.quantity), 0) AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of + 1) GROUP BY e.product_id
  ), agg AS (
    SELECT l.product_id,
           coalesce(sum(l.quantity) FILTER (WHERE l.status = 'completed'), 0)::integer AS units,
           coalesce(sum(l.value) FILTER (WHERE l.status = 'completed'), 0) AS revenue,
           coalesce(sum(l.net_profit) FILTER (WHERE l.status = 'completed'), 0) AS np,
           coalesce(sum(l.disc) FILTER (WHERE l.status = 'completed'), 0) AS disc,
           coalesce(sum(l.quantity) FILTER (WHERE l.status = 'returned'), 0)::integer AS ret_units,
           coalesce(sum(l.value / nullif(l.invoice_value, 0)) FILTER (WHERE l.status = 'returned'), 0) AS ret_orders_share,
           coalesce(sum(l.quantity * l.cost_price) FILTER (WHERE l.status = 'completed'), 0) AS cost_sold
    FROM lines l GROUP BY l.product_id
  ), calc AS (
    SELECT p.id, p.sku, p.name, a.*, coalesce(st.on_hand, 0) AS on_hand, p.decision_cost, c.ret_cost, c.h,
           a.ret_orders_share * coalesce(c.ret_cost, 0) AS ret_total,
           coalesce(st.on_hand, 0) * p.decision_cost * coalesce(c.h, 0) * p_days / 30.4375 AS hold,
           -- today's cost above the cost the units were sold at: profit the same sales lose once the shelf is refilled
           greatest(0, a.units * p.decision_cost - a.cost_sold) AS gap
    FROM public.products p
    JOIN agg a ON a.product_id = p.id
    LEFT JOIN stock st ON st.product_id = p.id
    CROSS JOIN cfg c
  )
  SELECT x.id, x.sku, x.name, x.units, round(x.revenue, 0), round(x.np, 0), round(x.disc, 0), x.ret_units,
         round(x.ret_total, 0), round(x.hold, 0), round(x.gap, 0), round(x.np - x.ret_total - x.hold - x.gap, 0),
         round((x.np - x.ret_total - x.hold - x.gap) / nullif(x.revenue, 0), 4),
         CASE WHEN x.np - x.ret_total - x.hold - x.gap < 0 THEN 'loss'
              WHEN x.revenue > 0 AND (x.np - x.ret_total - x.hold - x.gap) / x.revenue < 0.05 THEN 'thin'
              ELSE 'ok' END,
         jsonb_build_object('days', p_days, 'on_hand_now', x.on_hand, 'decision_cost', x.decision_cost,
           'returned_orders_share', round(x.ret_orders_share, 2), 'return_cost_per_order', x.ret_cost, 'holding_cost_month', x.h,
           'rule', 'profit after all = recorded net profit of completed sales − returned orders × return cost − stock × today''s cost × holding/month × months − units × (today''s cost − cost sold at); loss < 0, thin < 5% of revenue',
           'notes', jsonb_strip_nulls(jsonb_build_object(
             'return_cost', CASE WHEN x.ret_cost IS NULL THEN 'not entered: counted as 0' END,
             'holding_cost', CASE WHEN x.h IS NULL THEN 'not entered: counted as 0' END,
             'holding_stock', 'today''s stock stands in for the period''s average')))
  FROM calc x
  ORDER BY x.np - x.ret_total - x.hold - x.gap, x.sku
$function$;
COMMENT ON FUNCTION public.product_pnl(date, integer) IS 'profit per product after returns, discounts, holding and today''s cost (0110)';
REVOKE ALL ON FUNCTION public.product_pnl(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.product_pnl(date, integer) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.product_pnl(date, integer);
