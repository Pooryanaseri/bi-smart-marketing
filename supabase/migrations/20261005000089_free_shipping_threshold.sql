-- =============================================================================
-- 20261005000089_free_shipping_threshold
-- At what order value would free shipping raise net profit? Two effects pull
-- against each other:
--   cost: orders already above the threshold stop paying the shipping fee
--         they pay today (the store pays the courier either way);
--   gain: some orders just below it add goods to reach it, and the margin on
--         what they add is new profit (the fee they no longer pay is lost).
-- How many top up cannot be known before trying, so it is not assumed: for
-- each candidate threshold the function returns the share of near-threshold
-- orders that must top up for it to pay (break-even), the result if a
-- quarter or half of them did, and a verdict. More orders brought by free
-- shipping are not counted (the cautious side). Nothing is changed or sent:
-- the owner decides and can then measure.
-- - public.free_shipping_analysis(as_of, days): valid completed orders of
--   the window (GR-08); goods value = subtotal - discount; fee = the
--   invoice's shipping_cost; margin = net profit / goods value of the
--   window; candidates = the 50th..90th percentiles of goods value rounded
--   up to 50,000; near = within 20% below the threshold; per month.
-- Down: drops the function.
-- =============================================================================

-- +migrate Up
CREATE OR REPLACE FUNCTION public.free_shipping_analysis(p_as_of date, p_days integer DEFAULT 180)
 RETURNS TABLE(threshold numeric, orders integer, orders_above integer, fees_lost numeric, orders_near integer, avg_gap numeric,
               gain_if_all numeric, breakeven_share numeric, delta_at_25 numeric, delta_at_50 numeric, margin numeric,
               orders_paying_fee integer, verdict text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH o AS (
    SELECT i.subtotal - i.discount_amount AS v, i.shipping_cost AS fee, i.net_profit
    FROM public.v_valid_invoices i
    WHERE i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ),
  m AS (
    SELECT sum(net_profit) / nullif(sum(v), 0) AS margin, count(*) AS n, count(*) FILTER (WHERE fee > 0) AS paying
    FROM o
  ),
  t AS (
    SELECT DISTINCT ceil(x / 50000) * 50000 AS threshold
    FROM (SELECT unnest(percentile_disc(ARRAY[0.5, 0.6, 0.7, 0.8, 0.9]) WITHIN GROUP (ORDER BY o.v)) AS x FROM o) p
    WHERE x > 0
  ),
  calc AS (
    SELECT t.threshold, m.margin, m.n, m.paying,
           count(*) FILTER (WHERE o.v >= t.threshold) AS above,
           coalesce(sum(o.fee) FILTER (WHERE o.v >= t.threshold), 0) AS lost,
           count(*) FILTER (WHERE o.v >= 0.8 * t.threshold AND o.v < t.threshold) AS near,
           avg(t.threshold - o.v) FILTER (WHERE o.v >= 0.8 * t.threshold AND o.v < t.threshold) AS gap,
           -- every near order tops up to the threshold: the margin on what it adds, minus the fee it no longer pays
           coalesce(sum((t.threshold - o.v) * m.margin - o.fee) FILTER (WHERE o.v >= 0.8 * t.threshold AND o.v < t.threshold), 0) AS gain
    FROM t CROSS JOIN o CROSS JOIN m
    GROUP BY t.threshold, m.margin, m.n, m.paying
  )
  SELECT c.threshold, c.n::int, c.above::int, round(c.lost * 30 / p_days, 0), c.near::int, round(c.gap, 0),
         round(c.gain * 30 / p_days, 0),
         CASE WHEN c.gain > 0 THEN round(c.lost / c.gain, 4) END,
         round((0.25 * c.gain - c.lost) * 30 / p_days, 0), round((0.5 * c.gain - c.lost) * 30 / p_days, 0),
         round(c.margin, 4), c.paying::int,
         CASE WHEN c.paying = 0 THEN 'already_free'
              WHEN c.gain <= 0 OR c.lost > c.gain THEN 'never_pays'
              WHEN c.lost <= 0.25 * c.gain THEN 'plausible'
              ELSE 'needs_many_to_top_up' END
  FROM calc c
  ORDER BY c.threshold
$function$;
REVOKE ALL ON FUNCTION public.free_shipping_analysis(date, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.free_shipping_analysis(date, integer) TO authenticated, app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.free_shipping_analysis(date, integer);
