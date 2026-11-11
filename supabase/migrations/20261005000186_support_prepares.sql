-- =============================================================================
-- 20261005000186_support_prepares
-- On «همراه» the supporter does the work and the owner approves: with the
-- owner's permission (0184) the supporter now also prepares what was the
-- owner's alone — app.can_prepare() = the owner, or a supporter who may enter
-- data — in:
--   products (new products, purchase prices, details; NOT the sale price of an
--   existing product, NOT opening stock, which is the books), quick products,
--   imports, purchase price updates (replacement cost), replenishment days,
--   tax ids of products and customers, fixed costs, the invoice header, the
--   business profile, message wording, competitor sites, clearing undeliverable
--   numbers, and the VIP offer — which only waits for the owner's approval.
-- Still the owner's: approving and sending, discounts given, gift links,
-- prices, wholesale tiers, the profit goal, the day plan, consent, automation
-- switches, connectors, the storefront, the books, billing and the team.
-- Down: the owner-only bodies back.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION app.can_prepare()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT coalesce(app.current_seller_role(), '') = 'owner'
      OR (app.current_seller_role() = 'support' AND app.support_may_enter_data())
$function$;
COMMENT ON FUNCTION app.can_prepare() IS 'the owner, or a supporter with the owner''s permission (0186): prepares; only the owner decides';

CREATE OR REPLACE FUNCTION public.add_competitor_site(p_name text, p_address text, p_attestation text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_host   text := lower(regexp_replace(regexp_replace(btrim(coalesce(p_address, '')), '^https?://', ''), '[/?#].*$', ''));
  v_source text;
BEGIN
  IF NOT app.can_prepare() THEN
    RAISE EXCEPTION 'only the owner adds a competitor site' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(coalesce(p_name, ''))) < 2 THEN RAISE EXCEPTION 'name the competitor' USING ERRCODE = '22023'; END IF;
  v_host := regexp_replace(v_host, '^www\.', '');
  v_source := left('w_' || regexp_replace(v_host, '[^a-z0-9]+', '_', 'g'), 31);
  PERFORM public.set_competitor_connector_config(v_source, 'web_page', jsonb_build_object('host', v_host, 'currency', 'auto', 'note', btrim(p_name)), 24);
  PERFORM public.set_competitor_connector(v_source, true, p_attestation, 6);
  RETURN jsonb_build_object('source', v_source, 'host', v_host);
END
$function$;

