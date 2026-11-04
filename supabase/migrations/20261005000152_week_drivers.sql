-- =============================================================================
-- 20261005000152_week_drivers
-- «چرا این هفته؟»: the last 7 days against a usual week (the 12 weeks before
-- them), from valid completed invoices (GR-08): the figures the app splits
-- the change in net profit with (fewer or more invoices, smaller or bigger
-- invoices, a thinner or fatter margin; src/lib/whyweek.mjs), the buyers
-- (returning and new), and the products whose weekly net profit moved most.
-- - public.week_drivers(as_of): jsonb {week: {...}, usual: {...}, products:
--   {down: [...], up: [...]}}; usual = the 84 days before the week / 12
--   (GR-09: each figure with its window). Products by name only; no customers.
--   Owned by app_definer (the store's own rows by its definer policies, and
--   explicitly by seller) so the morning job (app_worker) can read it too.
-- Down: drops the function.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE OR REPLACE FUNCTION public.week_drivers(p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH s AS (SELECT app.require_seller() AS sid),
  inv AS (
    SELECT i.id, i.customer_id, i.total_amount, i.net_profit, i.purchased_at >= app.day_start(p_as_of - 6) AS this_week
      FROM public.v_valid_invoices i
     WHERE i.seller_id = (SELECT sid FROM s)
       AND i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - 90) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), seen AS (     -- buyers of the week who had bought before it
    SELECT DISTINCT i.customer_id FROM public.v_valid_invoices i
     WHERE i.seller_id = (SELECT sid FROM s) AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of - 6)
       AND i.customer_id IN (SELECT customer_id FROM inv WHERE this_week AND customer_id IS NOT NULL)
  ), fig AS (
    SELECT this_week, count(*)::numeric AS orders, coalesce(sum(total_amount), 0) AS revenue, coalesce(sum(net_profit), 0) AS net_profit,
           count(DISTINCT customer_id)::numeric AS buyers,
           count(DISTINCT customer_id) FILTER (WHERE customer_id IN (SELECT customer_id FROM seen))::numeric AS returning
      FROM inv GROUP BY this_week
  ), prod AS (
    SELECT p.name, sum(it.net_profit) FILTER (WHERE inv.this_week) AS wk, coalesce(sum(it.net_profit) FILTER (WHERE NOT inv.this_week), 0) / 12 AS usual
      FROM inv JOIN public.invoice_items it ON it.seller_id = (SELECT sid FROM s) AND it.invoice_id = inv.id
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     GROUP BY p.id, p.name
  ), moved AS (SELECT name, round(coalesce(wk, 0)) AS week, round(usual) AS usual, round(coalesce(wk, 0) - usual) AS change FROM prod)
  SELECT jsonb_build_object('as_of', p_as_of,
    'week', (SELECT jsonb_build_object('from', p_as_of - 6, 'orders', coalesce(f.orders, 0), 'revenue', round(coalesce(f.revenue, 0)), 'net_profit', round(coalesce(f.net_profit, 0)),
               'buyers', coalesce(f.buyers, 0), 'returning', coalesce(f.returning, 0), 'new', coalesce(f.buyers - f.returning, 0))
               FROM (SELECT 1) x LEFT JOIN fig f ON f.this_week),
    'usual', (SELECT jsonb_build_object('from', p_as_of - 90, 'to', p_as_of - 7, 'orders', round(coalesce(f.orders, 0) / 12, 2), 'revenue', round(coalesce(f.revenue, 0) / 12),
               'net_profit', round(coalesce(f.net_profit, 0) / 12), 'buyers', round(coalesce(f.buyers, 0) / 12, 2))
               FROM (SELECT 1) x LEFT JOIN fig f ON NOT f.this_week),
    'products', jsonb_build_object(
      'down', coalesce((SELECT jsonb_agg(m ORDER BY m.change) FROM (SELECT * FROM moved WHERE change < 0 ORDER BY change LIMIT 3) m), '[]'),
      'up', coalesce((SELECT jsonb_agg(m ORDER BY m.change DESC) FROM (SELECT * FROM moved WHERE change > 0 ORDER BY change DESC LIMIT 3) m), '[]')),
    'rule', 'valid completed invoices; week = the 7 days to as_of; usual = the 84 days before the week / 12; returning = bought before the week')
$function$;
ALTER FUNCTION public.week_drivers(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.week_drivers(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.week_drivers(date) TO authenticated, app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.week_drivers(date);
