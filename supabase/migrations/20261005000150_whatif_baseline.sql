-- =============================================================================
-- 20261005000150_whatif_baseline
-- «اگر…»: the store's last 90 days as one month, the ground under the
-- what-if calculator on the goal page (the arithmetic is in the app,
-- src/lib/whatif.mjs). Valid completed invoices only (GR-08).
-- - public.whatif_baseline(as_of): per 30 days over the last 90: revenue, net
--   profit, orders, the store's net margin; buyers known by name, new buyers
--   (first valid purchase in the window) and the median net profit of a first
--   order (with 5+ new buyers; otherwise none, and the app uses profit per order);
--   returning buyers and their net profit; discounts given by hand (invoice +
--   lines). Each with the window it came from (GR-09).
-- Down: drops the function.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.whatif_baseline(p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH inv AS (
    SELECT i.id, i.customer_id, i.total_amount, i.net_profit, i.discount_amount, i.purchased_at
      FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), first AS (     -- each buyer's first valid purchase ever, when it falls in the window
    SELECT DISTINCT ON (i.customer_id) i.customer_id, i.id, i.purchased_at
      FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.customer_id IN (SELECT customer_id FROM inv WHERE customer_id IS NOT NULL)
     ORDER BY i.customer_id, i.purchased_at, i.id
  ), newb AS (SELECT f.* FROM first f WHERE f.purchased_at >= app.day_start(p_as_of - 89)),
  lines AS (SELECT it.invoice_id, sum(it.discount_amount) AS d FROM public.invoice_items it WHERE it.invoice_id IN (SELECT id FROM inv) GROUP BY 1)
  SELECT jsonb_build_object('as_of', p_as_of, 'days', 90,
    'revenue', round(coalesce(sum(inv.total_amount), 0) / 3), 'net_profit', round(coalesce(sum(inv.net_profit), 0) / 3),
    'orders', round(count(*)::numeric / 3, 1),
    'margin', round(sum(inv.net_profit) / nullif(sum(inv.total_amount), 0), 4),
    'buyers', round(count(DISTINCT inv.customer_id)::numeric / 3, 1),
    'new_buyers', round((SELECT count(*) FROM newb)::numeric / 3, 1),
    'first_order_profit', (SELECT CASE WHEN count(*) >= 5 THEN round(percentile_cont(0.5) WITHIN GROUP (ORDER BY i2.net_profit)::numeric) END
                             FROM newb JOIN inv i2 ON i2.id = newb.id),
    'returning_profit', round(coalesce(sum(inv.net_profit) FILTER (WHERE inv.customer_id IS NOT NULL AND inv.customer_id NOT IN (SELECT customer_id FROM newb)), 0) / 3),
    'hand_discount', round(coalesce(sum(inv.discount_amount + coalesce(lines.d, 0)), 0) / 3),
    'rule', 'valid completed invoices of the last 90 days, divided by 3; new buyer = first valid purchase ever inside the window; first-order profit = median, 5+ new buyers')
    FROM inv LEFT JOIN lines ON lines.invoice_id = inv.id
$function$;
REVOKE ALL ON FUNCTION public.whatif_baseline(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.whatif_baseline(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.whatif_baseline(date);
