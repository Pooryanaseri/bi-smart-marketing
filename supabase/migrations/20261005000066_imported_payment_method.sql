-- =============================================================================
-- 20261005000066_imported_payment_method
-- How an imported order was paid. Until now every imported sale waited on the
-- gateway clearing account (1107), also cash on delivery, which the gateway
-- never pays: the courier (or the post) collects it and hands it over.
-- - invoices.payment_method: 'online' | 'cod' | NULL (unknown = as before).
--   Import rows (shop, generic connector, CSV column «روش پرداخت») may carry
--   it; Persian and English spellings are understood; an unknown value is a
--   warning, never an error. A later delivery without it keeps the old value.
-- - Imported COD sale: Dr 1108 «طلب از پیک و پست (پرداخت در محل)» instead of
--   1107; the owner transfers it to the till or the bank when the courier pays.
--   COD joins the fingerprint only when set, so other orders are not touched;
--   a payment method changed later reverses and rebooks the order.
-- Down: refused while invoices carry a payment method (unless
--   --allow-data-loss); old functions back, column dropped; 1108 stays.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.invoices ADD COLUMN payment_method text CHECK (payment_method IN ('online', 'cod'));

-- what the courier collected and still owes (created on first use)
CREATE FUNCTION app.acc_cod_account(p_seller uuid) RETURNS uuid LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO public.acc_accounts (seller_id, code, name, type, kind, is_system)
  VALUES (p_seller, '1108', 'طلب از پیک و پست (پرداخت در محل)', 'asset', 'bank', true)
  ON CONFLICT (seller_id, code) DO NOTHING;
  SELECT id FROM public.acc_accounts WHERE seller_id = p_seller AND code = '1108';
