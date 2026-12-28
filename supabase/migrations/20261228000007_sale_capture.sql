-- +migrate Up
CREATE OR REPLACE FUNCTION public.acc_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_key text := 'sale:' || coalesce(p ->> 'idempotency_key', ''); v_date date := app.acc_date(p);
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; x jsonb; pr public.products%ROWTYPE;
  v_q integer; v_price numeric; v_idisc numeric; v_sub numeric := 0; v_ldisc numeric := 0; v_cogs numeric := 0; v_profit numeric := 0;
  v_disc numeric := app.acc_amount(p, 'discount_amount'); v_ship numeric := app.acc_amount(p, 'shipping'); v_tax numeric := app.acc_amount(p, 'tax');
  v_goods numeric; v_total numeric; pay record; v_due numeric; v_no integer; v_number text; v_inv uuid; v_entry uuid; v_at timestamptz;
  v_items jsonb := '[]';
BEGIN
  IF length(v_key) < 12 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  -- All entry points serialize the same tenant/invoice key, including offline replays.
  PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text || ':' || (p->>'idempotency_key'),0));
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT i.id, i.order_number, i.total_amount INTO v_inv, v_number, v_total
    FROM public.acc_entries e JOIN public.invoices i ON i.seller_id = e.seller_id AND i.id = e.source_id
   WHERE e.seller_id = v_seller AND e.idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'total', v_total, 'reused', true); END IF;
  IF v_cust IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN
    RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002';
  END IF;
  IF jsonb_array_length(coalesce(p -> 'items', '[]')) = 0 THEN RAISE EXCEPTION 'an invoice needs at least one item' USING ERRCODE = '22023'; END IF;
  -- 0063: lock the products (in a fixed order) before reading their stock and average cost
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(p -> 'items') li) ORDER BY id FOR UPDATE;
  FOR x IN SELECT value FROM jsonb_array_elements(p -> 'items') LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_idisc := app.acc_amount(x, 'discount_amount');
    IF v_q IS NULL OR v_q <= 0 THEN RAISE EXCEPTION 'quantity must be a positive whole number' USING ERRCODE = '22023'; END IF;
    IF v_price < 0 OR v_idisc > v_q * v_price THEN RAISE EXCEPTION 'invalid price or discount for %', pr.name USING ERRCODE = '22023'; END IF;
    v_sub := v_sub + v_q * v_price; v_ldisc := v_ldisc + v_idisc;
    v_cogs := v_cogs + v_q * pr.cost_price;
    v_profit := v_profit + v_q * v_price - v_idisc - v_q * pr.cost_price;
    v_items := v_items || jsonb_build_object('product_id', pr.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', pr.cost_price);
  END LOOP;
  IF v_ldisc + v_disc > (SELECT max_discount_per_invoice FROM public.loyalty_programs WHERE seller_id = v_seller) THEN
    RAISE EXCEPTION 'مجموع تخفیف از سقف تعیین‌شده برای هر فاکتور بیشتر است.' USING ERRCODE = '23514';
  END IF;
  v_goods := v_sub - v_ldisc - v_disc;
  IF v_goods < 0 THEN RAISE EXCEPTION 'the discount is larger than the goods' USING ERRCODE = '22023'; END IF;
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'debit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the invoice total (enter the change as less)' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;
  IF v_due > 0 AND v_cust IS NULL THEN RAISE EXCEPTION 'a sale on credit needs a customer' USING ERRCODE = '22023'; END IF;
  -- 0112: cash-only customers buy on account only when the owner records the sale
  IF v_due > 0 AND coalesce(app.current_seller_role(), '') <> 'owner'
     AND EXISTS (SELECT 1 FROM public.customers c WHERE c.seller_id = v_seller AND c.id = v_cust AND c.cash_only) THEN
    RAISE EXCEPTION 'this customer is cash only: no sale on account' USING ERRCODE = '22023';
  END IF;

  LOOP   -- invoice number S-000001.. (skips a number an import already used)
    v_no := app.acc_next_no(v_seller, 'sale');
    v_number := 'S-' || lpad(v_no::text, 6, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND order_number = v_number);
  END LOOP;
  IF p->>'captured_at' IS NOT NULL THEN
    v_at := (p->>'captured_at')::timestamptz;
    IF NOT isfinite(v_at) OR v_at > now()+interval '5 minutes'
       OR (v_at AT TIME ZONE app.business_tz())::date IS DISTINCT FROM v_date THEN
      RAISE EXCEPTION 'زمان ثبت با تاریخ فاکتور سازگار نیست.' USING ERRCODE='22023';
    END IF;
  ELSE
    v_at := CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END;
  END IF;
  PERFORM set_config('app.acc_posting', 'on', true);
  INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount,
                               total_amount, net_profit, purchased_at)
  VALUES (v_seller, v_cust, v_number, 'completed', v_sub, v_ldisc + v_disc, v_ship, v_tax, v_total, v_profit - v_disc, v_at)
  RETURNING id INTO v_inv;
  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT v_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric, (i ->> 'cost')::numeric,
         (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;
  INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
  SELECT v_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'accounting', v_inv
  FROM jsonb_array_elements(v_items) i;
  v_entry := app.acc_post(v_seller, 'sale', v_date, 'فاکتور فروش ' || v_number || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''),
    'invoice', v_inv,
    pay.lines || jsonb_build_array(
      jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', v_due, 'customer_id', v_cust),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'sales'), 'credit', v_goods),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'shipping_income'), 'credit', v_ship),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'tax_payable'), 'credit', v_tax),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'cogs'), 'debit', round(v_cogs, 0)),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', round(v_cogs, 0))),
    v_key);
  UPDATE public.invoices SET posted_entry_id = v_entry WHERE seller_id = v_seller AND id = v_inv;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'entry_id', v_entry, 'total', v_total,
                            'paid', pay.total, 'due', v_due, 'cost_of_goods', round(v_cogs, 0), 'reused', false);
