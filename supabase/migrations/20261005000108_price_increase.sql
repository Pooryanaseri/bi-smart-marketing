-- =============================================================================
-- 20261005000108_price_increase
-- With inflation, pricing is the strongest profit lever, but the app only
-- ever asked "how much discount pays". It never asked "can this price go up".
-- - public.price_increase_suggestions(as_of): for each active product sold in
--   the last 365 days, steps of +5%, +10% and +15% (rounded to 1,000 toman).
--   Expected weekly units after the rise come from the product's own measured
--   response to price (the discount-response model of 0080, used in reverse),
--   else its category's. The proposed step is the one with the largest
--   expected weekly net profit gain above zero at the central estimate, at
--   today's decision cost (0098); the gain at the most price-sensitive end of
--   the 95% range is shown beside it (the risk). Where discounts showed no
--   measurable effect on sales the step is a +5% test only (no proof a rise
--   costs nothing); the measured result of the change (below) then says
--   whether it paid and the next step can follow. Never above the median
--   price of competitors the store tracks. A product sold below today's
--   purchase cost is always listed, with the price that covers it. A product
--   without any measured response gets no number, only "test +5%".
--   Evidence per product (GR-09). Nothing is repriced: the owner decides.
-- - products_audit_price: every sale price change is audited (who, when,
--   before, after), which is also what the measurement below reads.
-- - public.price_change_results(as_of): for each price change at least 28
--   days old, units per day and net profit per day in the 28 days before and
--   after, against the same change for the store's other products (a
--   difference in differences: the season and the store's trend are taken
--   out). Valid invoices only (GR-08). Owner only (it reads the audit log).
-- Down: the functions and the audit trigger are dropped (audit rows stay).
-- =============================================================================

-- +migrate Up

CREATE TRIGGER products_audit_price AFTER UPDATE OF sale_price ON public.products
  FOR EACH ROW WHEN (OLD.sale_price IS DISTINCT FROM NEW.sale_price)
  EXECUTE FUNCTION app.audit_row('product', 'seller_id', 'sale_price');

CREATE OR REPLACE FUNCTION public.price_increase_suggestions(p_as_of date)
 RETURNS TABLE (product_id uuid, sku text, product_name text, price numeric, cost numeric, weekly_units numeric,
                source text, competitor_median numeric, proposed_price numeric, step_pct numeric,
                delta_np_per_week numeric, worst_case_np_per_week numeric, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (
    SELECT * FROM public.product_discount_response(p_as_of, 365)
  ), comp AS (
    SELECT t.product_id, percentile_cont(0.5) WITHIN GROUP (ORDER BY t.current_price) AS med, count(*) AS n
    FROM public.competitor_tracking t
    WHERE t.status = 'active' AND t.current_price > 0 AND t.checked_at >= app.day_start(p_as_of) - interval '30 days'
    GROUP BY t.product_id
  ), base AS (
    SELECT r.product_id, r.sku, r.product_name, p.sale_price AS price, p.decision_cost AS cost, r.source,
           -- ln(1 + weekly units) at today's price, and the most price-sensitive slope (per 1% of price)
           ln(1 + r.base_weekly_units) AS y0, r.base_weekly_units AS units, greatest(r.slope, 0) AS b, greatest(r.slope_hi, 0) AS b_hi,
           c.med, c.n AS comp_n
    FROM r JOIN public.products p ON p.id = r.product_id
    LEFT JOIN comp c ON c.product_id = r.product_id
    WHERE p.is_active AND p.sale_price > 0
  ), steps AS (
    SELECT b.product_id, s.pct, round(b.price * (1 + s.pct / 100.0), -3) AS new_price,
           greatest(0, exp(b.y0 - b.b * s.pct) - 1) AS new_units, greatest(0, exp(b.y0 - b.b_hi * s.pct) - 1) AS worst_units
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15)) s(pct)
    -- no measured sensitivity (discounts added no sales) is not proof a rise costs nothing: a +5% test first
    WHERE b.source <> 'none' AND (s.pct = 5 OR b.b > 0)
  ), scored AS (
    SELECT st.*, st.new_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS dnp,
           st.worst_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS worst
    FROM steps st JOIN base b USING (product_id)
    WHERE b.med IS NULL OR st.new_price <= b.med
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, pct, new_price, new_units, dnp, worst FROM scored WHERE dnp > 0 ORDER BY product_id, dnp DESC, pct
  )
  SELECT b.product_id, b.sku, b.product_name, b.price, b.cost, round(b.units, 2), b.source, round(b.med::numeric, 0),
         CASE WHEN b.price <= b.cost THEN greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) ELSE bs.new_price END,
         CASE WHEN b.price <= b.cost THEN round((greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) / b.price - 1) * 100, 1) ELSE bs.pct END,
         round(bs.dnp::numeric, 0), round(bs.worst::numeric, 0),
         CASE WHEN b.price <= b.cost THEN 'below_cost' WHEN bs.pct IS NOT NULL THEN 'raise_pays' WHEN b.source = 'none' THEN 'test_small_step' ELSE 'keep' END,
         jsonb_build_object(
           'model', 'weekly units after a rise of r% = exp(ln(1 + units now) - b·r) - 1, b = the measured discount response (0 if discounts did not add sales); worst case with its 95% upper bound',
           'source', b.source, 'slope_used', round(b.b::numeric, 5), 'slope_worst', round(b.b_hi::numeric, 5), 'competitors', b.comp_n,
           'rule', 'the step (+5/+10/+15%, rounded to 1,000 toman) with the largest weekly net profit gain above zero at today''s cost; +5% only without a measured positive response; never above the competitors'' median; below cost: at least cost + 5%',
           'steps', coalesce((SELECT jsonb_agg(jsonb_build_object('pct', s.pct, 'price', s.new_price, 'weekly_units', round(s.new_units::numeric, 2),
                                    'delta_np_per_week', round(s.dnp::numeric, 0), 'worst_case_np_per_week', round(s.worst::numeric, 0)) ORDER BY s.pct) FROM scored s WHERE s.product_id = b.product_id), '[]'))
  FROM base b LEFT JOIN best bs ON bs.product_id = b.product_id
  WHERE b.price <= b.cost OR bs.pct IS NOT NULL OR (b.source = 'none' AND b.units >= 1)
  ORDER BY (b.price <= b.cost) DESC, bs.dnp DESC NULLS LAST, b.sku
