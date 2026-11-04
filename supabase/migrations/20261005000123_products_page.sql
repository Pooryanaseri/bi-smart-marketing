-- =============================================================================
-- 20261005000123_products_page
-- The products page: the owner keeps the list (add, rename, price, category,
-- reorder levels, retire) in one place; staff see it without costs.
-- - product_list(q, include_inactive): every product with its stock on hand
--   (inventory events), units sold in 30 days (valid invoices, GR-08), the
--   last sale; cost only for the owner. Runs as the caller (RLS: own store).
-- - product_save(id, p): owner only. id NULL creates (code automatic when not
--   given, unique per store; category by name, created when new; stock today
--   by a stock count, as quick_product), else updates. The purchase cost can
--   change only while nothing is in stock (otherwise the books keep it: record
--   a purchase). Audited 'product.created' / 'product.updated' with what
--   changed (sale price changes are also audited by the existing trigger).
-- Down: drops the two functions.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE OR REPLACE FUNCTION public.product_list(p_q text DEFAULT NULL, p_include_inactive boolean DEFAULT false)
 RETURNS TABLE (id uuid, sku text, name text, category text, sale_price numeric, cost_price numeric, is_active boolean,
                on_hand integer, sold_30d integer, last_sold_at timestamptz, reorder_point integer, target_stock integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT app.require_seller() AS seller, coalesce(app.current_seller_role(), '') = 'owner' AS owner),
  stock AS (SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e, me WHERE e.seller_id = me.seller GROUP BY 1),
  sold AS (SELECT ii.product_id, sum(ii.quantity) FILTER (WHERE v.purchased_at > now() - interval '30 days')::integer AS n30, max(v.purchased_at) AS last_at
             FROM public.invoice_items ii JOIN public.v_valid_invoices v ON v.id = ii.invoice_id, me
            WHERE ii.seller_id = me.seller GROUP BY 1)
  SELECT p.id, p.sku, p.name, c.name, p.sale_price, CASE WHEN me.owner THEN p.cost_price END, p.is_active,
         coalesce(stock.on_hand, 0), coalesce(sold.n30, 0), sold.last_at, p.reorder_point, p.target_stock
  FROM public.products p CROSS JOIN me
  LEFT JOIN public.product_categories c ON c.seller_id = p.seller_id AND c.id = p.category_id
  LEFT JOIN stock ON stock.product_id = p.id LEFT JOIN sold ON sold.product_id = p.id
  WHERE p.seller_id = me.seller AND (p_include_inactive OR p.is_active)
    AND (nullif(btrim(p_q), '') IS NULL OR p.name ILIKE '%' || btrim(p_q) || '%' OR p.sku ILIKE '%' || btrim(p_q) || '%')
  ORDER BY p.is_active DESC, coalesce(sold.n30, 0) DESC, p.name
  LIMIT 1000