CREATE OR REPLACE FUNCTION public.apply_business_profile(p_profile jsonb, p_apply_preset boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  v_industry text := p_profile ->> 'industry_key';
  v_cycle    text := p_profile ->> 'purchase_cycle';
  v_inv      boolean := coalesce((p_profile ->> 'has_inventory')::boolean, true);
  v_preset   jsonb;
  v_before   jsonb;
  v_after    jsonb;
  v_changes  jsonb := '[]'::jsonb;
  k          text;
BEGIN
  IF NOT app.can_prepare() THEN
    RAISE EXCEPTION 'only the owner sets the business profile' USING ERRCODE = '42501';
  END IF;
  v_cycle := coalesce(v_cycle, app.industry_default_cycle(v_industry));
  INSERT INTO public.business_profiles (seller_id, industry_key, sales_channels, purchase_cycle, avg_ticket, has_inventory, customer_type, seasonal)
  VALUES (v_seller, v_industry,
          coalesce(ARRAY(SELECT jsonb_array_elements_text(p_profile -> 'sales_channels')), '{}'),
          v_cycle, (p_profile ->> 'avg_ticket')::numeric, v_inv,
          coalesce(p_profile ->> 'customer_type', 'consumer'), coalesce((p_profile ->> 'seasonal')::boolean, false))
  ON CONFLICT (seller_id) DO UPDATE
    SET industry_key = EXCLUDED.industry_key, sales_channels = EXCLUDED.sales_channels, purchase_cycle = EXCLUDED.purchase_cycle,
        avg_ticket = EXCLUDED.avg_ticket, has_inventory = EXCLUDED.has_inventory, customer_type = EXCLUDED.customer_type,
        seasonal = EXCLUDED.seasonal;

  IF p_apply_preset THEN
    v_preset := app.industry_preset(v_industry, v_cycle);
    IF NOT v_inv THEN v_preset := v_preset - 'dead_stock_days' - 'velocity_window_days' - 'restock_cover_days'; END IF;
    INSERT INTO public.analytics_settings (seller_id) VALUES (v_seller) ON CONFLICT (seller_id) DO NOTHING;
    SELECT to_jsonb(a) INTO v_before FROM public.analytics_settings a WHERE a.seller_id = v_seller;
    UPDATE public.analytics_settings a SET
      r_recent_days        = coalesce((v_preset ->> 'r_recent_days')::int, a.r_recent_days),
      r_at_risk_days       = coalesce((v_preset ->> 'r_at_risk_days')::int, a.r_at_risk_days),
      r_churned_days       = coalesce((v_preset ->> 'r_churned_days')::int, a.r_churned_days),
      rfm_window_days      = coalesce((v_preset ->> 'rfm_window_days')::int, a.rfm_window_days),
      f_high               = coalesce((v_preset ->> 'f_high')::int, a.f_high),
      dead_stock_days      = coalesce((v_preset ->> 'dead_stock_days')::int, a.dead_stock_days),
      velocity_window_days = coalesce((v_preset ->> 'velocity_window_days')::int, a.velocity_window_days),
      restock_cover_days   = coalesce((v_preset ->> 'restock_cover_days')::int, a.restock_cover_days),
      mb_window_days       = coalesce((v_preset ->> 'mb_window_days')::int, a.mb_window_days)
    WHERE a.seller_id = v_seller
    RETURNING to_jsonb(a) INTO v_after;
    FOR k IN SELECT jsonb_object_keys(v_preset) ORDER BY 1 LOOP
      IF v_before -> k IS DISTINCT FROM v_after -> k THEN
        v_changes := v_changes || jsonb_build_object('param', k, 'from', v_before -> k, 'to', v_after -> k);
      END IF;
    END LOOP;
    UPDATE public.business_profiles SET preset_applied_at = now() WHERE seller_id = v_seller;
  END IF;

  RETURN jsonb_build_object(
    'profile', (SELECT to_jsonb(p) - 'seller_id' FROM public.business_profiles p WHERE p.seller_id = v_seller),
    'preset', CASE WHEN p_apply_preset THEN v_preset END,
    'changes', v_changes);
END
$function$;

CREATE OR REPLACE FUNCTION public.clear_sms_undeliverable(p_customer_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.can_prepare() THEN
    RAISE EXCEPTION 'only the owner clears an undeliverable mark' USING ERRCODE = '42501';
  END IF;
  UPDATE public.customers SET sms_undeliverable_at = NULL, sms_undeliverable_reason = NULL
   WHERE seller_id = v_seller AND id = p_customer_id AND sms_undeliverable_at IS NOT NULL;
  RETURN FOUND;
END
$function$;

CREATE OR REPLACE FUNCTION public.import_batch(p_kind text, p_idempotency_key text, p_rows jsonb, p_force boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  v_user     uuid := app.current_user_id();
  v_tz       text;
  v_cur      text;
  v_batch    public.import_batches%ROWTYPE;
  v_row      jsonb;
  v_n        integer := 0;
  v_ins      integer := 0;
  v_upd      integer := 0;
  v_skip     integer := 0;
  v_err      integer := 0;
  v_warn     integer := 0;
  v_seen     text[] := ARRAY[]::text[];
  v_seen_row integer[] := ARRAY[]::integer[];
  v_dups     integer;
  v_key      text;
  v_result   jsonb;
  -- per-row scratch
  r_issues   jsonb;
  r_fatal    boolean;
  r_outcome  text;
BEGIN
  -- owners from the dashboard, or a trusted connector job running as app_worker
  IF NOT app.is_trusted_server_role() AND NOT app.can_prepare() THEN
    RAISE EXCEPTION 'only the owner can import data' USING ERRCODE = '42501';
  END IF;
  IF p_kind NOT IN ('customers', 'products', 'invoices') THEN
    RAISE EXCEPTION 'unknown import kind %', p_kind USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'rows must be a JSON array of at most 5000 rows' USING ERRCODE = '22023';
  END IF;

  SELECT timezone, currency INTO v_tz, v_cur FROM public.sellers WHERE id = v_seller;

  -- GR-04: one batch per idempotency key
  SELECT * INTO v_batch FROM public.import_batches WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key FOR UPDATE;
  IF FOUND AND NOT p_force AND v_batch.status <> 'processing' THEN
    RETURN v_batch.summary || jsonb_build_object('reused', true);
  END IF;
  IF FOUND THEN
    DELETE FROM public.import_errors WHERE seller_id = v_seller AND batch_id = v_batch.id;
    UPDATE public.import_batches SET status = 'processing', attempts = attempts + 1, started_at = now(), finished_at = NULL
     WHERE id = v_batch.id RETURNING * INTO v_batch;
  ELSE
    INSERT INTO public.import_batches (seller_id, kind, idempotency_key, status, created_by)
    VALUES (v_seller, p_kind, p_idempotency_key, 'processing', v_user) RETURNING * INTO v_batch;
  END IF;

  -- retention: issue rows older than 90 days are removed
  DELETE FROM public.import_errors WHERE seller_id = v_seller AND created_at < now() - interval '90 days';

  FOR v_row IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_n := v_n + 1;
    BEGIN
      IF p_kind = 'customers' THEN
        SELECT r.key, r.outcome, r.issues, r.fatal INTO v_key, r_outcome, r_issues, r_fatal
          FROM app.import_customer_row(v_seller, v_row, v_seen) r;
      ELSIF p_kind = 'products' THEN
        SELECT r.key, r.outcome, r.issues, r.fatal INTO v_key, r_outcome, r_issues, r_fatal
          FROM app.import_product_row(v_seller, v_row, v_seen, v_cur) r;
      ELSE
        SELECT r.key, r.outcome, r.issues, r.fatal INTO v_key, r_outcome, r_issues, r_fatal
          FROM app.import_invoice_row(v_seller, v_row, v_seen, v_tz, v_cur) r;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      -- one bad row never stops the batch; nothing of it is kept (sub-transaction)
      v_key := NULL; r_outcome := 'error'; r_fatal := true;
      r_issues := jsonb_build_array(jsonb_build_object('severity', 'error', 'code', 'row_rejected_by_database',
                                                       'field', NULL, 'value', left(SQLSTATE || ' ' || SQLERRM, 120)));
    END;
    IF v_key IS NOT NULL THEN v_seen := array_append(v_seen, v_key); v_seen_row := array_append(v_seen_row, v_n); END IF;

    INSERT INTO public.import_errors (seller_id, batch_id, row_number, record_key, severity, code, field, value_preview)
    SELECT v_seller, v_batch.id, v_n, v_key, i ->> 'severity', i ->> 'code', i ->> 'field', i ->> 'value'
      FROM jsonb_array_elements(coalesce(r_issues, '[]'::jsonb)) i;

    v_err  := v_err  + CASE WHEN r_fatal THEN 1 ELSE 0 END;
    v_warn := v_warn + (SELECT count(*) FROM jsonb_array_elements(coalesce(r_issues, '[]'::jsonb)) i WHERE i ->> 'severity' = 'warning');
    v_ins  := v_ins  + CASE WHEN r_outcome = 'inserted' THEN 1 ELSE 0 END;
    v_upd  := v_upd  + CASE WHEN r_outcome = 'updated' THEN 1 ELSE 0 END;
    v_skip := v_skip + CASE WHEN r_outcome = 'skipped' THEN 1 ELSE 0 END;
  END LOOP;

  -- possible duplicates (same mobile, another code), set-based once per batch instead of
  -- one lookup per row (that was quadratic: 2000 rows took ~60 s)
  IF p_kind = 'customers' THEN
    INSERT INTO public.import_errors (seller_id, batch_id, row_number, record_key, severity, code, field, value_preview)
    -- 0073: one index lookup per imported row on the stored normalized phone (idx_customers_seller_phone_norm). The join
    -- before normalized every phone of the store once per batch: under row-level security an index on
    -- app.normalize_phone(phone) cannot be used (the function is not leakproof), a plain text column can.
    -- (OFFSET 0: with ORDER BY code LIMIT 1 alone the planner may walk the code index and test every customer.)
    SELECT v_seller, v_batch.id, k.rn, k.key, 'warning', 'possible_duplicate_customer', 'phone', o.code
      FROM unnest(v_seen, v_seen_row) AS k(key, rn)
      JOIN public.customers c ON c.seller_id = v_seller AND c.code = k.key AND c.phone_norm IS NOT NULL
      CROSS JOIN LATERAL (SELECT d.code FROM (SELECT o.code FROM public.customers o
                                               WHERE o.seller_id = v_seller AND o.phone_norm = c.phone_norm AND o.code <> c.code
                                               OFFSET 0) d
                           ORDER BY d.code LIMIT 1) o
     ORDER BY k.rn;
    GET DIAGNOSTICS v_dups = ROW_COUNT;
    v_warn := v_warn + v_dups;
  END IF;

  v_result := jsonb_build_object('batch_id', v_batch.id, 'kind', p_kind, 'idempotency_key', p_idempotency_key,
    'rows', v_n, 'inserted', v_ins, 'updated', v_upd, 'skipped', v_skip, 'rejected', v_err, 'warnings', v_warn,
    'status', CASE WHEN v_err > 0 THEN 'completed_with_errors' ELSE 'completed' END);
  UPDATE public.import_batches
     SET status = v_result ->> 'status', summary = v_result, finished_at = now()
   WHERE id = v_batch.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$function$;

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
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه کالا و قیمت تعریف می‌کند.' USING ERRCODE = '42501'; END IF;
  -- 0186: the supporter prepares products; the sale price of an existing product and the opening stock (the books) stay the owner's
  IF app.current_seller_role() = 'support' THEN
    IF p_id IS NOT NULL AND EXISTS (SELECT 1 FROM public.products x WHERE x.seller_id = v_seller AND x.id = p_id
                                     AND x.sale_price <> round(app.parse_amount(p ->> 'sale_price'), 0)) THEN
      RAISE EXCEPTION 'تغییر قیمت فروش با مالک فروشگاه است؛ پیشنهادش را به مالک بدهید.' USING ERRCODE = '42501';
    END IF;
    IF coalesce(nullif(p ->> 'stock', '')::integer, 0) > 0 THEN
      RAISE EXCEPTION 'موجودی اولیه را مالک در حسابداری ثبت می‌کند؛ کالا را بدون موجودی ذخیره کنید.' USING ERRCODE = '42501';
    END IF;
  END IF;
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

CREATE OR REPLACE FUNCTION public.quick_product(p_name text, p_sale_price numeric, p_cost_price numeric, p_stock integer, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_name text := btrim(regexp_replace(p_name, '\s+', ' ', 'g')); v_id uuid;
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه کالا و قیمت تعریف می‌کند.' USING ERRCODE = '42501'; END IF;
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

CREATE OR REPLACE FUNCTION public.set_customer_tax_id(p_customer uuid, p_tax_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  UPDATE public.customers SET tax_id = nullif(btrim(p_tax_id), '') WHERE seller_id = v_seller AND id = p_customer AND erased_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, 'tax.customer_set', 'customer', p_customer, NULL, jsonb_build_object('tax_id_set', nullif(btrim(p_tax_id), '') IS NOT NULL));
END
$function$;

CREATE OR REPLACE FUNCTION public.set_product_tax(p_product uuid, p_sstid text, p_vat_rate numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه اطلاعات مالیاتی را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  UPDATE public.products SET tax_sstid = nullif(btrim(p_sstid), ''), vat_rate = p_vat_rate WHERE seller_id = v_seller AND id = p_product;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, 'tax.product_set', 'product', p_product, NULL, jsonb_build_object('sstid', p_sstid, 'vat_rate', p_vat_rate));
END
$function$;

CREATE OR REPLACE FUNCTION public.set_fixed_costs(p_amount numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه هزینه‌های ثابت را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_amount IS NOT NULL AND (p_amount < 0 OR p_amount > 1e13) THEN RAISE EXCEPTION 'مبلغ نامعتبر است.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.analytics_settings (seller_id, monthly_fixed_costs) VALUES (v_seller, round(p_amount))
  ON CONFLICT (seller_id) DO UPDATE SET monthly_fixed_costs = EXCLUDED.monthly_fixed_costs;
END
$function$;

CREATE OR REPLACE FUNCTION public.set_invoice_header(p_address text, p_postal_code text, p_phone text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه سربرگ فاکتور را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.seller_tax_profiles (seller_id, address, postal_code, phone)
  VALUES (v_seller, nullif(btrim(p_address), ''), nullif(btrim(p_postal_code), ''), nullif(btrim(p_phone), ''))
  ON CONFLICT (seller_id) DO UPDATE SET address = EXCLUDED.address, postal_code = EXCLUDED.postal_code, phone = EXCLUDED.phone, updated_at = now();
  PERFORM app.audit_append(v_seller, 'invoice.header_set', 'seller', v_seller, NULL,
    jsonb_build_object('address', nullif(btrim(p_address), ''), 'postal_code', nullif(btrim(p_postal_code), ''), 'phone', nullif(btrim(p_phone), '')));
END
$function$;

CREATE OR REPLACE FUNCTION public.set_message_template(p_type text, p_step integer, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_body text := nullif(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), '');
  v_why text; v_bad text;
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه متن پیام‌ها را تغییر می‌دهد.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM app.message_template_keys() k WHERE k.msg_type = p_type AND k.step = coalesce(p_step, 0)) THEN
    RAISE EXCEPTION 'این نوع پیام وجود ندارد.' USING ERRCODE = '22023';
  END IF;
  IF v_body IS NULL THEN                                        -- back to the app's wording
    DELETE FROM public.message_templates WHERE msg_type = p_type AND step = coalesce(p_step, 0);
    RETURN NULL;
  END IF;
  IF length(v_body) NOT BETWEEN 10 AND 400 THEN RAISE EXCEPTION 'متن پیام باید بین ۱۰ تا ۴۰۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT string_agg(DISTINCT m[1], '، ') INTO v_bad FROM regexp_matches(v_body, '(\{[^}]*\})', 'g') AS m
   WHERE m[1] NOT IN ('{فروشگاه}', '{کالا}', '{رده}', '{نام}', '{referral_code}');
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'این جای‌خالی‌ها شناخته نیستند: %. فقط {فروشگاه}، {کالا}، {رده} و {نام} را به کار ببرید.', v_bad USING ERRCODE = '22023'; END IF;
  IF p_type = 'referral_invite' AND position('{referral_code}' IN v_body) = 0 THEN
    RAISE EXCEPTION 'پیام معرفی باید {referral_code} را داشته باشد تا کد معرفی هر مشتری جایش بنشیند.' USING ERRCODE = '22023';
  END IF;
  v_why := public.validate_campaign_message(v_body, false);
  -- the owner writes free text: also the looser forms («فقط ۲ عدد از این کالا مانده»، «زود بیایید»)
  IF v_why IS NULL AND app.normalize_message(v_body) ~ '(فقط.{0,30}(مونده|مانده|باقی)|زود (بیایید|بیاید|باشید|بجنبید)|تا تموم نشده|تا تمام نشده)' THEN
    v_why := CASE WHEN app.normalize_message(v_body) ~ '(مونده|مانده|باقی|تموم|تمام)' THEN 'unverifiable_scarcity_claim' ELSE 'deadline_without_calendar_event' END;
  END IF;
  IF v_why IS NOT NULL THEN
    RAISE EXCEPTION '%', CASE v_why
      WHEN 'fake_social_proof_or_timer' THEN 'متن ادعایی دارد که نمی‌شود ثابتش کرد (مثل «همه دارند می‌خرند» یا شمارش معکوس). آن را بردارید.'
      WHEN 'unverifiable_scarcity_claim' THEN 'متن ادعای کمبود دارد (مثل «فقط چند عدد مانده»). پیام‌های خودکار نباید کمبود ساختگی بگویند.'
      WHEN 'deadline_without_calendar_event' THEN 'متن مهلت دارد (مثل «فقط تا امروز»). پیام‌های خودکار نباید مهلت ساختگی بگذارند.'
      ELSE 'متن پیام پذیرفته نشد.' END USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.message_templates (seller_id, msg_type, step, body, updated_by)
  VALUES (v_seller, p_type, coalesce(p_step, 0), v_body, app.current_user_id())
  ON CONFLICT (seller_id, msg_type, step) DO UPDATE SET body = EXCLUDED.body, updated_by = EXCLUDED.updated_by;
  RETURN v_body;
END
$function$;

CREATE OR REPLACE FUNCTION public.set_product_replenish_days(p_product uuid, p_days integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.can_prepare() THEN
    RAISE EXCEPTION 'only the owner sets a replenishment cycle' USING ERRCODE = '42501';
  END IF;
  IF p_days IS NOT NULL AND (p_days < 0 OR p_days > 365) THEN
    RAISE EXCEPTION 'replenishment cycle must be 0..365 days' USING ERRCODE = '22023';
  END IF;
  UPDATE public.products SET replenish_days = p_days WHERE seller_id = v_seller AND id = p_product;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'product not found' USING ERRCODE = 'P0002';
  END IF;
END
$function$;

CREATE OR REPLACE FUNCTION public.set_replacement_cost(p_product_id uuid, p_cost numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); r record;
BEGIN
  IF NOT app.can_prepare() THEN
    RAISE EXCEPTION 'only the owner sets a replacement cost' USING ERRCODE = '42501';
  END IF;
  UPDATE public.products SET replacement_cost = p_cost, replacement_cost_at = CASE WHEN p_cost IS NULL THEN NULL ELSE app.acc_today() END
   WHERE seller_id = v_seller AND id = p_product_id
  RETURNING id, cost_price, replacement_cost, decision_cost INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'product not found' USING ERRCODE = 'P0002'; END IF;
  RETURN to_jsonb(r);
END
$function$;

CREATE OR REPLACE FUNCTION public.vip_offer_create(p_pct numeric, p_product_ids uuid[], p_days integer, p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; v_id uuid; r jsonb; qt jsonb; v_ids uuid[];
  v_msg text := btrim(coalesce(p_message, '')); v_today date := (now() AT TIME ZONE 'Asia/Tehran')::date;
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه تخفیف تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN s.max_discount_pct := 30; s.unproven_discount_uplift_pp := 5; END IF;
  IF p_pct IS NULL OR p_pct <= 0 OR p_pct > s.max_discount_pct THEN
    RAISE EXCEPTION 'درصد تخفیف باید بیشتر از صفر و حداکثر % باشد (سقف تنظیمات).', app.fa_number(s.max_discount_pct) USING ERRCODE = '22023';
  END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 30 THEN RAISE EXCEPTION 'مدت پیشنهاد ۱ تا ۳۰ روز است.' USING ERRCODE = '22023'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  v_ids := CASE WHEN cardinality(p_product_ids) > 0 THEN p_product_ids END;
  IF v_ids IS NOT NULL AND (cardinality(v_ids) > 50 OR (SELECT count(*) FROM public.products p WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (v_ids)) <> cardinality(v_ids)) THEN
    RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002';
  END IF;
  -- 0128: the same offer already waits for the owner (a double tap, a second visit): that one, not a second
  SELECT c.id INTO v_id FROM public.campaigns c
   WHERE c.seller_id = v_seller AND (c.inclusion_rules ->> 'offer_all_vip')::boolean IS TRUE AND c.status = 'pending_approval'
     AND c.incentive_discount_pct = p_pct AND c.attribution_window_days = p_days AND c.message = v_msg
     AND (c.inclusion_rules -> 'product_ids') @> coalesce(to_jsonb(v_ids), '[]'::jsonb) AND coalesce(to_jsonb(v_ids), '[]'::jsonb) @> (c.inclusion_rules -> 'product_ids')
   ORDER BY c.created_at LIMIT 1;
  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('campaign_id', v_id, 'status', 'pending_approval', 'duplicate', true,
                              'quote', (SELECT c.risk -> 'vip_offer' FROM public.campaigns c WHERE c.id = v_id));
  END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                incentive_discount_pct, expected_uplift_pct, channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, format('تخفیف مشتریان ویژه: %s٪%s، %s روز', app.fa_number(p_pct), CASE WHEN v_ids IS NULL THEN ' همه کالاها' ELSE ' کالاهای منتخب' END, app.fa_number(p_days)),
          CASE WHEN v_ids IS NULL THEN 'retention' ELSE 'new_arrivals' END, '{"segments": ["VIP"]}'::jsonb,
          jsonb_build_object('offer_all_vip', true, 'source', 'vip_offer', 'product_ids', coalesce(to_jsonb(v_ids), '[]'::jsonb)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'discount', p_pct, s.unproven_discount_uplift_pp, 'sms', 20, p_days, 'net_profit')
  RETURNING id INTO v_id;
  r := public.submit_campaign(v_id);
  -- GR-06 on the whole offer: the VIPs who get it without a message are only cost (kept for the owner either way)
  qt := app.vip_offer_quote(v_seller, v_id, v_today);
  UPDATE public.campaigns SET risk = jsonb_set(coalesce(risk, '{}'), '{vip_offer}', qt) WHERE seller_id = v_seller AND id = v_id;
  IF (r ->> 'accepted')::boolean IS FALSE THEN
    UPDATE public.campaigns SET status = 'cancelled' WHERE seller_id = v_seller AND id = v_id AND status = 'draft';
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', r ->> 'reason', 'quote', qt);
  END IF;
  IF (qt ->> 'expected_delta_net_profit')::numeric <= 0 THEN
    UPDATE public.campaigns SET status = 'cancelled', decision_note = 'non_incremental_profit' WHERE seller_id = v_seller AND id = v_id;
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', 'non_incremental_profit', 'quote', qt);
  END IF;
  RETURN jsonb_build_object('campaign_id', v_id, 'quote', qt) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.add_competitor_site(p_name text, p_address text, p_attestation text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_host   text := lower(regexp_replace(regexp_replace(btrim(coalesce(p_address, '')), '^https?://', ''), '[/?#].*$', ''));
  v_source text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner adds a competitor site' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(coalesce(p_name, ''))) < 2 THEN RAISE EXCEPTION 'name the competitor' USING ERRCODE = '22023'; END IF;
  v_host := regexp_replace(v_host, '^www\.', '');
  v_source := left('w_' || regexp_replace(v_host, '[^a-z0-9]+', '_', 'g'), 31);
  PERFORM public.set_competitor_connector_config(v_source, 'web_page', jsonb_build_object('host', v_host, 'currency', 'auto', 'note', btrim(p_name)), 24);
  PERFORM public.set_competitor_connector(v_source, true, p_attestation, 6);
  RETURN jsonb_build_object('source', v_source, 'host', v_host);
END
$function$;

CREATE OR REPLACE FUNCTION public.apply_business_profile(p_profile jsonb, p_apply_preset boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  v_industry text := p_profile ->> 'industry_key';
  v_cycle    text := p_profile ->> 'purchase_cycle';
  v_inv      boolean := coalesce((p_profile ->> 'has_inventory')::boolean, true);
  v_preset   jsonb;
  v_before   jsonb;
  v_after    jsonb;
  v_changes  jsonb := '[]'::jsonb;
  k          text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sets the business profile' USING ERRCODE = '42501';
  END IF;
  v_cycle := coalesce(v_cycle, app.industry_default_cycle(v_industry));
  INSERT INTO public.business_profiles (seller_id, industry_key, sales_channels, purchase_cycle, avg_ticket, has_inventory, customer_type, seasonal)
  VALUES (v_seller, v_industry,
          coalesce(ARRAY(SELECT jsonb_array_elements_text(p_profile -> 'sales_channels')), '{}'),
          v_cycle, (p_profile ->> 'avg_ticket')::numeric, v_inv,
          coalesce(p_profile ->> 'customer_type', 'consumer'), coalesce((p_profile ->> 'seasonal')::boolean, false))
  ON CONFLICT (seller_id) DO UPDATE
    SET industry_key = EXCLUDED.industry_key, sales_channels = EXCLUDED.sales_channels, purchase_cycle = EXCLUDED.purchase_cycle,
        avg_ticket = EXCLUDED.avg_ticket, has_inventory = EXCLUDED.has_inventory, customer_type = EXCLUDED.customer_type,
        seasonal = EXCLUDED.seasonal;

  IF p_apply_preset THEN
    v_preset := app.industry_preset(v_industry, v_cycle);
    IF NOT v_inv THEN v_preset := v_preset - 'dead_stock_days' - 'velocity_window_days' - 'restock_cover_days'; END IF;
    INSERT INTO public.analytics_settings (seller_id) VALUES (v_seller) ON CONFLICT (seller_id) DO NOTHING;
    SELECT to_jsonb(a) INTO v_before FROM public.analytics_settings a WHERE a.seller_id = v_seller;
    UPDATE public.analytics_settings a SET
      r_recent_days        = coalesce((v_preset ->> 'r_recent_days')::int, a.r_recent_days),
      r_at_risk_days       = coalesce((v_preset ->> 'r_at_risk_days')::int, a.r_at_risk_days),
      r_churned_days       = coalesce((v_preset ->> 'r_churned_days')::int, a.r_churned_days),
      rfm_window_days      = coalesce((v_preset ->> 'rfm_window_days')::int, a.rfm_window_days),
      f_high               = coalesce((v_preset ->> 'f_high')::int, a.f_high),
      dead_stock_days      = coalesce((v_preset ->> 'dead_stock_days')::int, a.dead_stock_days),
      velocity_window_days = coalesce((v_preset ->> 'velocity_window_days')::int, a.velocity_window_days),
      restock_cover_days   = coalesce((v_preset ->> 'restock_cover_days')::int, a.restock_cover_days),
      mb_window_days       = coalesce((v_preset ->> 'mb_window_days')::int, a.mb_window_days)
    WHERE a.seller_id = v_seller
    RETURNING to_jsonb(a) INTO v_after;
    FOR k IN SELECT jsonb_object_keys(v_preset) ORDER BY 1 LOOP
      IF v_before -> k IS DISTINCT FROM v_after -> k THEN
        v_changes := v_changes || jsonb_build_object('param', k, 'from', v_before -> k, 'to', v_after -> k);
      END IF;
    END LOOP;
    UPDATE public.business_profiles SET preset_applied_at = now() WHERE seller_id = v_seller;
  END IF;

  RETURN jsonb_build_object(
    'profile', (SELECT to_jsonb(p) - 'seller_id' FROM public.business_profiles p WHERE p.seller_id = v_seller),
    'preset', CASE WHEN p_apply_preset THEN v_preset END,
    'changes', v_changes);
END
$function$;

CREATE OR REPLACE FUNCTION public.clear_sms_undeliverable(p_customer_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner clears an undeliverable mark' USING ERRCODE = '42501';
  END IF;
  UPDATE public.customers SET sms_undeliverable_at = NULL, sms_undeliverable_reason = NULL
   WHERE seller_id = v_seller AND id = p_customer_id AND sms_undeliverable_at IS NOT NULL;
  RETURN FOUND;
END
$function$;

CREATE OR REPLACE FUNCTION public.import_batch(p_kind text, p_idempotency_key text, p_rows jsonb, p_force boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  v_user     uuid := app.current_user_id();
  v_tz       text;
  v_cur      text;
  v_batch    public.import_batches%ROWTYPE;
  v_row      jsonb;
  v_n        integer := 0;
  v_ins      integer := 0;
  v_upd      integer := 0;
  v_skip     integer := 0;
  v_err      integer := 0;
  v_warn     integer := 0;
  v_seen     text[] := ARRAY[]::text[];
  v_seen_row integer[] := ARRAY[]::integer[];
  v_dups     integer;
  v_key      text;
  v_result   jsonb;
  -- per-row scratch
  r_issues   jsonb;
  r_fatal    boolean;
  r_outcome  text;
BEGIN
  -- owners from the dashboard, or a trusted connector job running as app_worker
  IF NOT app.is_trusted_server_role() AND coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can import data' USING ERRCODE = '42501';
  END IF;
  IF p_kind NOT IN ('customers', 'products', 'invoices') THEN
    RAISE EXCEPTION 'unknown import kind %', p_kind USING ERRCODE = '22023';
  END IF;
  IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'rows must be a JSON array of at most 5000 rows' USING ERRCODE = '22023';
  END IF;

  SELECT timezone, currency INTO v_tz, v_cur FROM public.sellers WHERE id = v_seller;

  -- GR-04: one batch per idempotency key
  SELECT * INTO v_batch FROM public.import_batches WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key FOR UPDATE;
  IF FOUND AND NOT p_force AND v_batch.status <> 'processing' THEN
    RETURN v_batch.summary || jsonb_build_object('reused', true);
  END IF;
  IF FOUND THEN
    DELETE FROM public.import_errors WHERE seller_id = v_seller AND batch_id = v_batch.id;
    UPDATE public.import_batches SET status = 'processing', attempts = attempts + 1, started_at = now(), finished_at = NULL
     WHERE id = v_batch.id RETURNING * INTO v_batch;
  ELSE
    INSERT INTO public.import_batches (seller_id, kind, idempotency_key, status, created_by)
    VALUES (v_seller, p_kind, p_idempotency_key, 'processing', v_user) RETURNING * INTO v_batch;
  END IF;

  -- retention: issue rows older than 90 days are removed
  DELETE FROM public.import_errors WHERE seller_id = v_seller AND created_at < now() - interval '90 days';

  FOR v_row IN SELECT value FROM jsonb_array_elements(p_rows) LOOP
    v_n := v_n + 1;
    BEGIN
      IF p_kind = 'customers' THEN
        SELECT r.key, r.outcome, r.issues, r.fatal INTO v_key, r_outcome, r_issues, r_fatal
          FROM app.import_customer_row(v_seller, v_row, v_seen) r;
      ELSIF p_kind = 'products' THEN
        SELECT r.key, r.outcome, r.issues, r.fatal INTO v_key, r_outcome, r_issues, r_fatal
          FROM app.import_product_row(v_seller, v_row, v_seen, v_cur) r;
      ELSE
        SELECT r.key, r.outcome, r.issues, r.fatal INTO v_key, r_outcome, r_issues, r_fatal
          FROM app.import_invoice_row(v_seller, v_row, v_seen, v_tz, v_cur) r;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      -- one bad row never stops the batch; nothing of it is kept (sub-transaction)
      v_key := NULL; r_outcome := 'error'; r_fatal := true;
      r_issues := jsonb_build_array(jsonb_build_object('severity', 'error', 'code', 'row_rejected_by_database',
                                                       'field', NULL, 'value', left(SQLSTATE || ' ' || SQLERRM, 120)));
    END;
    IF v_key IS NOT NULL THEN v_seen := array_append(v_seen, v_key); v_seen_row := array_append(v_seen_row, v_n); END IF;

    INSERT INTO public.import_errors (seller_id, batch_id, row_number, record_key, severity, code, field, value_preview)
    SELECT v_seller, v_batch.id, v_n, v_key, i ->> 'severity', i ->> 'code', i ->> 'field', i ->> 'value'
      FROM jsonb_array_elements(coalesce(r_issues, '[]'::jsonb)) i;

    v_err  := v_err  + CASE WHEN r_fatal THEN 1 ELSE 0 END;
    v_warn := v_warn + (SELECT count(*) FROM jsonb_array_elements(coalesce(r_issues, '[]'::jsonb)) i WHERE i ->> 'severity' = 'warning');
    v_ins  := v_ins  + CASE WHEN r_outcome = 'inserted' THEN 1 ELSE 0 END;
    v_upd  := v_upd  + CASE WHEN r_outcome = 'updated' THEN 1 ELSE 0 END;
    v_skip := v_skip + CASE WHEN r_outcome = 'skipped' THEN 1 ELSE 0 END;
  END LOOP;

  -- possible duplicates (same mobile, another code), set-based once per batch instead of
  -- one lookup per row (that was quadratic: 2000 rows took ~60 s)
  IF p_kind = 'customers' THEN
    INSERT INTO public.import_errors (seller_id, batch_id, row_number, record_key, severity, code, field, value_preview)
    -- 0073: one index lookup per imported row on the stored normalized phone (idx_customers_seller_phone_norm). The join
    -- before normalized every phone of the store once per batch: under row-level security an index on
    -- app.normalize_phone(phone) cannot be used (the function is not leakproof), a plain text column can.
    -- (OFFSET 0: with ORDER BY code LIMIT 1 alone the planner may walk the code index and test every customer.)
    SELECT v_seller, v_batch.id, k.rn, k.key, 'warning', 'possible_duplicate_customer', 'phone', o.code
      FROM unnest(v_seen, v_seen_row) AS k(key, rn)
      JOIN public.customers c ON c.seller_id = v_seller AND c.code = k.key AND c.phone_norm IS NOT NULL
      CROSS JOIN LATERAL (SELECT d.code FROM (SELECT o.code FROM public.customers o
                                               WHERE o.seller_id = v_seller AND o.phone_norm = c.phone_norm AND o.code <> c.code
                                               OFFSET 0) d
                           ORDER BY d.code LIMIT 1) o
     ORDER BY k.rn;
    GET DIAGNOSTICS v_dups = ROW_COUNT;
    v_warn := v_warn + v_dups;
  END IF;

  v_result := jsonb_build_object('batch_id', v_batch.id, 'kind', p_kind, 'idempotency_key', p_idempotency_key,
    'rows', v_n, 'inserted', v_ins, 'updated', v_upd, 'skipped', v_skip, 'rejected', v_err, 'warnings', v_warn,
    'status', CASE WHEN v_err > 0 THEN 'completed_with_errors' ELSE 'completed' END);
  UPDATE public.import_batches
     SET status = v_result ->> 'status', summary = v_result, finished_at = now()
   WHERE id = v_batch.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$function$;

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

CREATE OR REPLACE FUNCTION public.set_fixed_costs(p_amount numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه هزینه‌های ثابت را ثبت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_amount IS NOT NULL AND (p_amount < 0 OR p_amount > 1e13) THEN RAISE EXCEPTION 'مبلغ نامعتبر است.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.analytics_settings (seller_id, monthly_fixed_costs) VALUES (v_seller, round(p_amount))
  ON CONFLICT (seller_id) DO UPDATE SET monthly_fixed_costs = EXCLUDED.monthly_fixed_costs;
END
$function$;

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

CREATE OR REPLACE FUNCTION public.set_message_template(p_type text, p_step integer, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_body text := nullif(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), '');
  v_why text; v_bad text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه متن پیام‌ها را تغییر می‌دهد.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM app.message_template_keys() k WHERE k.msg_type = p_type AND k.step = coalesce(p_step, 0)) THEN
    RAISE EXCEPTION 'این نوع پیام وجود ندارد.' USING ERRCODE = '22023';
  END IF;
  IF v_body IS NULL THEN                                        -- back to the app's wording
    DELETE FROM public.message_templates WHERE msg_type = p_type AND step = coalesce(p_step, 0);
    RETURN NULL;
  END IF;
  IF length(v_body) NOT BETWEEN 10 AND 400 THEN RAISE EXCEPTION 'متن پیام باید بین ۱۰ تا ۴۰۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT string_agg(DISTINCT m[1], '، ') INTO v_bad FROM regexp_matches(v_body, '(\{[^}]*\})', 'g') AS m
   WHERE m[1] NOT IN ('{فروشگاه}', '{کالا}', '{رده}', '{نام}', '{referral_code}');
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'این جای‌خالی‌ها شناخته نیستند: %. فقط {فروشگاه}، {کالا}، {رده} و {نام} را به کار ببرید.', v_bad USING ERRCODE = '22023'; END IF;
  IF p_type = 'referral_invite' AND position('{referral_code}' IN v_body) = 0 THEN
    RAISE EXCEPTION 'پیام معرفی باید {referral_code} را داشته باشد تا کد معرفی هر مشتری جایش بنشیند.' USING ERRCODE = '22023';
  END IF;
  v_why := public.validate_campaign_message(v_body, false);
  -- the owner writes free text: also the looser forms («فقط ۲ عدد از این کالا مانده»، «زود بیایید»)
  IF v_why IS NULL AND app.normalize_message(v_body) ~ '(فقط.{0,30}(مونده|مانده|باقی)|زود (بیایید|بیاید|باشید|بجنبید)|تا تموم نشده|تا تمام نشده)' THEN
    v_why := CASE WHEN app.normalize_message(v_body) ~ '(مونده|مانده|باقی|تموم|تمام)' THEN 'unverifiable_scarcity_claim' ELSE 'deadline_without_calendar_event' END;
  END IF;
  IF v_why IS NOT NULL THEN
    RAISE EXCEPTION '%', CASE v_why
      WHEN 'fake_social_proof_or_timer' THEN 'متن ادعایی دارد که نمی‌شود ثابتش کرد (مثل «همه دارند می‌خرند» یا شمارش معکوس). آن را بردارید.'
      WHEN 'unverifiable_scarcity_claim' THEN 'متن ادعای کمبود دارد (مثل «فقط چند عدد مانده»). پیام‌های خودکار نباید کمبود ساختگی بگویند.'
      WHEN 'deadline_without_calendar_event' THEN 'متن مهلت دارد (مثل «فقط تا امروز»). پیام‌های خودکار نباید مهلت ساختگی بگذارند.'
      ELSE 'متن پیام پذیرفته نشد.' END USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.message_templates (seller_id, msg_type, step, body, updated_by)
  VALUES (v_seller, p_type, coalesce(p_step, 0), v_body, app.current_user_id())
  ON CONFLICT (seller_id, msg_type, step) DO UPDATE SET body = EXCLUDED.body, updated_by = EXCLUDED.updated_by;
  RETURN v_body;
END
$function$;

CREATE OR REPLACE FUNCTION public.set_product_replenish_days(p_product uuid, p_days integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  IF (SELECT app.current_seller_role()) IS DISTINCT FROM 'owner' THEN
    RAISE EXCEPTION 'only the owner sets a replenishment cycle' USING ERRCODE = '42501';
  END IF;
  IF p_days IS NOT NULL AND (p_days < 0 OR p_days > 365) THEN
    RAISE EXCEPTION 'replenishment cycle must be 0..365 days' USING ERRCODE = '22023';
  END IF;
  UPDATE public.products SET replenish_days = p_days WHERE seller_id = v_seller AND id = p_product;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'product not found' USING ERRCODE = 'P0002';
  END IF;
END
$function$;

CREATE OR REPLACE FUNCTION public.set_replacement_cost(p_product_id uuid, p_cost numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); r record;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sets a replacement cost' USING ERRCODE = '42501';
  END IF;
  UPDATE public.products SET replacement_cost = p_cost, replacement_cost_at = CASE WHEN p_cost IS NULL THEN NULL ELSE app.acc_today() END
   WHERE seller_id = v_seller AND id = p_product_id
  RETURNING id, cost_price, replacement_cost, decision_cost INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'product not found' USING ERRCODE = 'P0002'; END IF;
  RETURN to_jsonb(r);
END
$function$;

CREATE OR REPLACE FUNCTION public.vip_offer_create(p_pct numeric, p_product_ids uuid[], p_days integer, p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; v_id uuid; r jsonb; qt jsonb; v_ids uuid[];
  v_msg text := btrim(coalesce(p_message, '')); v_today date := (now() AT TIME ZONE 'Asia/Tehran')::date;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه تخفیف تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN s.max_discount_pct := 30; s.unproven_discount_uplift_pp := 5; END IF;
  IF p_pct IS NULL OR p_pct <= 0 OR p_pct > s.max_discount_pct THEN
    RAISE EXCEPTION 'درصد تخفیف باید بیشتر از صفر و حداکثر % باشد (سقف تنظیمات).', app.fa_number(s.max_discount_pct) USING ERRCODE = '22023';
  END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 30 THEN RAISE EXCEPTION 'مدت پیشنهاد ۱ تا ۳۰ روز است.' USING ERRCODE = '22023'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  v_ids := CASE WHEN cardinality(p_product_ids) > 0 THEN p_product_ids END;
  IF v_ids IS NOT NULL AND (cardinality(v_ids) > 50 OR (SELECT count(*) FROM public.products p WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (v_ids)) <> cardinality(v_ids)) THEN
    RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002';
  END IF;
  -- 0128: the same offer already waits for the owner (a double tap, a second visit): that one, not a second
  SELECT c.id INTO v_id FROM public.campaigns c
   WHERE c.seller_id = v_seller AND (c.inclusion_rules ->> 'offer_all_vip')::boolean IS TRUE AND c.status = 'pending_approval'
     AND c.incentive_discount_pct = p_pct AND c.attribution_window_days = p_days AND c.message = v_msg
     AND (c.inclusion_rules -> 'product_ids') @> coalesce(to_jsonb(v_ids), '[]'::jsonb) AND coalesce(to_jsonb(v_ids), '[]'::jsonb) @> (c.inclusion_rules -> 'product_ids')
   ORDER BY c.created_at LIMIT 1;
  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('campaign_id', v_id, 'status', 'pending_approval', 'duplicate', true,
                              'quote', (SELECT c.risk -> 'vip_offer' FROM public.campaigns c WHERE c.id = v_id));
  END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                incentive_discount_pct, expected_uplift_pct, channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, format('تخفیف مشتریان ویژه: %s٪%s، %s روز', app.fa_number(p_pct), CASE WHEN v_ids IS NULL THEN ' همه کالاها' ELSE ' کالاهای منتخب' END, app.fa_number(p_days)),
          CASE WHEN v_ids IS NULL THEN 'retention' ELSE 'new_arrivals' END, '{"segments": ["VIP"]}'::jsonb,
          jsonb_build_object('offer_all_vip', true, 'source', 'vip_offer', 'product_ids', coalesce(to_jsonb(v_ids), '[]'::jsonb)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'discount', p_pct, s.unproven_discount_uplift_pp, 'sms', 20, p_days, 'net_profit')
  RETURNING id INTO v_id;
  r := public.submit_campaign(v_id);
  -- GR-06 on the whole offer: the VIPs who get it without a message are only cost (kept for the owner either way)
  qt := app.vip_offer_quote(v_seller, v_id, v_today);
  UPDATE public.campaigns SET risk = jsonb_set(coalesce(risk, '{}'), '{vip_offer}', qt) WHERE seller_id = v_seller AND id = v_id;
  IF (r ->> 'accepted')::boolean IS FALSE THEN
    UPDATE public.campaigns SET status = 'cancelled' WHERE seller_id = v_seller AND id = v_id AND status = 'draft';
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', r ->> 'reason', 'quote', qt);
  END IF;
  IF (qt ->> 'expected_delta_net_profit')::numeric <= 0 THEN
    UPDATE public.campaigns SET status = 'cancelled', decision_note = 'non_incremental_profit' WHERE seller_id = v_seller AND id = v_id;
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', 'non_incremental_profit', 'quote', qt);
  END IF;
  RETURN jsonb_build_object('campaign_id', v_id, 'quote', qt) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;

DROP FUNCTION IF EXISTS app.can_prepare();