END $function$;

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
  v_items jsonb := '[]'::jsonb; v_price numeric; v_off record; v_line_disc numeric; v_redeem jsonb := '[]'::jsonb;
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
  -- 0125: a VIP customer with an approved VIP offer gets its discount on the products it covers, worked out here (never
  -- typed at the till); the redemption is recorded with the invoice below
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_line_disc := 0;
    IF v_cust IS NOT NULL THEN
      SELECT o.campaign_id, o.pct INTO v_off FROM app.vip_offers_for(v_seller, v_cust, now()) o
       WHERE o.product_ids IS NULL OR pr.id = ANY (o.product_ids) ORDER BY o.pct DESC LIMIT 1;
      IF FOUND THEN
        v_line_disc := round(coalesce(v_q, 0) * v_price * v_off.pct / 100, 0);
        v_redeem := v_redeem || jsonb_build_object('campaign_id', v_off.campaign_id, 'discount', v_line_disc);
      END IF;
    END IF;
    v_items := v_items || (x || jsonb_build_object('discount_amount', v_line_disc));
    v_total := v_total + coalesce(v_q, 0) * v_price - v_line_disc;
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', v_items, 'date', p->>'date', 'captured_at', p->>'captured_at',
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  -- one row per offer used on this invoice (a repeated call with the same key reuses the invoice and adds nothing)
  IF NOT coalesce((r ->> 'reused')::boolean, false) THEN
    INSERT INTO public.vip_offer_redemptions (seller_id, campaign_id, invoice_id, customer_id, discount_amount)
    SELECT v_seller, (e ->> 'campaign_id')::uuid, (r ->> 'invoice_id')::uuid, v_cust, sum((e ->> 'discount')::numeric)
    FROM jsonb_array_elements(v_redeem) e GROUP BY 2 HAVING sum((e ->> 'discount')::numeric) > 0;
  END IF;
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending,
                                 'vip_discount', (SELECT coalesce(sum((e ->> 'discount')::numeric), 0) FROM jsonb_array_elements(v_redeem) e));
END
$function$;

-- +migrate Down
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
  v_items jsonb := '[]'::jsonb; v_price numeric; v_off record; v_line_disc numeric; v_redeem jsonb := '[]'::jsonb;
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
  -- 0125: a VIP customer with an approved VIP offer gets its discount on the products it covers, worked out here (never
  -- typed at the till); the redemption is recorded with the invoice below
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_line_disc := 0;
    IF v_cust IS NOT NULL THEN
      SELECT o.campaign_id, o.pct INTO v_off FROM app.vip_offers_for(v_seller, v_cust, now()) o
       WHERE o.product_ids IS NULL OR pr.id = ANY (o.product_ids) ORDER BY o.pct DESC LIMIT 1;
      IF FOUND THEN
        v_line_disc := round(coalesce(v_q, 0) * v_price * v_off.pct / 100, 0);
        v_redeem := v_redeem || jsonb_build_object('campaign_id', v_off.campaign_id, 'discount', v_line_disc);
      END IF;
    END IF;
    v_items := v_items || (x || jsonb_build_object('discount_amount', v_line_disc));
    v_total := v_total + coalesce(v_q, 0) * v_price - v_line_disc;
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', v_items, 'date', p->>'date',
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  -- one row per offer used on this invoice (a repeated call with the same key reuses the invoice and adds nothing)
  IF NOT coalesce((r ->> 'reused')::boolean, false) THEN
    INSERT INTO public.vip_offer_redemptions (seller_id, campaign_id, invoice_id, customer_id, discount_amount)
    SELECT v_seller, (e ->> 'campaign_id')::uuid, (r ->> 'invoice_id')::uuid, v_cust, sum((e ->> 'discount')::numeric)
    FROM jsonb_array_elements(v_redeem) e GROUP BY 2 HAVING sum((e ->> 'discount')::numeric) > 0;
  END IF;
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending,
                                 'vip_discount', (SELECT coalesce(sum((e ->> 'discount')::numeric), 0) FROM jsonb_array_elements(v_redeem) e));
END
$function$;

