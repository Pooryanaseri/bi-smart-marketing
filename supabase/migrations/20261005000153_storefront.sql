-- =============================================================================
-- 20261005000153_storefront
-- «ویترین آنلاین»: one public page of the store's products for the Instagram
-- bio or a Bale chat — price and «موجود / ناموجود» only (no stock counts, no
-- invented scarcity: GR-05) — where a visitor taps «می‌خواهم» and leaves a
-- number. Each tap becomes an inquiry (0087) on the owner's «استعلام‌ها», so it
-- is followed up, measured (converted when a valid order follows in 14 days)
-- and, for an item out of stock, answered by «back in stock» when it returns.
-- - storefront_settings: off until the owner turns it on; a random public code;
--   an optional Bale username for «پیام در بله». Owner only
--   (set_storefront); audited.
-- - storefront_requests: which inquiry came from the page, with an HMAC of the
--   address for the limit (10 an hour per address); the same number asking for
--   the same product within a day is not counted twice.
-- - public.storefront_page(code) / public.storefront_request(code, product,
--   phone, name, consent, ip_hash): app_public_actions only. A visitor's SMS
--   tick is not consent by itself (the number is not verified): it becomes a
--   consent request the owner confirms or declines (0087's rule).
-- Down: refused while requests exist (--allow-data-loss drops them; the
--   inquiries stay).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.storefront_settings (
  seller_id     uuid PRIMARY KEY REFERENCES public.sellers (id),
  code          text NOT NULL DEFAULT app.random_code10() CONSTRAINT storefront_settings_code_key UNIQUE,
  enabled       boolean NOT NULL DEFAULT false,
  bale_username text CONSTRAINT storefront_settings_bale_check CHECK (bale_username ~ '^[A-Za-z][A-Za-z0-9_]{4,31}$'),
  updated_at    timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.storefront_settings IS 'the public product page: on/off, its code, the Bale username (0153)';
ALTER TABLE public.storefront_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY storefront_settings_tenant_select ON public.storefront_settings FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY storefront_settings_definer_tenant ON public.storefront_settings FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.storefront_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.storefront_settings TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.storefront_settings TO app_definer;
CREATE TRIGGER storefront_settings_enforce_seller_id BEFORE INSERT OR UPDATE ON public.storefront_settings
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER storefront_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.storefront_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('storefront_settings', 'seller_id', 'enabled,bale_username');

CREATE TABLE public.storefront_requests (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  inquiry_id uuid NOT NULL,
  ip_hash    text CONSTRAINT storefront_requests_ip_check CHECK (ip_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT storefront_requests_inquiry_fk FOREIGN KEY (inquiry_id) REFERENCES public.inquiries (id) ON DELETE CASCADE
);
COMMENT ON TABLE public.storefront_requests IS 'inquiries that came from the public product page (0153)';
CREATE INDEX idx_storefront_requests_seller_created ON public.storefront_requests (seller_id, created_at);
CREATE INDEX idx_storefront_requests_ip ON public.storefront_requests (ip_hash, created_at);
CREATE INDEX idx_storefront_requests_inquiry ON public.storefront_requests (inquiry_id);
ALTER TABLE public.storefront_requests ENABLE ROW LEVEL SECURITY;
CREATE POLICY storefront_requests_tenant_select ON public.storefront_requests FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.storefront_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.storefront_requests TO authenticated;

CREATE OR REPLACE FUNCTION public.set_storefront(p_enabled boolean, p_bale text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_bale text := nullif(ltrim(btrim(coalesce(p_bale, '')), '@'), ''); v_code text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه ویترین را روشن یا خاموش می‌کند.' USING ERRCODE = '42501'; END IF;
  IF v_bale IS NOT NULL AND v_bale !~ '^[A-Za-z][A-Za-z0-9_]{4,31}$' THEN RAISE EXCEPTION 'نام کاربری بله درست نیست.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.storefront_settings (seller_id, enabled, bale_username) VALUES (v_seller, coalesce(p_enabled, false), v_bale)
  ON CONFLICT (seller_id) DO UPDATE SET enabled = EXCLUDED.enabled, bale_username = EXCLUDED.bale_username, updated_at = now()
  RETURNING code INTO v_code;
  RETURN v_code;
END
$function$;
ALTER FUNCTION public.set_storefront(boolean, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_storefront(boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_storefront(boolean, text) TO authenticated;

-- the page, by the code only; null when off, unknown or the store is not active
CREATE OR REPLACE FUNCTION public.storefront_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'bale', f.bale_username, 'ref', s.ref_code,   -- ref: the store's own invite code (0138), for the footer
    'products', coalesce((SELECT jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'price', p.sale_price, 'category', pc.name,
                                  'in_stock', coalesce(st.qty, 0) > 0) ORDER BY pc.name NULLS LAST, p.name)
                            FROM (SELECT * FROM public.products WHERE seller_id = s.id AND is_active AND sale_price > 0 ORDER BY name LIMIT 300) p
                            LEFT JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
                            LEFT JOIN LATERAL (SELECT sum(e.quantity) AS qty FROM public.inventory_events e
                                                WHERE e.seller_id = p.seller_id AND e.product_id = p.id) st ON true), '[]'))
    FROM public.storefront_settings f JOIN public.sellers s ON s.id = f.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.enabled AND s.status = 'active'
$function$;
REVOKE ALL ON FUNCTION public.storefront_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.storefront_page(text) TO app_public_actions;

/** sent / rate / invalid / closed */
CREATE OR REPLACE FUNCTION public.storefront_request(p_code text, p_product uuid, p_phone text, p_name text, p_consent boolean, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.storefront_settings%ROWTYPE; v_phone text := app.normalize_phone(p_phone); v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), '');
  v_product uuid; v_cust uuid; v_stock boolean; v_inq uuid; v_consents boolean;
BEGIN
  IF v_phone IS NULL OR p_product IS NULL OR (p_ip_hash IS NOT NULL AND p_ip_hash !~ '^[0-9a-f]{64}$') THEN RETURN 'invalid'; END IF;
  SELECT x.* INTO f FROM public.storefront_settings x JOIN public.sellers s ON s.id = x.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND x.code = p_code AND x.enabled AND s.status = 'active';
  IF NOT FOUND THEN RETURN 'closed'; END IF;
  SELECT id INTO v_product FROM public.products WHERE seller_id = f.seller_id AND id = p_product AND is_active;
  IF v_product IS NULL THEN RETURN 'invalid'; END IF;
  IF p_ip_hash IS NOT NULL
     AND (SELECT count(*) FROM public.storefront_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 10 THEN
    RETURN 'rate';
  END IF;

  SELECT id, consent_sms INTO v_cust, v_consents FROM public.customers
   WHERE seller_id = f.seller_id AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
  -- the same number for the same product within a day: one inquiry
  IF v_cust IS NOT NULL AND EXISTS (SELECT 1 FROM public.inquiries i JOIN public.storefront_requests r ON r.inquiry_id = i.id
                                     WHERE i.seller_id = f.seller_id AND i.customer_id = v_cust AND i.product_id = v_product
                                       AND i.created_at > now() - interval '1 day') THEN
    RETURN 'sent';
  END IF;
  IF v_cust IS NULL THEN
    INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, acquisition_source)
    VALUES (f.seller_id, 'W-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone, 'direct', 'ویترین آنلاین')
    RETURNING id, consent_sms INTO v_cust, v_consents;
  END IF;
  v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = f.seller_id AND e.product_id = v_product), 0) > 0;
  INSERT INTO public.inquiries (seller_id, customer_id, channel, product_id, asked, in_stock, outcome, note, status, consent_request)
  VALUES (f.seller_id, v_cust, 'website', v_product, 'availability', v_stock, 'thinking', 'از ویترین آنلاین', 'open',
          CASE WHEN coalesce(p_consent, false) AND NOT coalesce(v_consents, false) THEN 'pending' ELSE 'none' END)
  RETURNING id INTO v_inq;
  INSERT INTO public.storefront_requests (seller_id, inquiry_id, ip_hash) VALUES (f.seller_id, v_inq, p_ip_hash);
  RETURN 'sent';
END
$function$;
REVOKE ALL ON FUNCTION public.storefront_request(text, uuid, text, text, boolean, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.storefront_request(text, uuid, text, text, boolean, text) TO app_public_actions;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.storefront_requests) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'storefront requests exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.storefront_request(text, uuid, text, text, boolean, text);
DROP FUNCTION IF EXISTS public.storefront_page(text);
DROP FUNCTION IF EXISTS public.set_storefront(boolean, text);
DROP TABLE IF EXISTS public.storefront_requests;
DROP TABLE IF EXISTS public.storefront_settings;
