-- =============================================================================
-- 20261005000121_invoice_header
-- What a printed sale invoice says about the store: address, postal code and
-- phone (beside the economic code and national id of 0118).
-- - seller_tax_profiles gains address, postal_code, phone (owner sets them with
--   set_invoice_header, audited).
-- - invoice_header(): the store's name and these details for any member of the
--   store (staff print invoices too); nothing about other stores.
-- Down: drops the function and the columns (refused while they hold data,
-- unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.seller_tax_profiles
  ADD COLUMN address text CONSTRAINT seller_tax_profiles_address_check CHECK (length(address) <= 300),
  ADD COLUMN postal_code text CONSTRAINT seller_tax_profiles_postal_code_check CHECK (postal_code ~ '^[0-9]{10}$'),
  ADD COLUMN phone text CONSTRAINT seller_tax_profiles_phone_check CHECK (phone ~ '^[0-9+ -]{5,20}$');
COMMENT ON COLUMN public.seller_tax_profiles.address IS 'shown on printed invoices (0121)';

CREATE OR REPLACE FUNCTION public.set_invoice_header(p_address text, p_postal_code text, p_phone text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه سربرگ فاکتور را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.seller_tax_profiles (seller_id, address, postal_code, phone)
  VALUES (v_seller, nullif(btrim(p_address), ''), nullif(btrim(p_postal_code), ''), nullif(btrim(p_phone), ''))
  ON CONFLICT (seller_id) DO UPDATE SET address = EXCLUDED.address, postal_code = EXCLUDED.postal_code, phone = EXCLUDED.phone, updated_at = now();
  PERFORM app.audit_append(v_seller, 'invoice.header_set', 'seller', v_seller, NULL,
    jsonb_build_object('address', nullif(btrim(p_address), ''), 'postal_code', nullif(btrim(p_postal_code), ''), 'phone', nullif(btrim(p_phone), '')));
END
$function$;
ALTER FUNCTION public.set_invoice_header(text, text, text) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.invoice_header()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('name', s.name, 'address', t.address, 'postal_code', t.postal_code, 'phone', t.phone,
                            'economic_code', t.economic_code, 'national_id', t.national_id)
  FROM public.sellers s LEFT JOIN public.seller_tax_profiles t ON t.seller_id = s.id
  WHERE s.id = app.require_seller()
$function$;
ALTER FUNCTION public.invoice_header() OWNER TO app_definer;
GRANT SELECT ON public.sellers TO app_definer;

REVOKE ALL ON FUNCTION public.set_invoice_header(text, text, text), public.invoice_header() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_invoice_header(text, text, text), public.invoice_header() TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.seller_tax_profiles WHERE address IS NOT NULL OR postal_code IS NOT NULL OR phone IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'invoice headers exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.invoice_header();
DROP FUNCTION IF EXISTS public.set_invoice_header(text, text, text);
ALTER TABLE public.seller_tax_profiles DROP COLUMN IF EXISTS phone, DROP COLUMN IF EXISTS postal_code, DROP COLUMN IF EXISTS address;