CREATE OR REPLACE FUNCTION public.acc_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_key text := 'sale:' || coalesce(p ->> 'idempotency_key', ''); v_date date := app.acc_date(p);
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; x jsonb; pr public.products%ROWTYPE;
  v_q integer; v_price numeric; v_idisc numeric; v_sub numeric := 0; v_ldisc numeric := 0; v_cogs numeric := 0; v_profit numeric := 0;
  v_disc numeric := app.acc_amount(p, 'discount_amount'); v_ship numeric := app.acc_amount(p, 'shipping'); v_tax numeric := app.acc_amount(p, 'tax');
  v_goods numeric; v_total numeric; pay record; v_due numeric; v_no integer; v_number text; v_inv uuid; v_entry uuid; v_at timestamptz;
  v_items jsonb := '[]';
BEGIN
  IF length(v_key) < 12 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT i.id, i.order_number, i.total_amount INTO v_inv, v_number, v_total
    FROM public.acc_entries e JOIN public.invoices i ON i.seller_id = e.seller_id AND i.id = e.source_id
   WHERE e.seller_id = v_seller AND e.idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'total', v_total, 'reused', true); END IF;
  IF v_cust IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN
    RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002';
  END IF;
  IF jsonb_array_length(coalesce(p -> 'items', '[]')) = 0 THEN RAISE EXCEPTION 'an invoice needs at least one item' USING ERRCODE = '22023'; END IF;
  -- 0063: lock the products (in a fixed order) before reading their stock and average cost
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(p -> 'items') li) ORDER BY id FOR UPDATE;
  FOR x IN SELECT value FROM jsonb_array_elements(p -> 'items') LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_idisc := app.acc_amount(x, 'discount_amount');
    IF v_q IS NULL OR v_q <= 0 THEN RAISE EXCEPTION 'quantity must be a positive whole number' USING ERRCODE = '22023'; END IF;
    IF v_price < 0 OR v_idisc > v_q * v_price THEN RAISE EXCEPTION 'invalid price or discount for %', pr.name USING ERRCODE = '22023'; END IF;
    v_sub := v_sub + v_q * v_price; v_ldisc := v_ldisc + v_idisc;
    v_cogs := v_cogs + v_q * pr.cost_price;
    v_profit := v_profit + v_q * v_price - v_idisc - v_q * pr.cost_price;
    v_items := v_items || jsonb_build_object('product_id', pr.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', pr.cost_price);
  END LOOP;
  IF v_ldisc + v_disc > (SELECT max_discount_per_invoice FROM public.loyalty_programs WHERE seller_id = v_seller) THEN
    RAISE EXCEPTION 'مجموع تخفیف از سقف تعیین‌شده برای هر فاکتور بیشتر است.' USING ERRCODE = '23514';
  END IF;
  v_goods := v_sub - v_ldisc - v_disc;
  IF v_goods < 0 THEN RAISE EXCEPTION 'the discount is larger than the goods' USING ERRCODE = '22023'; END IF;
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'debit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the invoice total (enter the change as less)' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;
  IF v_due > 0 AND v_cust IS NULL THEN RAISE EXCEPTION 'a sale on credit needs a customer' USING ERRCODE = '22023'; END IF;
  -- 0112: cash-only customers buy on account only when the owner records the sale
  IF v_due > 0 AND coalesce(app.current_seller_role(), '') <> 'owner'
     AND EXISTS (SELECT 1 FROM public.customers c WHERE c.seller_id = v_seller AND c.id = v_cust AND c.cash_only) THEN
    RAISE EXCEPTION 'this customer is cash only: no sale on account' USING ERRCODE = '22023';
  END IF;

  LOOP   -- invoice number S-000001.. (skips a number an import already used)
    v_no := app.acc_next_no(v_seller, 'sale');
    v_number := 'S-' || lpad(v_no::text, 6, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND order_number = v_number);
  END LOOP;
  v_at := CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END;
  PERFORM set_config('app.acc_posting', 'on', true);
  INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount,
                               total_amount, net_profit, purchased_at)
  VALUES (v_seller, v_cust, v_number, 'completed', v_sub, v_ldisc + v_disc, v_ship, v_tax, v_total, v_profit - v_disc, v_at)
  RETURNING id INTO v_inv;
  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT v_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric, (i ->> 'cost')::numeric,
         (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;
  INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
  SELECT v_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'accounting', v_inv
  FROM jsonb_array_elements(v_items) i;
  v_entry := app.acc_post(v_seller, 'sale', v_date, 'فاکتور فروش ' || v_number || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''),
    'invoice', v_inv,
    pay.lines || jsonb_build_array(
      jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', v_due, 'customer_id', v_cust),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'sales'), 'credit', v_goods),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'shipping_income'), 'credit', v_ship),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'tax_payable'), 'credit', v_tax),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'cogs'), 'debit', round(v_cogs, 0)),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', round(v_cogs, 0))),
    v_key);
  UPDATE public.invoices SET posted_entry_id = v_entry WHERE seller_id = v_seller AND id = v_inv;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'entry_id', v_entry, 'total', v_total,
                            'paid', pay.total, 'due', v_due, 'cost_of_goods', round(v_cogs, 0), 'reused', false);
END $function$;
