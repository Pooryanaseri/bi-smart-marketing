-- =============================================================================
-- 20261005000118_tax_readiness
-- What the Moadian tax system (سامانه مودیان) asks for, kept with the sales,
-- so the store's accountant or trusted provider (شرکت معتمد) can file them.
-- This app does NOT send anything to the tax system: that needs the store's
-- own certificate or a provider contract, which this repository has not been
-- tested against.
-- - seller_tax_profiles: economic code, national id, the tax memory id
--   (شناسه یکتای حافظه مالیاتی) and the VAT rate the store applies. Owner only.
-- - products.tax_sstid (13-digit goods/service id) and products.vat_rate
--   (a per-product rate; NULL = the store's).
-- - customers.tax_id (10-14 digits: a person's national id or a company's
--   economic code), for invoices with an identified buyer (type 1).
-- - set_tax_profile / set_product_tax / set_customer_tax_id: owner only, audited.
-- - tax_invoice_lines(from, to): the valid invoices' lines (GR-08) with what a
--   filing needs, and what is missing on each line. Owner only.
-- Down: drops all of it (refused while tax data exists, unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.seller_tax_profiles (
  seller_id      uuid PRIMARY KEY REFERENCES public.sellers (id),
  economic_code  text CHECK (economic_code ~ '^[0-9]{11,14}$'),
  national_id    text CHECK (national_id ~ '^[0-9]{10,11}$'),
  memory_id      text CHECK (memory_id ~ '^[A-Za-z0-9]{6}$'),
  vat_rate       numeric(5, 2) NOT NULL DEFAULT 10 CHECK (vat_rate >= 0 AND vat_rate <= 30),
  updated_at     timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.seller_tax_profiles IS 'the store''s tax identity for Moadian filings (0118); owner only';
CREATE INDEX idx_seller_tax_profiles_updated ON public.seller_tax_profiles (updated_at);
ALTER TABLE public.seller_tax_profiles ENABLE ROW LEVEL SECURITY;
CREATE POLICY seller_tax_profiles_owner_select ON public.seller_tax_profiles FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY seller_tax_profiles_definer ON public.seller_tax_profiles FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.seller_tax_profiles FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.seller_tax_profiles TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.seller_tax_profiles TO app_definer;
CREATE TRIGGER seller_tax_profiles_enforce_seller_id BEFORE INSERT OR UPDATE ON public.seller_tax_profiles
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

ALTER TABLE public.products
  ADD COLUMN tax_sstid text CONSTRAINT products_tax_sstid_check CHECK (tax_sstid ~ '^[0-9]{13}$'),
  ADD COLUMN vat_rate numeric(5, 2) CONSTRAINT products_vat_rate_check CHECK (vat_rate >= 0 AND vat_rate <= 30);
COMMENT ON COLUMN public.products.tax_sstid IS 'the 13-digit goods/service id for tax invoices (0118)';
COMMENT ON COLUMN public.products.vat_rate IS 'VAT % for this product; NULL = the store''s rate (0118)';
ALTER TABLE public.customers
  ADD COLUMN tax_id text CONSTRAINT customers_tax_id_check CHECK (tax_id ~ '^[0-9]{10,14}$');
COMMENT ON COLUMN public.customers.tax_id IS 'national id (person) or economic code (company), for type-1 tax invoices (0118)';
GRANT UPDATE (tax_sstid, vat_rate) ON public.products TO app_definer;
GRANT UPDATE (tax_id) ON public.customers TO app_definer;

CREATE OR REPLACE FUNCTION public.set_tax_profile(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_before jsonb;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT to_jsonb(t) INTO v_before FROM public.seller_tax_profiles t WHERE seller_id = v_seller;
  INSERT INTO public.seller_tax_profiles (seller_id, economic_code, national_id, memory_id, vat_rate)
  VALUES (v_seller, nullif(btrim(p ->> 'economic_code'), ''), nullif(btrim(p ->> 'national_id'), ''), nullif(btrim(p ->> 'memory_id'), ''),
          coalesce((p ->> 'vat_rate')::numeric, 10))
  ON CONFLICT (seller_id) DO UPDATE SET economic_code = EXCLUDED.economic_code, national_id = EXCLUDED.national_id,
    memory_id = EXCLUDED.memory_id, vat_rate = EXCLUDED.vat_rate, updated_at = now();
  PERFORM app.audit_append(v_seller, 'tax.profile_set', 'seller', v_seller, v_before,
    (SELECT to_jsonb(t) FROM public.seller_tax_profiles t WHERE seller_id = v_seller));
END
$function$;
ALTER FUNCTION public.set_tax_profile(jsonb) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.set_product_tax(p_product uuid, p_sstid text, p_vat_rate numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  UPDATE public.products SET tax_sstid = nullif(btrim(p_sstid), ''), vat_rate = p_vat_rate WHERE seller_id = v_seller AND id = p_product;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, 'tax.product_set', 'product', p_product, NULL, jsonb_build_object('sstid', p_sstid, 'vat_rate', p_vat_rate));
END
$function$;
ALTER FUNCTION public.set_product_tax(uuid, text, numeric) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.set_customer_tax_id(p_customer uuid, p_tax_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  UPDATE public.customers SET tax_id = nullif(btrim(p_tax_id), '') WHERE seller_id = v_seller AND id = p_customer AND erased_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, 'tax.customer_set', 'customer', p_customer, NULL, jsonb_build_object('tax_id_set', nullif(btrim(p_tax_id), '') IS NOT NULL));
END
$function$;
ALTER FUNCTION public.set_customer_tax_id(uuid, text) OWNER TO app_definer;

-- one row per line of a valid invoice in the period, with what a filing needs and what is missing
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
ALTER FUNCTION public.tax_invoice_lines(date, date) OWNER TO app_definer;
GRANT SELECT ON public.seller_tax_profiles TO app_definer;

REVOKE ALL ON FUNCTION public.set_tax_profile(jsonb), public.set_product_tax(uuid, text, numeric), public.set_customer_tax_id(uuid, text),
  public.tax_invoice_lines(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_tax_profile(jsonb), public.set_product_tax(uuid, text, numeric), public.set_customer_tax_id(uuid, text),
  public.tax_invoice_lines(date, date) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.seller_tax_profiles) OR EXISTS (SELECT 1 FROM public.products WHERE tax_sstid IS NOT NULL OR vat_rate IS NOT NULL)
      OR EXISTS (SELECT 1 FROM public.customers WHERE tax_id IS NOT NULL))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'tax data exists; rerun with --allow-data-loss to drop it';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.tax_invoice_lines(date, date);
DROP FUNCTION IF EXISTS public.set_customer_tax_id(uuid, text);
DROP FUNCTION IF EXISTS public.set_product_tax(uuid, text, numeric);
DROP FUNCTION IF EXISTS public.set_tax_profile(jsonb);
ALTER TABLE public.customers DROP COLUMN IF EXISTS tax_id;
ALTER TABLE public.products DROP COLUMN IF EXISTS vat_rate, DROP COLUMN IF EXISTS tax_sstid;
DROP TABLE IF EXISTS public.seller_tax_profiles;