$$;
REVOKE ALL ON FUNCTION app.acc_cod_account(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_cod_account(uuid) TO app_definer;

CREATE OR REPLACE FUNCTION app.import_invoice_row(p_seller uuid, r jsonb, p_seen text[], p_tz text, p_currency text, OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_rate numeric;  v_status text;  v_at timestamptz;  v_cust uuid;  v_raw text;
  v_ship numeric;  v_tax numeric;  v_extra numeric;  v_given_total numeric;
  v_sub numeric := 0;  v_disc numeric := 0;  v_profit numeric := 0;  v_total numeric;
  it jsonb;  p public.products%ROWTYPE;  v_q integer;  v_price numeric;  v_idisc numeric;  v_cost numeric;
  v_items jsonb := '[]'::jsonb;
  cur public.invoices%ROWTYPE;  v_inv uuid;  v_linked boolean;  v_pm text;  v_pm_raw text;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := nullif(btrim(app.normalize_digits(r ->> 'order_number')), '');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_order_number', 'order_number', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_rate := app.currency_rate(r ->> 'currency', p_currency);
  IF v_rate IS NULL THEN
    issues := issues || app.issue('error', 'unsupported_currency', 'currency', r ->> 'currency'); fatal := true; outcome := 'error'; RETURN;
  END IF;

  v_status := CASE lower(btrim(coalesce(r ->> 'status', 'completed')))
    WHEN 'completed' THEN 'completed' WHEN 'complete' THEN 'completed' WHEN 'paid' THEN 'completed' WHEN 'تکمیل‌شده' THEN 'completed' WHEN 'تکمیل شده' THEN 'completed'
    WHEN 'cancelled' THEN 'cancelled' WHEN 'canceled' THEN 'cancelled' WHEN 'لغو' THEN 'cancelled' WHEN 'لغوشده' THEN 'cancelled' WHEN 'لغو شده' THEN 'cancelled'
    WHEN 'returned' THEN 'returned' WHEN 'refunded' THEN 'returned' WHEN 'مرجوع' THEN 'returned' WHEN 'مرجوعی' THEN 'returned'
    WHEN 'fraudulent' THEN 'fraudulent' WHEN 'fraud' THEN 'fraudulent' WHEN 'تقلبی' THEN 'fraudulent'
    WHEN 'invalid' THEN 'invalid' WHEN 'نامعتبر' THEN 'invalid' END;
  IF v_status IS NULL THEN issues := issues || app.issue('error', 'invalid_status', 'status', r ->> 'status'); fatal := true; END IF;

  v_raw := btrim(app.normalize_digits(coalesce(r ->> 'purchased_at', '')));
  BEGIN
    -- a time without offset is local time of the seller (business calendar), not UTC
    v_at := CASE WHEN v_raw ~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN v_raw::timestamptz
                 ELSE v_raw::timestamp AT TIME ZONE p_tz END;
  EXCEPTION WHEN OTHERS THEN v_at := NULL;
  END;
  IF v_at IS NULL THEN issues := issues || app.issue('error', 'invalid_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  ELSIF v_at > now() + interval '1 day' THEN issues := issues || app.issue('error', 'future_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  END IF;

  IF nullif(btrim(r ->> 'customer_code'), '') IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = p_seller AND code = app.normalize_code(r ->> 'customer_code');
    IF v_cust IS NULL THEN issues := issues || app.issue('error', 'unknown_customer', 'customer_code', app.normalize_code(r ->> 'customer_code')); fatal := true; END IF;
  END IF;

  -- 0066: how the customer paid (the books put cash on delivery on the courier, not on the gateway); optional
  v_pm_raw := lower(btrim(replace(coalesce(r ->> 'payment_method', ''), chr(8204), ' ')));
  v_pm := CASE WHEN v_pm_raw IN ('cod', 'cash_on_delivery', 'cash on delivery', 'پرداخت در محل', 'در محل', 'نقدی در محل') THEN 'cod'
               WHEN v_pm_raw IN ('online', 'gateway', 'آنلاین', 'اینترنتی', 'درگاه', 'پرداخت آنلاین', 'پرداخت اینترنتی') THEN 'online' END;
  IF v_pm IS NULL AND v_pm_raw <> '' THEN issues := issues || app.issue('warning', 'unknown_payment_method', 'payment_method', left(v_pm_raw, 40)); END IF;

  v_ship  := coalesce(app.parse_amount(r ->> 'shipping_cost'), 0) * v_rate;
  v_tax   := coalesce(app.parse_amount(r ->> 'tax_amount'), 0) * v_rate;
  v_extra := coalesce(app.parse_amount(r ->> 'discount_amount'), 0) * v_rate;       -- invoice-level discount
  v_given_total := app.parse_amount(r ->> 'total_amount') * v_rate;

  IF jsonb_typeof(r -> 'items') IS DISTINCT FROM 'array' OR jsonb_array_length(r -> 'items') = 0 THEN
    issues := issues || app.issue('error', 'missing_items', 'items', NULL); fatal := true;
  ELSE
    FOR it IN SELECT value FROM jsonb_array_elements(r -> 'items') LOOP
      SELECT * INTO p FROM public.products WHERE seller_id = p_seller AND sku = app.normalize_sku(it ->> 'sku');
      IF NOT FOUND THEN
        issues := issues || app.issue('error', 'unknown_product', 'sku', app.normalize_sku(it ->> 'sku')); fatal := true; CONTINUE;
      END IF;
      v_q := CASE WHEN app.parse_amount(it ->> 'quantity') = trunc(app.parse_amount(it ->> 'quantity')) THEN app.parse_amount(it ->> 'quantity')::integer END;
      v_price := app.parse_amount(it ->> 'unit_price') * v_rate;
      v_idisc := coalesce(app.parse_amount(it ->> 'discount_amount'), 0) * v_rate;
      v_cost  := coalesce(app.parse_amount(it ->> 'unit_cost') * v_rate, p.cost_price);
      IF v_q IS NULL OR v_q <= 0 THEN issues := issues || app.issue('error', 'invalid_quantity', 'quantity', it ->> 'quantity'); fatal := true; CONTINUE; END IF;
      IF v_price IS NULL THEN issues := issues || app.issue('error', 'invalid_amount', 'unit_price', it ->> 'unit_price'); fatal := true; CONTINUE; END IF;
      IF v_idisc > v_q * v_price THEN issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', it ->> 'discount_amount'); fatal := true; CONTINUE; END IF;
      IF NOT p.is_active THEN issues := issues || app.issue('warning', 'inactive_product', 'sku', p.sku); END IF;
      v_items := v_items || jsonb_build_object('product_id', p.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', v_cost);
      v_sub := v_sub + v_q * v_price;  v_disc := v_disc + v_idisc;  v_profit := v_profit + (v_q * v_price - v_idisc - v_q * v_cost);
    END LOOP;
  END IF;
  IF fatal THEN outcome := 'error'; RETURN; END IF;

  IF v_extra > v_sub - v_disc THEN
    issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', r ->> 'discount_amount'); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_disc := v_disc + v_extra;  v_profit := v_profit - v_extra;
  v_total := v_sub - v_disc + v_ship + v_tax;
  IF v_given_total IS NOT NULL AND abs(v_given_total - v_total) > 1 THEN
    issues := issues || app.issue('warning', 'total_mismatch', 'total_amount', v_given_total::text || ' != ' || v_total::text);
  END IF;

  SELECT * INTO cur FROM public.invoices WHERE seller_id = p_seller AND order_number = key FOR UPDATE;
  -- an invoice of the books (accounting, 0061) is never overwritten by an import
  IF FOUND AND cur.posted_entry_id IS NOT NULL THEN
    issues := issues || app.issue('error', 'invoice_in_accounting', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF FOUND THEN
    v_inv := cur.id;
    v_linked := EXISTS (SELECT 1 FROM public.inventory_events e WHERE e.seller_id = p_seller AND e.invoice_id = v_inv);
    UPDATE public.invoices SET customer_id = coalesce(v_cust, customer_id), status = v_status, subtotal = v_sub,
      discount_amount = v_disc, shipping_cost = v_ship, tax_amount = v_tax, total_amount = v_total,
      net_profit = v_profit, purchased_at = v_at, payment_method = coalesce(v_pm, payment_method)
    WHERE seller_id = p_seller AND id = v_inv;
    DELETE FROM public.invoice_items WHERE seller_id = p_seller AND invoice_id = v_inv;
    outcome := 'updated';
    IF NOT v_linked AND cur.status IN ('completed', 'returned') THEN
      -- stock for this invoice was recorded elsewhere; do not move it twice
      issues := issues || app.issue('warning', 'stock_not_synced', 'order_number', key);
    END IF;
  ELSE
    INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost,
                                 tax_amount, total_amount, net_profit, purchased_at, payment_method)
    VALUES (p_seller, v_cust, key, v_status, v_sub, v_disc, v_ship, v_tax, v_total, v_profit, v_at, v_pm)
    RETURNING id INTO v_inv;
    v_linked := true;
    outcome := 'inserted';
  END IF;

  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT p_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric,
         (i ->> 'cost')::numeric, (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;

  -- stock moves follow the invoice: sale for completed/returned, plus the return; cancelled/fraud/invalid move nothing
  IF v_linked THEN
    DELETE FROM public.inventory_events WHERE seller_id = p_seller AND invoice_id = v_inv;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
    SELECT p_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status IN ('completed', 'returned')
    UNION ALL
    SELECT p_seller, (i ->> 'product_id')::uuid, 'return', (i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status = 'returned';
  END IF;
END
$function$;
CREATE OR REPLACE FUNCTION app.acc_sync_invoice(p_seller uuid, p_invoice uuid)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  i public.invoices%ROWTYPE; st public.acc_settings%ROWTYPE; cur public.acc_invoice_postings%ROWTYPE;
  v_goods numeric; v_cogs numeric; v_fp text; v_date date; v_today date := (now() AT TIME ZONE app.business_tz())::date;
  v_entry uuid; v_state text; v_wallet numeric; v_due numeric; v_n integer;
BEGIN
  SELECT * INTO st FROM public.acc_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN RETURN 'no_books'; END IF;
  SELECT * INTO i FROM public.invoices WHERE seller_id = p_seller AND id = p_invoice;
  IF NOT FOUND OR i.posted_entry_id IS NOT NULL THEN RETURN 'not_imported'; END IF;
  IF (i.purchased_at AT TIME ZONE app.business_tz())::date < st.books_started_on THEN RETURN 'history'; END IF;
  SELECT * INTO cur FROM public.acc_invoice_postings WHERE seller_id = p_seller AND invoice_id = p_invoice FOR UPDATE;
  SELECT coalesce(round(sum(it.quantity * it.cost_price), 0), 0) INTO v_cogs
    FROM public.invoice_items it WHERE it.seller_id = p_seller AND it.invoice_id = p_invoice;
  v_goods := round(i.subtotal - i.discount_amount, 0);
  -- 0065: wallet credit spent on the order is a gift the platform's campaigns gave (a cost), not money the gateway pays
  v_due := v_goods + round(i.shipping_cost, 0) + round(i.tax_amount, 0);
  v_wallet := least(round(i.wallet_amount, 0), greatest(v_due, 0));
  v_fp := CASE WHEN i.status = 'completed'
               THEN md5(concat_ws('|', i.status, v_goods, round(i.shipping_cost, 0), round(i.tax_amount, 0), v_cogs, i.purchased_at, 'wallet:' || nullif(v_wallet, 0),
                                    'cod:' || CASE WHEN i.payment_method = 'cod' THEN 'yes' END))
               ELSE 'none' END;
  IF cur.invoice_id IS NOT NULL AND cur.fingerprint IS NOT DISTINCT FROM v_fp AND cur.state <> 'error' THEN RETURN cur.state; END IF;

  BEGIN
    -- the balance of an entry is checked when it is complete, also when this runs while checks are immediate
    SET CONSTRAINTS public.acc_entries_balanced, public.acc_lines_balanced DEFERRED;
    PERFORM set_config('app.acc_system', 'on', true);
    PERFORM app.acc_ensure_chart(p_seller);
    v_date := greatest((i.purchased_at AT TIME ZONE app.business_tz())::date, coalesce(st.locked_until + 1, '-infinity'::date));
    v_entry := cur.entry_id;
    -- 0065: the key counts the order's entries so far: an order that comes back to an earlier state (refunded, then
    -- completed again; a wallet payment and its refund) is booked again instead of finding its reversed entry
    SELECT count(*) INTO v_n FROM public.acc_entries WHERE seller_id = p_seller AND source_type = 'invoice' AND source_id = i.id;
    -- the order changed (or left the completed state): undo what the books hold for it
    IF cur.entry_id IS NOT NULL THEN
      PERFORM app.acc_reverse(p_seller, cur.entry_id, 'تغییر سفارش ' || i.order_number,
                              greatest(v_today, coalesce(st.locked_until + 1, v_today)));
      v_entry := NULL;
    END IF;
    IF v_fp <> 'none' AND v_goods + round(i.shipping_cost, 0) + round(i.tax_amount, 0) + v_cogs > 0 THEN
      v_entry := app.acc_post(p_seller, 'sale', v_date, 'فروش واردشده ' || i.order_number, 'invoice', i.id,
        jsonb_build_array(
          -- 0066: cash on delivery is owed by the courier until it hands the money over
          jsonb_build_object('account_id', CASE WHEN i.payment_method = 'cod' THEN app.acc_cod_account(p_seller)
                                                ELSE app.acc_gateway_account(p_seller) END, 'debit', v_due - v_wallet),
          jsonb_build_object('account_id', app.acc_wallet_account(p_seller), 'debit', v_wallet),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'sales'), 'credit', v_goods),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'shipping_income'), 'credit', round(i.shipping_cost, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'tax_payable'), 'credit', round(i.tax_amount, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'cogs'), 'debit', v_cogs),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'inventory'), 'credit', v_cogs)),
        'imported:' || i.id || ':' || v_fp || ':' || v_n);
      v_state := 'posted';
    ELSE
      v_state := 'not_in_books';
    END IF;
    PERFORM set_config('app.acc_system', 'off', true);
    INSERT INTO public.acc_invoice_postings (seller_id, invoice_id, entry_id, fingerprint, state, error, updated_at)
    VALUES (p_seller, p_invoice, v_entry, v_fp, v_state, NULL, now())
    ON CONFLICT (seller_id, invoice_id) DO UPDATE SET entry_id = excluded.entry_id, fingerprint = excluded.fingerprint,
      state = excluded.state, error = NULL, updated_at = now();
    RETURN v_state;
  EXCEPTION WHEN OTHERS THEN
    -- the import must go through; the owner sees what could not be booked
    PERFORM set_config('app.acc_system', 'off', true);
    INSERT INTO public.acc_invoice_postings (seller_id, invoice_id, entry_id, fingerprint, state, error, updated_at)
    VALUES (p_seller, p_invoice, cur.entry_id, cur.fingerprint, 'error', left(SQLSTATE || ' ' || SQLERRM, 200), now())
    ON CONFLICT (seller_id, invoice_id) DO UPDATE SET state = 'error', error = excluded.error, updated_at = now();
    RETURN 'error';
  END;
