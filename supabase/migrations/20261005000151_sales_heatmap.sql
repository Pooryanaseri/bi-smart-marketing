-- =============================================================================
-- 20261005000151_sales_heatmap
-- «ساعت‌های شلوغ»: when the store sells — net profit, invoices and revenue per
-- day of the week and hour (Tehran time), from valid completed invoices
-- (GR-08) of the last 30–365 days (default 90). For staffing the counter,
-- restocking in quiet hours and when to be on Instagram; nothing is changed.
-- - public.sales_heatmap(as_of, days): jsonb {weeks, cells: [{day, hour,
--   invoices, revenue, net_profit}]}, day 0 = Saturday … 6 = Friday; only the
--   cells with a sale; per-week averages are the cell divided by weeks (GR-09).
-- Down: drops the function.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.sales_heatmap(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH w AS (SELECT least(greatest(coalesce(p_days, 90), 30), 365) AS days),
  inv AS (
    SELECT (extract(dow FROM i.purchased_at AT TIME ZONE app.business_tz())::integer + 1) % 7 AS day,
           extract(hour FROM i.purchased_at AT TIME ZONE app.business_tz())::integer AS hour,
           i.total_amount, i.net_profit
      FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - (SELECT days FROM w) + 1)
       AND i.purchased_at < app.day_start(p_as_of + 1)
  )
  SELECT jsonb_build_object('as_of', p_as_of, 'days', (SELECT days FROM w), 'weeks', round((SELECT days FROM w) / 7.0, 1),
           'cells', coalesce((SELECT jsonb_agg(jsonb_build_object('day', day, 'hour', hour, 'invoices', n, 'revenue', round(rev), 'net_profit', round(np)) ORDER BY day, hour)
                                FROM (SELECT day, hour, count(*) AS n, sum(total_amount) AS rev, sum(net_profit) AS np FROM inv GROUP BY day, hour) c), '[]'),
           'rule', 'valid completed invoices by Tehran day of week (0 = Saturday) and hour; per week = cell / weeks')
$function$;
REVOKE ALL ON FUNCTION public.sales_heatmap(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sales_heatmap(date, integer) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.sales_heatmap(date, integer);
