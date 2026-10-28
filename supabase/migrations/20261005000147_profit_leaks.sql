-- =============================================================================
-- 20261005000147_profit_leaks
-- «نشتی سود»: money the store loses quietly, found in its own records — each
-- with the amount a month, how it is computed, examples, and where to fix it
-- (GR-09). Valid invoices only (GR-08); 30 days to the analysis date. Owner
-- only. Nothing is changed automatically.
-- - stale_prices: the purchase price went up (replacement cost, 0098) but the
--   sale price did not: (replacement cost − cost on the books) × units sold in
--   30 days; products already sold below the new cost are marked.
-- - loss_lines: invoice lines sold at a loss (net profit < 0) in 30 days.
-- - manual_discounts: a member whose hand-given discounts (invoice + lines)
--   are more than twice the store's share and above 3% of their gross sales:
--   the part above the store's share (team_scoreboard, 0146).
-- - credit: customers' unpaid balances older than 30 days and what the wait
--   already cost (credit_cost, the store's monthly rate).
-- Down: drops the function.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.profit_leaks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date := p_as_of - 29; v_stale jsonb; v_loss jsonb; v_disc jsonb; v_credit jsonb;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه نشتی سود را می‌بیند.' USING ERRCODE = '42501'; END IF;

  WITH sold AS (
    SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
     WHERE i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
     GROUP BY 1
  ), s AS (
    SELECT l.product_name, l.sku, l.sale_price, l.cost_price, l.replacement_cost, l.below_cost, l.price_to_keep_margin, sold.units,
           round((l.replacement_cost - l.cost_price) * sold.units) AS amount
      FROM public.lagging_prices() l JOIN sold ON sold.product_id = l.product_id
     WHERE l.replacement_cost > l.cost_price AND sold.units > 0
  )
  SELECT jsonb_build_object('key', 'stale_prices', 'amount', coalesce(sum(amount), 0), 'count', count(*),
           'below_cost', count(*) FILTER (WHERE below_cost),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product_name, 'sku', x.sku, 'price', x.sale_price,
              'new_cost', x.replacement_cost, 'price_to_keep_margin', x.price_to_keep_margin, 'units', x.units, 'amount', x.amount, 'below_cost', x.below_cost)
              ORDER BY x.amount DESC) FROM (SELECT * FROM s ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', '(purchase price now − cost on the books) × units sold in 30 days', 'link', '/pricing#lag-h')
    INTO v_stale FROM s;

  WITH l AS (
    SELECT p.name AS product, it.net_profit, it.quantity FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     WHERE it.net_profit < 0 AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), byp AS (SELECT product, sum(-net_profit) AS amount, sum(quantity) AS units, count(*) AS lines FROM l GROUP BY 1)
  SELECT jsonb_build_object('key', 'loss_lines', 'amount', coalesce(round(sum(amount)), 0), 'count', coalesce(sum(lines), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product, 'units', x.units, 'amount', round(x.amount)) ORDER BY x.amount DESC)
             FROM (SELECT * FROM byp ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', 'lines of valid invoices with net profit below zero, 30 days', 'link', '/products')
    INTO v_loss FROM byp;

  WITH b AS (SELECT * FROM public.team_scoreboard(v_from, p_as_of) WHERE user_id IS NOT NULL),
  st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b),
  hi AS (
    SELECT b.*, st.share AS store_share, round((b.discount_share - st.share) * (b.revenue + b.manual_discount)) AS excess
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03
  )
  SELECT jsonb_build_object('key', 'manual_discounts', 'amount', coalesce(sum(excess), 0), 'count', count(*),
           'store_share', (SELECT round(share, 4) FROM st),
           'examples', coalesce(jsonb_agg(jsonb_build_object('member', coalesce(display_name, CASE WHEN role = 'owner' THEN 'مالک' ELSE 'کارمند' END),
              'discount', manual_discount, 'share', discount_share, 'excess', excess) ORDER BY excess DESC), '[]'),
           'rule', 'members whose hand-given discounts are over twice the store''s share and over 3% of their gross: the part above the store''s share',
           'link', '/goal#team-h')
    INTO v_disc FROM hi;

  WITH c AS (SELECT * FROM public.credit_cost(p_as_of, NULL) WHERE receivable > 0 AND receivable_age_days > 30)
  SELECT jsonb_build_object('key', 'credit', 'amount', coalesce(round(sum(receivable_value_lost)), 0), 'count', count(*),
           'cash', coalesce(round(sum(receivable)), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('customer', x.customer_name, 'receivable', round(x.receivable), 'days', round(x.receivable_age_days)) ORDER BY x.receivable DESC)
             FROM (SELECT * FROM c ORDER BY receivable DESC LIMIT 3) x), '[]'),
           'rule', 'unpaid customer balances older than 30 days; amount = what the wait already cost at the store''s monthly rate',
           'link', '/accounting?tab=reports')
    INTO v_credit FROM c;

  RETURN jsonb_build_object('as_of', p_as_of, 'from', v_from,
    'leaks', jsonb_build_array(v_stale, v_loss, v_disc, v_credit),
    'total', (v_stale ->> 'amount')::numeric + (v_loss ->> 'amount')::numeric + (v_disc ->> 'amount')::numeric + (v_credit ->> 'amount')::numeric);
END
$function$;
REVOKE ALL ON FUNCTION public.profit_leaks(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.profit_leaks(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.profit_leaks(date);