$function$;
COMMENT ON FUNCTION public.price_increase_suggestions(date) IS 'price rises that pay by the measured response to price (0108); nothing is repriced';
REVOKE ALL ON FUNCTION public.price_increase_suggestions(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.price_increase_suggestions(date) TO authenticated;

-- what each price change did: 28 days before and after, against the store's other products
CREATE OR REPLACE FUNCTION public.price_change_results(p_as_of date)
 RETURNS TABLE (product_id uuid, sku text, product_name text, changed_at timestamptz, old_price numeric, new_price numeric,
                units_per_day_before numeric, units_per_day_after numeric, others_ratio numeric, units_effect_pct numeric,
                profit_per_day_before numeric, profit_per_day_after numeric, profit_effect_per_day numeric, verdict text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH ch AS (
    SELECT a.entity_id AS pid, a.created_at AS at, (a.before ->> 'sale_price')::numeric AS old_p, (a.after ->> 'sale_price')::numeric AS new_p
    FROM public.audit_log a
    WHERE a.entity = 'product' AND a.action = 'product.updated' AND a.after ? 'sale_price'
      AND (a.before ->> 'sale_price') IS DISTINCT FROM (a.after ->> 'sale_price')
      AND a.created_at <= app.day_start(p_as_of) - interval '28 days' AND a.created_at > app.day_start(p_as_of) - interval '400 days'
  ), sales AS (
    SELECT ch.pid, ch.at,
           sum(it.quantity) FILTER (WHERE it.product_id = ch.pid AND i.purchased_at < ch.at) AS u_b,
           sum(it.quantity) FILTER (WHERE it.product_id = ch.pid AND i.purchased_at >= ch.at) AS u_a,
           sum(it.quantity) FILTER (WHERE it.product_id <> ch.pid AND i.purchased_at < ch.at) AS o_b,
           sum(it.quantity) FILTER (WHERE it.product_id <> ch.pid AND i.purchased_at >= ch.at) AS o_a,
           sum(it.net_profit) FILTER (WHERE it.product_id = ch.pid AND i.purchased_at < ch.at) AS p_b,
           sum(it.net_profit) FILTER (WHERE it.product_id = ch.pid AND i.purchased_at >= ch.at) AS p_a
    FROM ch
    JOIN public.v_valid_invoices i ON i.status = 'completed' AND i.purchased_at >= ch.at - interval '28 days' AND i.purchased_at < ch.at + interval '28 days'
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    GROUP BY ch.pid, ch.at
  )
  SELECT ch.pid, p.sku, p.name, ch.at, ch.old_p, ch.new_p,
         round(coalesce(s.u_b, 0) / 28.0, 2), round(coalesce(s.u_a, 0) / 28.0, 2),
         round(s.o_a::numeric / nullif(s.o_b, 0), 3),
         -- the product's change in units beyond what the other products did (difference in differences, as a ratio)
         round(((coalesce(s.u_a, 0) / nullif(s.u_b, 0)::numeric) / nullif(s.o_a::numeric / nullif(s.o_b, 0), 0) - 1) * 100, 1),
         round(coalesce(s.p_b, 0) / 28.0, 0), round(coalesce(s.p_a, 0) / 28.0, 0),
         round((coalesce(s.p_a, 0) - coalesce(s.p_b, 0) * coalesce(s.o_a::numeric / nullif(s.o_b, 0), 1)) / 28.0, 0),
         CASE WHEN coalesce(s.u_b, 0) < 5 THEN 'too_few_sales'
              WHEN coalesce(s.p_a, 0) - coalesce(s.p_b, 0) * coalesce(s.o_a::numeric / nullif(s.o_b, 0), 1) > 0 THEN 'more_profit'
              ELSE 'less_profit' END
  FROM ch JOIN public.products p ON p.id = ch.pid
  LEFT JOIN sales s ON s.pid = ch.pid AND s.at = ch.at
  ORDER BY ch.at DESC
$function$;
COMMENT ON FUNCTION public.price_change_results(date) IS 'what each audited price change did, against the other products (0108)';
REVOKE ALL ON FUNCTION public.price_change_results(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.price_change_results(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.price_change_results(date);
DROP FUNCTION IF EXISTS public.price_increase_suggestions(date);
DROP TRIGGER IF EXISTS products_audit_price ON public.products;
