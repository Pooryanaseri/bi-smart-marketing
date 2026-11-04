-- =============================================================================
-- 20261005000149_wholesale_tiers
-- «قیمت عمده»: fixed volume price tiers for wholesale buyers instead of a
-- discount haggled at the counter — and none of them under the store's floor
-- margin (GR-06: a tier is a price for more units, never a loss).
-- - wholesale_settings: per store, the floor margin over the decision cost
--   (0098: greatest(average, replacement cost)) and 1–5 tiers
--   [{min_units, discount_pct}], units and discounts both rising. Owner only,
--   through public.set_wholesale_settings(margin, tiers); audited.
-- - app.wholesale_unit_price(sale, cost, pct, margin): the sale price less the
--   tier's discount, rounded to 1,000 toman for prices of 20,000 and up, but
--   never under cost × (1 + margin) and never over the sale price.
-- - public.wholesale_price_list(): every active product sold above its cost,
--   per tier: price, profit per unit, margin, and whether the floor held the
--   price up (GR-09).
-- - public.wholesale_quote(lines): a pro-forma for [{product_id, qty}]: the
--   tier is chosen by the order's total units; each line's tier price, retail
--   price and profit; totals; and how many more units reach the next tier (a
--   real rule of the store, not an invented deadline: GR-05). Nothing is
--   recorded; the sale itself is entered as usual.
-- - public.wholesale_evidence(as_of): the store's wholesale buyers (0142) in
--   180 days: buyers, orders, median units per order, revenue, net profit and
--   the share given away as hand discounts — why fixed tiers are worth having.
-- Down: drops the functions and the table (the tiers are a setting).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.wholesale_settings (
  seller_id      uuid PRIMARY KEY REFERENCES public.sellers (id),
  min_margin_pct numeric(6, 2) NOT NULL DEFAULT 15 CONSTRAINT wholesale_settings_margin_check CHECK (min_margin_pct BETWEEN 0 AND 300),
  tiers          jsonb NOT NULL CONSTRAINT wholesale_settings_tiers_check CHECK (jsonb_typeof(tiers) = 'array' AND jsonb_array_length(tiers) BETWEEN 1 AND 5),
  updated_at     timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.wholesale_settings IS 'volume price tiers for wholesale buyers and their floor margin (0149)';
ALTER TABLE public.wholesale_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY wholesale_settings_tenant_select ON public.wholesale_settings FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY wholesale_settings_definer_tenant ON public.wholesale_settings FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.wholesale_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.wholesale_settings TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.wholesale_settings TO app_definer;
CREATE TRIGGER wholesale_settings_enforce_seller_id BEFORE INSERT OR UPDATE ON public.wholesale_settings
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER wholesale_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.wholesale_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('wholesale_settings', 'seller_id', 'min_margin_pct,tiers');

CREATE OR REPLACE FUNCTION public.set_wholesale_settings(p_min_margin numeric, p_tiers jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_clean jsonb;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه قیمت عمده را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_min_margin IS NULL OR p_min_margin < 0 OR p_min_margin > 300 THEN RAISE EXCEPTION 'حداقل حاشیه سود باید بین ۰ و ۳۰۰ درصد باشد.' USING ERRCODE = '22023'; END IF;
  IF jsonb_typeof(coalesce(p_tiers, 'null')) <> 'array' OR jsonb_array_length(p_tiers) NOT BETWEEN 1 AND 5 THEN
    RAISE EXCEPTION 'بین ۱ تا ۵ پله تعیین کنید.' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_tiers) t
              WHERE jsonb_typeof(t -> 'min_units') <> 'number' OR jsonb_typeof(t -> 'discount_pct') <> 'number'
                 OR (t ->> 'min_units')::numeric <> trunc((t ->> 'min_units')::numeric) OR (t ->> 'min_units')::numeric NOT BETWEEN 2 AND 100000
                 OR (t ->> 'discount_pct')::numeric NOT BETWEEN 0.5 AND 50) THEN
    RAISE EXCEPTION 'هر پله: از ۲ عدد به بالا و تخفیف بین ۰٫۵ تا ۵۰ درصد.' USING ERRCODE = '22023';
  END IF;
  SELECT jsonb_agg(jsonb_build_object('min_units', (t ->> 'min_units')::integer, 'discount_pct', round((t ->> 'discount_pct')::numeric, 2))
                   ORDER BY (t ->> 'min_units')::integer)
    INTO v_clean FROM jsonb_array_elements(p_tiers) t;
  -- more units, more discount: each tier strictly above the one before
  IF EXISTS (SELECT 1 FROM (SELECT (e ->> 'min_units')::integer AS u, (e ->> 'discount_pct')::numeric AS d,
                                   lag((e ->> 'min_units')::integer) OVER (ORDER BY o) AS pu, lag((e ->> 'discount_pct')::numeric) OVER (ORDER BY o) AS pd
                              FROM jsonb_array_elements(v_clean) WITH ORDINALITY x(e, o)) z
              WHERE pu IS NOT NULL AND (u <= pu OR d <= pd)) THEN
    RAISE EXCEPTION 'هر پله باید تعداد و تخفیف بیشتری از پله قبل داشته باشد.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.wholesale_settings (seller_id, min_margin_pct, tiers) VALUES (v_seller, round(p_min_margin, 2), v_clean)
  ON CONFLICT (seller_id) DO UPDATE SET min_margin_pct = EXCLUDED.min_margin_pct, tiers = EXCLUDED.tiers, updated_at = now();