$function$;
REVOKE ALL ON FUNCTION public.product_list(text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.product_list(text, boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.product_save(p_id uuid, p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_name text := btrim(regexp_replace(coalesce(p ->> 'name', ''), '\s+', ' ', 'g'));
  v_sku text := app.normalize_sku(p ->> 'sku'); v_cat_name text := nullif(btrim(p ->> 'category'), ''); v_cat uuid;
  v_sale numeric := app.parse_amount(p ->> 'sale_price'); v_cost numeric := app.parse_amount(p ->> 'cost_price');
  v_rp integer := nullif(p ->> 'reorder_point', '')::integer; v_ts integer := nullif(p ->> 'target_stock', '')::integer;
  v_active boolean := coalesce((p ->> 'is_active')::boolean, true); v_stock integer := nullif(p ->> 'stock', '')::integer;
  old public.products%ROWTYPE; v_new uuid; v_on_hand integer;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه کالا و قیمت تعریف می‌کند.' USING ERRCODE = '42501'; END IF;
  IF length(v_name) NOT BETWEEN 2 AND 120 THEN RAISE EXCEPTION 'نام کالا باید ۲ تا ۱۲۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF v_sale IS NULL OR v_sale <= 0 THEN RAISE EXCEPTION 'قیمت فروش را (بیشتر از صفر) وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF v_cost IS NOT NULL AND v_cost < 0 THEN RAISE EXCEPTION 'قیمت خرید نمی‌تواند منفی باشد.' USING ERRCODE = '22023'; END IF;
  IF (v_rp IS NOT NULL AND v_rp < 0) OR (v_ts IS NOT NULL AND v_ts < 0) OR (v_stock IS NOT NULL AND v_stock < 0) THEN
    RAISE EXCEPTION 'موجودی و نقطه سفارش نمی‌توانند منفی باشند.' USING ERRCODE = '22023';
  END IF;
  IF v_sku IS NOT NULL AND EXISTS (SELECT 1 FROM public.products x WHERE x.seller_id = v_seller AND x.sku = v_sku AND x.id IS DISTINCT FROM p_id) THEN
    RAISE EXCEPTION 'کد کالای % برای کالای دیگری ثبت شده است.', v_sku USING ERRCODE = '23505';
  END IF;
  IF v_cat_name IS NOT NULL THEN
    SELECT c.id INTO v_cat FROM public.product_categories c WHERE c.seller_id = v_seller AND lower(c.name) = lower(v_cat_name) LIMIT 1;
    IF v_cat IS NULL THEN
      INSERT INTO public.product_categories (seller_id, name) VALUES (v_seller, left(v_cat_name, 80)) RETURNING id INTO v_cat;
    END IF;
  END IF;

  IF p_id IS NULL THEN
    IF v_cost IS NULL THEN RAISE EXCEPTION 'قیمت خرید (تمام‌شده) را وارد کنید؛ بدون آن سود حساب نمی‌شود.' USING ERRCODE = '22023'; END IF;
    IF EXISTS (SELECT 1 FROM public.products x WHERE x.seller_id = v_seller AND x.is_active AND lower(x.name) = lower(v_name)) THEN
      RAISE EXCEPTION 'کالایی با همین نام هست؛ همان را ویرایش کنید.' USING ERRCODE = '23505';
    END IF;
    INSERT INTO public.products (seller_id, sku, name, category_id, cost_price, sale_price, is_active, reorder_point, target_stock)
    VALUES (v_seller, coalesce(v_sku, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8))), v_name, v_cat, round(v_cost, 0), round(v_sale, 0),
            v_active, v_rp, v_ts)
    RETURNING id INTO v_new;
    IF coalesce(v_stock, 0) > 0 THEN
      PERFORM public.acc_stock_count(jsonb_build_object('idempotency_key', 'ps:' || v_new::text, 'product_id', v_new, 'counted', v_stock, 'note', 'موجودی اولیه'));
    END IF;
    PERFORM app.audit_append(v_seller, 'product.created', 'product', v_new, NULL,
      jsonb_build_object('name', v_name, 'sku', coalesce(v_sku, ''), 'sale_price', round(v_sale, 0), 'cost_price', round(v_cost, 0), 'stock', v_stock));
    RETURN v_new;
  END IF;

  SELECT * INTO old FROM public.products x WHERE x.seller_id = v_seller AND x.id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  IF v_cost IS NOT NULL AND round(v_cost, 0) <> old.cost_price THEN
    SELECT coalesce(sum(e.quantity), 0) INTO v_on_hand FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = p_id;
    IF v_on_hand > 0 THEN
      RAISE EXCEPTION 'این کالا % عدد موجودی دارد و قیمت خریدش را دفاتر نگه می‌دارد؛ جنس تازه را با «خرید» در حسابداری ثبت کنید.', v_on_hand USING ERRCODE = '22023';
    END IF;
  END IF;
  UPDATE public.products SET name = v_name, sku = coalesce(v_sku, old.sku), category_id = CASE WHEN p ? 'category' THEN v_cat ELSE old.category_id END,
         sale_price = round(v_sale, 0), cost_price = coalesce(round(v_cost, 0), old.cost_price), is_active = v_active,
         reorder_point = CASE WHEN p ? 'reorder_point' THEN v_rp ELSE old.reorder_point END,
         target_stock = CASE WHEN p ? 'target_stock' THEN v_ts ELSE old.target_stock END
   WHERE seller_id = v_seller AND id = p_id;
  PERFORM app.audit_append(v_seller, 'product.updated', 'product', p_id,
    jsonb_build_object('name', old.name, 'sku', old.sku, 'sale_price', old.sale_price, 'cost_price', old.cost_price, 'is_active', old.is_active),
    (SELECT jsonb_build_object('name', x.name, 'sku', x.sku, 'sale_price', x.sale_price, 'cost_price', x.cost_price, 'is_active', x.is_active)
       FROM public.products x WHERE x.id = p_id));
  RETURN p_id;
END
$function$;
ALTER FUNCTION public.product_save(uuid, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.product_save(uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.product_save(uuid, jsonb) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.product_save(uuid, jsonb);
DROP FUNCTION IF EXISTS public.product_list(text, boolean);
