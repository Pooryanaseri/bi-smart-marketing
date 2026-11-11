-- =============================================================================
-- 20261005000188_support_tax_page
-- The Moadian readiness page (/tax) opens to the store's supporter, like the
-- owner's other analysis (0183):
-- - public.tax_invoice_lines: read by the owner or the supporter
--   (app.sees_owner_views());
-- - seller_tax_profiles: the supporter reads the store's tax details; changing
--   them (set_tax_profile) stays the owner's;
-- - product tax ids are the supporter's to enter with the owner's permission
--   (0186), as before.
-- Down: owner-only again.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.tax_invoice_lines(p_from date, p_to date)
 RETURNS TABLE (invoice_id uuid, order_number text, purchased_at timestamptz, buyer_type smallint, buyer_tax_id text, buyer_name text,
                product_name text, sstid text, quantity integer, unit_price numeric, line_discount numeric, line_net numeric,
                vat_rate numeric, invoice_tax_recorded numeric, invoice_total numeric, missing text[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_rate numeric;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش گزارش مالیاتی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  IF p_to < p_from OR p_to - p_from > 370 THEN RAISE EXCEPTION 'بازه حداکثر یک سال است.' USING ERRCODE = '22023'; END IF;
  SELECT t.vat_rate INTO v_rate FROM public.seller_tax_profiles t WHERE t.seller_id = v_seller;
  RETURN QUERY
  SELECT v.id, v.order_number, v.purchased_at,
         (CASE WHEN c.tax_id IS NOT NULL THEN 1 ELSE 2 END)::smallint,
         c.tax_id, nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''),
         p.name, p.tax_sstid, ii.quantity, ii.unit_price, ii.discount_amount, ii.quantity * ii.unit_price - ii.discount_amount,
         coalesce(p.vat_rate, v_rate), v.tax_amount, v.total_amount,
         array_remove(ARRAY[CASE WHEN p.tax_sstid IS NULL THEN 'sstid' END, CASE WHEN v_rate IS NULL AND p.vat_rate IS NULL THEN 'vat_rate' END], NULL)
  FROM public.v_valid_invoices v
  JOIN public.invoice_items ii ON ii.seller_id = v.seller_id AND ii.invoice_id = v.id
  JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
  LEFT JOIN public.customers c ON c.seller_id = v.seller_id AND c.id = v.customer_id AND c.erased_at IS NULL
  WHERE v.seller_id = v_seller AND v.purchased_at >= app.day_start(p_from) AND v.purchased_at < app.day_start(p_to + 1)
  ORDER BY v.purchased_at, v.order_number, p.name;
END
$function$;

CREATE POLICY seller_tax_profiles_support_select ON public.seller_tax_profiles FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'support');

-- +migrate Down

DROP POLICY IF EXISTS seller_tax_profiles_support_select ON public.seller_tax_profiles;

CREATE OR REPLACE FUNCTION public.tax_invoice_lines(p_from date, p_to date)
 RETURNS TABLE (invoice_id uuid, order_number text, purchased_at timestamptz, buyer_type smallint, buyer_tax_id text, buyer_name text,
                product_name text, sstid text, quantity integer, unit_price numeric, line_discount numeric, line_net numeric,
                vat_rate numeric, invoice_tax_recorded numeric, invoice_total numeric, missing text[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_rate numeric;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه گزارش مالیاتی را می‌بیند.' USING ERRCODE = '42501'; END IF;
  IF p_to < p_from OR p_to - p_from > 370 THEN RAISE EXCEPTION 'بازه حداکثر یک سال است.' USING ERRCODE = '22023'; END IF;
  SELECT t.vat_rate INTO v_rate FROM public.seller_tax_profiles t WHERE t.seller_id = v_seller;
  RETURN QUERY
  SELECT v.id, v.order_number, v.purchased_at,
         (CASE WHEN c.tax_id IS NOT NULL THEN 1 ELSE 2 END)::smallint,
         c.tax_id, nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''),
         p.name, p.tax_sstid, ii.quantity, ii.unit_price, ii.discount_amount, ii.quantity * ii.unit_price - ii.discount_amount,
         coalesce(p.vat_rate, v_rate), v.tax_amount, v.total_amount,
         array_remove(ARRAY[CASE WHEN p.tax_sstid IS NULL THEN 'sstid' END, CASE WHEN v_rate IS NULL AND p.vat_rate IS NULL THEN 'vat_rate' END], NULL)
  FROM public.v_valid_invoices v
  JOIN public.invoice_items ii ON ii.seller_id = v.seller_id AND ii.invoice_id = v.id
  JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
  LEFT JOIN public.customers c ON c.seller_id = v.seller_id AND c.id = v.customer_id AND c.erased_at IS NULL
  WHERE v.seller_id = v_seller AND v.purchased_at >= app.day_start(p_from) AND v.purchased_at < app.day_start(p_to + 1)
  ORDER BY v.purchased_at, v.order_number, p.name;
END
$function$;