END $function$;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.invoices WHERE payment_method IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0066: invoices carry a payment method (use --allow-data-loss)';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION app.import_invoice_row(p_seller uuid, r jsonb, p_seen text[], p_tz text, p_currency text, OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_rate numeric;  v_status text;  v_at timestamptz;  v_cust uuid;  v_raw text;
  v_ship numeric;  v_tax numeric;  v_extra numeric;  v_given_total numeric;
  v_sub numeric := 0;  v_disc numeric := 0;  v_profit numeric := 0;  v_total numeric;
  it jsonb;  p public.products%ROWTYPE;  v_q integer;  v_price numeric;  v_idisc numeric;  v_cost numeric;
  v_items jsonb := '[]'::jsonb;
  cur public.invoices%ROWTYPE;  v_inv uuid;  v_linked boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := nullif(btrim(app.normalize_digits(r ->> 'order_number')), '');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_order_number', 'order_number', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_rate := app.currency_rate(r ->> 'currency', p_currency);
  IF v_rate IS NULL THEN
    issues := issues || app.issue('error', 'unsupported_currency', 'currency', r ->> 'currency'); fatal := true; outcome := 'error'; RETURN;
  END IF;

  v_status := CASE lower(btrim(coalesce(r ->> 'status', 'completed')))
    WHEN 'completed' THEN 'completed' WHEN 'complete' THEN 'completed' WHEN 'paid' THEN 'completed' WHEN 'تکمیل‌شده' THEN 'completed' WHEN 'تکمیل شده' THEN 'completed'
    WHEN 'cancelled' THEN 'cancelled' WHEN 'canceled' THEN 'cancelled' WHEN 'لغو' THEN 'cancelled' WHEN 'لغوشده' THEN 'cancelled' WHEN 'لغو شده' THEN 'cancelled'
    WHEN 'returned' THEN 'returned' WHEN 'refunded' THEN 'returned' WHEN 'مرجوع' THEN 'returned' WHEN 'مرجوعی' THEN 'returned'
    WHEN 'fraudulent' THEN 'fraudulent' WHEN 'fraud' THEN 'fraudulent' WHEN 'تقلبی' THEN 'fraudulent'
    WHEN 'invalid' THEN 'invalid' WHEN 'نامعتبر' THEN 'invalid' END;
  IF v_status IS NULL THEN issues := issues || app.issue('error', 'invalid_status', 'status', r ->> 'status'); fatal := true; END IF;

  v_raw := btrim(app.normalize_digits(coalesce(r ->> 'purchased_at', '')));
  BEGIN
    -- a time without offset is local time of the seller (business calendar), not UTC
    v_at := CASE WHEN v_raw ~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN v_raw::timestamptz
                 ELSE v_raw::timestamp AT TIME ZONE p_tz END;
  EXCEPTION WHEN OTHERS THEN v_at := NULL;
  END;
  IF v_at IS NULL THEN issues := issues || app.issue('error', 'invalid_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  ELSIF v_at > now() + interval '1 day' THEN issues := issues || app.issue('error', 'future_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  END IF;

  IF nullif(btrim(r ->> 'customer_code'), '') IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = p_seller AND code = app.normalize_code(r ->> 'customer_code');
    IF v_cust IS NULL THEN issues := issues || app.issue('error', 'unknown_customer', 'customer_code', app.normalize_code(r ->> 'customer_code')); fatal := true; END IF;
  END IF;

  v_ship  := coalesce(app.parse_amount(r ->> 'shipping_cost'), 0) * v_rate;
  v_tax   := coalesce(app.parse_amount(r ->> 'tax_amount'), 0) * v_rate;
  v_extra := coalesce(app.parse_amount(r ->> 'discount_amount'), 0) * v_rate;       -- invoice-level discount
  v_given_total := app.parse_amount(r ->> 'total_amount') * v_rate;

  IF jsonb_typeof(r -> 'items') IS DISTINCT FROM 'array' OR jsonb_array_length(r -> 'items') = 0 THEN
    issues := issues || app.issue('error', 'missing_items', 'items', NULL); fatal := true;
  ELSE
    FOR it IN SELECT value FROM jsonb_array_elements(r -> 'items') LOOP
      SELECT * INTO p FROM public.products WHERE seller_id = p_seller AND sku = app.normalize_sku(it ->> 'sku');
      IF NOT FOUND THEN
        issues := issues || app.issue('error', 'unknown_product', 'sku', app.normalize_sku(it ->> 'sku')); fatal := true; CONTINUE;
      END IF;
      v_q := CASE WHEN app.parse_amount(it ->> 'quantity') = trunc(app.parse_amount(it ->> 'quantity')) THEN app.parse_amount(it ->> 'quantity')::integer END;
      v_price := app.parse_amount(it ->> 'unit_price') * v_rate;
      v_idisc := coalesce(app.parse_amount(it ->> 'discount_amount'), 0) * v_rate;
      v_cost  := coalesce(app.parse_amount(it ->> 'unit_cost') * v_rate, p.cost_price);
      IF v_q IS NULL OR v_q <= 0 THEN issues := issues || app.issue('error', 'invalid_quantity', 'quantity', it ->> 'quantity'); fatal := true; CONTINUE; END IF;
      IF v_price IS NULL THEN issues := issues || app.issue('error', 'invalid_amount', 'unit_price', it ->> 'unit_price'); fatal := true; CONTINUE; END IF;
      IF v_idisc > v_q * v_price THEN issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', it ->> 'discount_amount'); fatal := true; CONTINUE; END IF;
      IF NOT p.is_active THEN issues := issues || app.issue('warning', 'inactive_product', 'sku', p.sku); END IF;
      v_items := v_items || jsonb_build_object('product_id', p.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', v_cost);
      v_sub := v_sub + v_q * v_price;  v_disc := v_disc + v_idisc;  v_profit := v_profit + (v_q * v_price - v_idisc - v_q * v_cost);
    END LOOP;
  END IF;
  IF fatal THEN outcome := 'error'; RETURN; END IF;

  IF v_extra > v_sub - v_disc THEN
    issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', r ->> 'discount_amount'); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_disc := v_disc + v_extra;  v_profit := v_profit - v_extra;
  v_total := v_sub - v_disc + v_ship + v_tax;
  IF v_given_total IS NOT NULL AND abs(v_given_total - v_total) > 1 THEN
    issues := issues || app.issue('warning', 'total_mismatch', 'total_amount', v_given_total::text || ' != ' || v_total::text);
  END IF;

  SELECT * INTO cur FROM public.invoices WHERE seller_id = p_seller AND order_number = key FOR UPDATE;
  -- an invoice of the books (accounting, 0061) is never overwritten by an import
  IF FOUND AND cur.posted_entry_id IS NOT NULL THEN
    issues := issues || app.issue('error', 'invoice_in_accounting', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF FOUND THEN
    v_inv := cur.id;
    v_linked := EXISTS (SELECT 1 FROM public.inventory_events e WHERE e.seller_id = p_seller AND e.invoice_id = v_inv);
    UPDATE public.invoices SET customer_id = coalesce(v_cust, customer_id), status = v_status, subtotal = v_sub,
      discount_amount = v_disc, shipping_cost = v_ship, tax_amount = v_tax, total_amount = v_total,
      net_profit = v_profit, purchased_at = v_at
    WHERE seller_id = p_seller AND id = v_inv;
    DELETE FROM public.invoice_items WHERE seller_id = p_seller AND invoice_id = v_inv;
    outcome := 'updated';
    IF NOT v_linked AND cur.status IN ('completed', 'returned') THEN
      -- stock for this invoice was recorded elsewhere; do not move it twice
      issues := issues || app.issue('warning', 'stock_not_synced', 'order_number', key);
    END IF;
  ELSE
    INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost,
                                 tax_amount, total_amount, net_profit, purchased_at)
    VALUES (p_seller, v_cust, key, v_status, v_sub, v_disc, v_ship, v_tax, v_total, v_profit, v_at)
    RETURNING id INTO v_inv;
    v_linked := true;
    outcome := 'inserted';
  END IF;

  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT p_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric,
         (i ->> 'cost')::numeric, (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;

  -- stock moves follow the invoice: sale for completed/returned, plus the return; cancelled/fraud/invalid move nothing
  IF v_linked THEN
    DELETE FROM public.inventory_events WHERE seller_id = p_seller AND invoice_id = v_inv;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
    SELECT p_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status IN ('completed', 'returned')
    UNION ALL
    SELECT p_seller, (i ->> 'product_id')::uuid, 'return', (i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status = 'returned';
  END IF;
END
$function$;
CREATE OR REPLACE FUNCTION app.acc_sync_invoice(p_seller uuid, p_invoice uuid)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  i public.invoices%ROWTYPE; st public.acc_settings%ROWTYPE; cur public.acc_invoice_postings%ROWTYPE;
  v_goods numeric; v_cogs numeric; v_fp text; v_date date; v_today date := (now() AT TIME ZONE app.business_tz())::date;
  v_entry uuid; v_state text; v_wallet numeric; v_due numeric; v_n integer;
BEGIN
  SELECT * INTO st FROM public.acc_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN RETURN 'no_books'; END IF;
  SELECT * INTO i FROM public.invoices WHERE seller_id = p_seller AND id = p_invoice;
  IF NOT FOUND OR i.posted_entry_id IS NOT NULL THEN RETURN 'not_imported'; END IF;
  IF (i.purchased_at AT TIME ZONE app.business_tz())::date < st.books_started_on THEN RETURN 'history'; END IF;
  SELECT * INTO cur FROM public.acc_invoice_postings WHERE seller_id = p_seller AND invoice_id = p_invoice FOR UPDATE;
  SELECT coalesce(round(sum(it.quantity * it.cost_price), 0), 0) INTO v_cogs
    FROM public.invoice_items it WHERE it.seller_id = p_seller AND it.invoice_id = p_invoice;
  v_goods := round(i.subtotal - i.discount_amount, 0);
  -- 0065: wallet credit spent on the order is a gift the platform's campaigns gave (a cost), not money the gateway pays
  v_due := v_goods + round(i.shipping_cost, 0) + round(i.tax_amount, 0);
  v_wallet := least(round(i.wallet_amount, 0), greatest(v_due, 0));
  v_fp := CASE WHEN i.status = 'completed'
               THEN md5(concat_ws('|', i.status, v_goods, round(i.shipping_cost, 0), round(i.tax_amount, 0), v_cogs, i.purchased_at, 'wallet:' || nullif(v_wallet, 0)))
               ELSE 'none' END;
  IF cur.invoice_id IS NOT NULL AND cur.fingerprint IS NOT DISTINCT FROM v_fp AND cur.state <> 'error' THEN RETURN cur.state; END IF;

  BEGIN
    -- the balance of an entry is checked when it is complete, also when this runs while checks are immediate
    SET CONSTRAINTS public.acc_entries_balanced, public.acc_lines_balanced DEFERRED;
    PERFORM set_config('app.acc_system', 'on', true);
    PERFORM app.acc_ensure_chart(p_seller);
    v_date := greatest((i.purchased_at AT TIME ZONE app.business_tz())::date, coalesce(st.locked_until + 1, '-infinity'::date));
    v_entry := cur.entry_id;
    -- 0065: the key counts the order's entries so far: an order that comes back to an earlier state (refunded, then
    -- completed again; a wallet payment and its refund) is booked again instead of finding its reversed entry
    SELECT count(*) INTO v_n FROM public.acc_entries WHERE seller_id = p_seller AND source_type = 'invoice' AND source_id = i.id;
    -- the order changed (or left the completed state): undo what the books hold for it
    IF cur.entry_id IS NOT NULL THEN
      PERFORM app.acc_reverse(p_seller, cur.entry_id, 'تغییر سفارش ' || i.order_number,
                              greatest(v_today, coalesce(st.locked_until + 1, v_today)));
      v_entry := NULL;
    END IF;
    IF v_fp <> 'none' AND v_goods + round(i.shipping_cost, 0) + round(i.tax_amount, 0) + v_cogs > 0 THEN
      v_entry := app.acc_post(p_seller, 'sale', v_date, 'فروش واردشده ' || i.order_number, 'invoice', i.id,
        jsonb_build_array(
          jsonb_build_object('account_id', app.acc_gateway_account(p_seller), 'debit', v_due - v_wallet),
          jsonb_build_object('account_id', app.acc_wallet_account(p_seller), 'debit', v_wallet),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'sales'), 'credit', v_goods),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'shipping_income'), 'credit', round(i.shipping_cost, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'tax_payable'), 'credit', round(i.tax_amount, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'cogs'), 'debit', v_cogs),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'inventory'), 'credit', v_cogs)),
        'imported:' || i.id || ':' || v_fp || ':' || v_n);
      v_state := 'posted';
    ELSE
      v_state := 'not_in_books';
    END IF;
    PERFORM set_config('app.acc_system', 'off', true);
    INSERT INTO public.acc_invoice_postings (seller_id, invoice_id, entry_id, fingerprint, state, error, updated_at)
    VALUES (p_seller, p_invoice, v_entry, v_fp, v_state, NULL, now())
    ON CONFLICT (seller_id, invoice_id) DO UPDATE SET entry_id = excluded.entry_id, fingerprint = excluded.fingerprint,
      state = excluded.state, error = NULL, updated_at = now();
    RETURN v_state;
  EXCEPTION WHEN OTHERS THEN
    -- the import must go through; the owner sees what could not be booked
    PERFORM set_config('app.acc_system', 'off', true);
    INSERT INTO public.acc_invoice_postings (seller_id, invoice_id, entry_id, fingerprint, state, error, updated_at)
    VALUES (p_seller, p_invoice, cur.entry_id, cur.fingerprint, 'error', left(SQLSTATE || ' ' || SQLERRM, 200), now())
    ON CONFLICT (seller_id, invoice_id) DO UPDATE SET state = 'error', error = excluded.error, updated_at = now();
    RETURN 'error';
  END;
END $function$;
DROP FUNCTION IF EXISTS app.acc_cod_account(uuid);
ALTER TABLE public.invoices DROP COLUMN IF EXISTS payment_method;
