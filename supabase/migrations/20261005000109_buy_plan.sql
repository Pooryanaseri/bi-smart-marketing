-- =============================================================================
-- 20261005000109_buy_plan
-- What to buy this week, and when buying ahead pays: with prices rising faster
-- than the cost of holding stock, the units a store will sell next month are
-- cheaper bought now.
-- - public.buy_plan(as_of, cash, lead_days): per active product that is not
--   dead stock:
--   * weekly demand: the product's units forecast for the coming weeks (0034)
--     when there is one, else its sales velocity (0003);
--   * need: what brings the stock to the store's restock cover plus the
--     supplier lead time (default 7 days);
--   * buy ahead: 1 or 2 more months of demand, only when the store's own price
--     index (0097, average monthly change of the last 3 periods) rises faster
--     than the holding cost the owner entered (0080), the demand is not
--     falling and the product sells steadily (not low velocity). Saving per
--     month bought ahead = unit cost × ((1 + π)^k − 1 − h·k). Without a
--     holding cost entered, nothing is bought ahead (it is said why).
--   * with a cash limit: every need first (most urgent cover first), then the
--     buy-ahead lines with the best saving per toman, until the cash is used.
--   Evidence per line (GR-09). Nothing is ordered automatically.
-- Down: the function is dropped.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.buy_plan(p_as_of date, p_cash numeric DEFAULT NULL, p_lead_days integer DEFAULT 7)
 RETURNS TABLE (product_id uuid, sku text, product_name text, on_hand integer, weekly_demand numeric, demand_source text,
                cover_weeks numeric, need_qty integer, ahead_qty integer, ahead_months integer, unit_cost numeric,
                cash_needed numeric, expected_saving numeric, in_cash_limit boolean, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(s.restock_cover_days, 14) AS cover_days, s.holding_cost_pct_month / 100.0 AS h
    FROM (SELECT 1) one LEFT JOIN public.analytics_settings s ON true
  ), infl AS (
    SELECT avg(x.change) AS pi, count(x.change) AS n
    FROM app.price_index_rows(p_as_of, 4) x
    WHERE x.seller_id = (SELECT app.current_seller_id()) AND x.period BETWEEN 1 AND 3 AND x.change IS NOT NULL
  ), fc AS (
    SELECT f.scope_id AS product_id, avg(f.yhat) AS wk
    FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.week_start >= p_as_of
      AND f.as_of = (SELECT max(g.as_of) FROM public.sales_forecasts g WHERE g.scope = 'product' AND g.as_of <= p_as_of)
    GROUP BY f.scope_id
  ), base AS (
    SELECT i.product_id, i.sku, i.product_name, greatest(i.on_hand, 0) AS on_hand,
           coalesce(fc.wk, i.velocity * 7) AS d, CASE WHEN fc.wk IS NOT NULL THEN 'forecast' ELSE 'velocity' END AS src,
           i.trend, i.is_low_velocity, p.decision_cost AS cost
    FROM public.inventory_intelligence(p_as_of) i
    JOIN public.products p ON p.id = i.product_id AND p.is_active
    LEFT JOIN fc ON fc.product_id = i.product_id
    WHERE NOT i.is_dead_stock
  ), plan AS (
    SELECT b.*, c.cover_days, c.h, f.pi, f.n AS pi_periods,
           ceil(greatest(0, b.d * (c.cover_days + p_lead_days) / 7.0 - b.on_hand))::integer AS need,
           CASE WHEN c.h IS NULL OR f.pi IS NULL OR b.d <= 0 OR b.is_low_velocity OR b.trend = 'down' THEN 0
                WHEN f.pi - c.h > 0.015 THEN 2
                WHEN f.pi - c.h > 0.005 THEN 1 ELSE 0 END AS m
    FROM base b CROSS JOIN cfg c CROSS JOIN infl f
  ), lines AS (
    SELECT p.*, ceil(p.d * 4.345 * p.m)::integer AS ahead,
           -- one month's demand bought k months early saves cost × ((1 + π)^k − 1 − h·k)
           CASE WHEN p.m > 0 THEN round(p.d * 4.345 * p.cost * (SELECT sum(power(1 + p.pi, k) - 1 - p.h * k) FROM generate_series(1, p.m) k), 0) ELSE 0 END AS saving
    FROM plan p
  ), ranked AS (
    SELECT l.*, (l.need + l.ahead) * l.cost AS cash,
           sum(l.need * l.cost) OVER () AS need_cash_total,
           sum(l.need * l.cost) OVER (ORDER BY l.on_hand / nullif(l.d, 0) NULLS LAST, l.sku ROWS UNBOUNDED PRECEDING) AS need_cum,
           sum(l.ahead * l.cost) OVER (ORDER BY l.saving / nullif(l.ahead * l.cost, 0) DESC NULLS LAST, l.sku ROWS UNBOUNDED PRECEDING) AS ahead_cum
    FROM lines l WHERE l.need > 0 OR l.ahead > 0
  )
  SELECT r.product_id, r.sku, r.product_name, r.on_hand, round(r.d, 2), r.src,
         round(r.on_hand / nullif(r.d, 0), 1), r.need, r.ahead, r.m, r.cost, round(r.cash, 0), r.saving,
         p_cash IS NULL OR (r.need > 0 AND r.need_cum <= p_cash) OR (r.need = 0 AND r.need_cash_total + r.ahead_cum <= p_cash),
         CASE WHEN r.need > 0 AND r.ahead > 0 THEN 'need_and_ahead' WHEN r.need > 0 THEN 'need' ELSE 'buy_ahead' END,
         jsonb_build_object('demand', r.src, 'cover_days', r.cover_days, 'lead_days', p_lead_days,
           'monthly_price_rise', round(r.pi::numeric, 4), 'price_periods', r.pi_periods, 'holding_cost_month', r.h, 'trend', r.trend,
           'rule', 'need = demand × (cover + lead) − stock; ahead 1 month if price rise − holding > 0.5%/month, 2 if > 1.5%; not for falling or slow products',
           'no_ahead_reason', CASE WHEN r.h IS NULL THEN 'holding_cost_not_entered' WHEN r.pi IS NULL THEN 'no_price_index'
                                   WHEN r.trend = 'down' THEN 'demand_falling' WHEN r.is_low_velocity THEN 'slow_seller'
                                   WHEN r.m = 0 THEN 'prices_not_rising_faster_than_holding' END)
  FROM ranked r
  ORDER BY (r.need > 0) DESC, r.on_hand / nullif(r.d, 0) NULLS LAST, r.saving DESC, r.sku
$function$;
COMMENT ON FUNCTION public.buy_plan(date, numeric, integer) IS 'what to buy this week and when buying ahead pays (0109); nothing is ordered';
REVOKE ALL ON FUNCTION public.buy_plan(date, numeric, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.buy_plan(date, numeric, integer) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.buy_plan(date, numeric, integer);
