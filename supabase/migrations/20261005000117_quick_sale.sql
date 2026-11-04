-- =============================================================================
-- 20261005000117_quick_sale
-- A sale in seconds from the phone, for a seller who sells in the shop or on
-- Instagram and has no shop software to connect: the data every analysis needs
-- (who bought, what, for how much) without a spreadsheet.
-- - public.quick_sale(p): owner or staff. The customer is found by the phone
--   number (normalized) or created (name, first channel); consent to messages
--   only when ticked (never removed here; the consent history records it).
--   Then the ordinary accounting sale (acc_sale): same invoice, stock, ledger,
--   idempotency key, cash-only and credit rules. Paid in cash, card reader,
--   bank transfer, or on account (needs the customer).
-- - public.quick_product(name, sale, cost, stock, key): owner only; a product
--   with an automatic code and, when given, its stock today (a stock count).
-- Down: drops the two functions.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- app_definer may already insert products (earlier column grants); nothing to grant here

CREATE OR REPLACE FUNCTION public.quick_product(p_name text, p_sale_price numeric, p_cost_price numeric, p_stock integer, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_name text := btrim(regexp_replace(p_name, '\s+', ' ', 'g')); v_id uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه کالا و قیمت تعریف می‌کند.' USING ERRCODE = '42501'; END IF;
  IF v_name IS NULL OR length(v_name) NOT BETWEEN 2 AND 120 THEN RAISE EXCEPTION 'نام کالا باید ۲ تا ۱۲۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF p_sale_price IS NULL OR p_sale_price <= 0 OR p_cost_price IS NULL OR p_cost_price < 0 THEN
    RAISE EXCEPTION 'قیمت فروش (بیشتر از صفر) و قیمت خرید را وارد کنید.' USING ERRCODE = '22023';
  END IF;
  IF p_stock IS NOT NULL AND p_stock < 0 THEN RAISE EXCEPTION 'موجودی نمی‌تواند منفی باشد.' USING ERRCODE = '22023'; END IF;
  -- the same name twice (a double tap, or a product that already exists) is one product
  SELECT id INTO v_id FROM public.products WHERE seller_id = v_seller AND is_active AND lower(name) = lower(v_name) LIMIT 1;
  IF FOUND THEN RAISE EXCEPTION 'کالایی با همین نام هست؛ همان را در فروش انتخاب کنید.' USING ERRCODE = '23505'; END IF;
  INSERT INTO public.products (seller_id, sku, name, cost_price, sale_price)
  VALUES (v_seller, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, round(p_cost_price, 0), round(p_sale_price, 0))
  RETURNING id INTO v_id;
  IF coalesce(p_stock, 0) > 0 THEN
    PERFORM public.acc_stock_count(jsonb_build_object('idempotency_key', 'qp:' || coalesce(p_key, v_id::text), 'product_id', v_id,
      'counted', p_stock, 'note', 'موجودی اولیه'));
  END IF;
  RETURN v_id;
END
$function$;
ALTER FUNCTION public.quick_product(text, numeric, numeric, integer, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.quick_product(text, numeric, numeric, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.quick_product(text, numeric, numeric, integer, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.quick_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_phone text := app.normalize_phone(nullif(btrim(p ->> 'phone'), ''));
  v_name text := nullif(btrim(p ->> 'name'), ''); v_channel text := nullif(p ->> 'channel', ''); v_pay text := coalesce(p ->> 'pay', 'cash');
  v_cust uuid; v_new boolean := false; v_total numeric := 0; v_disc numeric := coalesce(app.parse_amount(p ->> 'discount_amount'), 0);
  v_consent boolean := coalesce((p ->> 'consent_sms')::boolean, false); v_consent_pending boolean := false;
  x jsonb; pr public.products%ROWTYPE; v_q integer; r jsonb;
BEGIN
  IF v_pay NOT IN ('cash', 'pos', 'bank', 'credit') THEN RAISE EXCEPTION 'روش پرداخت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_channel IS NOT NULL AND v_channel NOT IN ('instagram', 'telegram', 'marketplace', 'referral', 'direct', 'offline', 'other') THEN
    RAISE EXCEPTION 'کانال نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(p ->> 'phone'), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).' USING ERRCODE = '22023'; END IF;
  IF v_pay = 'credit' AND v_phone IS NULL THEN RAISE EXCEPTION 'برای فروش نسیه شماره مشتری لازم است.' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm = v_phone AND erased_at IS NULL
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
      -- a new customer's consent is what they said now (the consent history records it); default no
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, marketing_consent, consent_sms)
      VALUES (v_seller, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), left(v_name, 80), v_phone, v_channel, v_consent, v_consent)
      RETURNING id INTO v_cust;
      v_new := true;
    ELSE
      IF v_name IS NOT NULL THEN
        UPDATE public.customers SET first_name = left(v_name, 80) WHERE seller_id = v_seller AND id = v_cust AND first_name IS NULL;
      END IF;
      -- an existing customer without consent (never asked, or opted out): only the owner, with evidence, on the
      -- customer's page (record_consent_opt_in, 0009) — a tick at the till is not enough; say so
      v_consent_pending := v_consent AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust AND consent_sms AND marketing_consent);
    END IF;
  END IF;

  -- what will be paid now: the goods at the prices acc_sale will use, less the discount
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_total := v_total + coalesce(v_q, 0) * round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', coalesce(p -> 'items', '[]'),
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending);
END
$function$;
ALTER FUNCTION public.quick_sale(jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.quick_sale(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.quick_sale(jsonb) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.quick_sale(jsonb);
DROP FUNCTION IF EXISTS public.quick_product(text, numeric, numeric, integer, text);