END
$function$;
ALTER FUNCTION public.set_wholesale_settings(numeric, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_wholesale_settings(numeric, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_wholesale_settings(numeric, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION app.wholesale_unit_price(p_sale numeric, p_cost numeric, p_pct numeric, p_margin numeric)
 RETURNS numeric
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT least(p_sale, greatest(
           CASE WHEN p_sale >= 20000 THEN round(p_sale * (1 - p_pct / 100) / 1000) * 1000 ELSE round(p_sale * (1 - p_pct / 100)) END,
           CASE WHEN p_sale >= 20000 THEN ceil(p_cost * (1 + p_margin / 100) / 1000) * 1000 ELSE ceil(p_cost * (1 + p_margin / 100)) END))
$function$;

CREATE OR REPLACE FUNCTION public.wholesale_price_list()
 RETURNS TABLE(product_id uuid, name text, sku text, sale_price numeric, cost numeric, tier integer, min_units integer, discount_pct numeric,
               price numeric, unit_profit numeric, margin_pct numeric, floored boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (SELECT w.min_margin_pct, w.tiers FROM public.wholesale_settings w WHERE w.seller_id = app.current_seller_id()),
  t AS (SELECT o::integer AS tier, (e ->> 'min_units')::integer AS min_units, (e ->> 'discount_pct')::numeric AS pct, s.min_margin_pct
          FROM s, jsonb_array_elements(s.tiers) WITH ORDINALITY x(e, o)),
  p AS (
    SELECT p.id, p.name, p.sku, p.sale_price, p.decision_cost AS cost, t.tier, t.min_units, t.pct,
           app.wholesale_unit_price(p.sale_price, p.decision_cost, t.pct, t.min_margin_pct) AS price,
           CASE WHEN p.sale_price >= 20000 THEN round(p.sale_price * (1 - t.pct / 100) / 1000) * 1000 ELSE round(p.sale_price * (1 - t.pct / 100)) END AS asked
      FROM public.products p CROSS JOIN t
     WHERE p.is_active AND p.sale_price > p.decision_cost
  )
  SELECT p.id, p.name, p.sku, p.sale_price, p.cost, p.tier, p.min_units, p.pct, p.price, p.price - p.cost,
         round((p.price - p.cost) / nullif(p.cost, 0) * 100, 1), p.price > p.asked
    FROM p
   ORDER BY p.name, p.sku, p.tier
$function$;
REVOKE ALL ON FUNCTION public.wholesale_price_list() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.wholesale_price_list() TO authenticated;

-- p_lines: [{product_id, qty}, ...]
CREATE OR REPLACE FUNCTION public.wholesale_quote(p_lines jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE s public.wholesale_settings%ROWTYPE; v_units integer; v_tier jsonb; v_next jsonb; v_out jsonb; v_tier_no integer;
BEGIN
  SELECT * INTO s FROM public.wholesale_settings w WHERE w.seller_id = app.current_seller_id();
  IF NOT FOUND THEN RAISE EXCEPTION 'هنوز پله‌های قیمت عمده تعیین نشده است.' USING ERRCODE = 'P0002'; END IF;
  IF jsonb_typeof(coalesce(p_lines, 'null')) <> 'array' OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 50 THEN
    RAISE EXCEPTION 'بین ۱ تا ۵۰ قلم کالا وارد کنید.' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l
              WHERE jsonb_typeof(l -> 'qty') <> 'number' OR (l ->> 'qty')::numeric <> trunc((l ->> 'qty')::numeric)
                 OR (l ->> 'qty')::numeric NOT BETWEEN 1 AND 100000
                 OR (l ->> 'product_id') !~ '^[0-9a-fA-F-]{36}$') THEN
    RAISE EXCEPTION 'تعداد هر قلم باید عدد صحیح مثبت باشد.' USING ERRCODE = '22023';
  END IF;

  SELECT sum((l ->> 'qty')::integer) INTO v_units FROM jsonb_array_elements(p_lines) l;
  SELECT e, o::integer INTO v_tier, v_tier_no FROM jsonb_array_elements(s.tiers) WITH ORDINALITY x(e, o)
   WHERE (e ->> 'min_units')::integer <= v_units ORDER BY o DESC LIMIT 1;
  SELECT e INTO v_next FROM jsonb_array_elements(s.tiers) WITH ORDINALITY x(e, o)
   WHERE (e ->> 'min_units')::integer > v_units ORDER BY o LIMIT 1;

  WITH l AS (
    SELECT (l ->> 'product_id')::uuid AS product_id, sum((l ->> 'qty')::integer) AS qty, min(o) AS o
      FROM jsonb_array_elements(p_lines) WITH ORDINALITY x(l, o) GROUP BY 1
  ), q AS (
    SELECT l.o, p.id, p.name, p.sku, l.qty, p.sale_price, p.decision_cost AS cost,
           CASE WHEN v_tier IS NULL THEN p.sale_price
                ELSE app.wholesale_unit_price(p.sale_price, p.decision_cost, (v_tier ->> 'discount_pct')::numeric, s.min_margin_pct) END AS price,
           app.wholesale_unit_price(p.sale_price, 0, coalesce((v_tier ->> 'discount_pct')::numeric, 0), 0) AS asked
      FROM l JOIN public.products p ON p.id = l.product_id AND p.is_active
  )
  SELECT jsonb_build_object(
           'units', v_units, 'tier', v_tier_no, 'min_units', (v_tier ->> 'min_units')::integer, 'discount_pct', (v_tier ->> 'discount_pct')::numeric,
           'min_margin_pct', s.min_margin_pct,
           'next', CASE WHEN v_next IS NOT NULL THEN jsonb_build_object('min_units', (v_next ->> 'min_units')::integer,
                          'discount_pct', (v_next ->> 'discount_pct')::numeric, 'more_units', (v_next ->> 'min_units')::integer - v_units) END,
           'lines', coalesce(jsonb_agg(jsonb_build_object('product_id', q.id, 'name', q.name, 'sku', q.sku, 'qty', q.qty,
                      'retail', q.sale_price, 'price', q.price, 'amount', q.price * q.qty, 'profit', (q.price - q.cost) * q.qty,
                      'floored', q.price > q.asked,
                      'below_cost', q.price <= q.cost) ORDER BY q.o), '[]'),
           'retail_total', coalesce(sum(q.sale_price * q.qty), 0), 'total', coalesce(sum(q.price * q.qty), 0),
           'profit', coalesce(sum((q.price - q.cost) * q.qty), 0), 'missing', jsonb_array_length(p_lines) - count(*))
    INTO v_out FROM q;
  RETURN v_out;
END
$function$;
REVOKE ALL ON FUNCTION public.wholesale_quote(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.wholesale_quote(jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.wholesale_evidence(p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH w AS (SELECT ms.customer_id FROM public.customer_market_segments ms WHERE ms.market_segment = 'wholesaler'),
  inv AS (
    SELECT i.id, i.customer_id, i.total_amount, i.net_profit, i.discount_amount,
           (SELECT sum(it.quantity) FROM public.invoice_items it WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id) AS units,
           (SELECT sum(it.discount_amount) FROM public.invoice_items it WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id) AS line_discount
      FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.customer_id IN (SELECT customer_id FROM w)
       AND i.purchased_at >= app.day_start(p_as_of - 179) AND i.purchased_at < app.day_start(p_as_of + 1)
  )
  SELECT jsonb_build_object('as_of', p_as_of, 'days', 180,
           'wholesalers', (SELECT count(*) FROM w), 'buyers', count(DISTINCT customer_id), 'orders', count(*),
           'median_units', percentile_cont(0.5) WITHIN GROUP (ORDER BY units),
           'revenue', coalesce(round(sum(total_amount)), 0), 'net_profit', coalesce(round(sum(net_profit)), 0),
           'hand_discount', coalesce(round(sum(discount_amount + coalesce(line_discount, 0))), 0),
           'hand_discount_share', round(sum(discount_amount + coalesce(line_discount, 0)) / nullif(sum(total_amount + discount_amount + coalesce(line_discount, 0)), 0), 4),
           'rule', 'customers classified wholesaler (0142); their valid completed invoices in 180 days; hand discount = invoice + line discounts')
    FROM inv
$function$;
REVOKE ALL ON FUNCTION public.wholesale_evidence(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.wholesale_evidence(date) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.wholesale_evidence(date);
DROP FUNCTION IF EXISTS public.wholesale_quote(jsonb);
DROP FUNCTION IF EXISTS public.wholesale_price_list();
DROP FUNCTION IF EXISTS app.wholesale_unit_price(numeric, numeric, numeric, numeric);
DROP FUNCTION IF EXISTS public.set_wholesale_settings(numeric, jsonb);
DROP TABLE IF EXISTS public.wholesale_settings;
