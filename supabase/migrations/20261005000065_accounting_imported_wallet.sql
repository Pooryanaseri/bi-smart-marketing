-- =============================================================================
-- 20261005000065_accounting_imported_wallet
-- Fix of 0064: an imported order partly paid with wallet credit put the whole
-- amount on the gateway clearing account (1107), so the books expected money
-- from the gateway that it never pays. Wallet credit comes only from the
-- platform (campaign, referral, manual, system): spending it is a cost, the
-- same cost v_valid_invoices.net_profit already charges.
-- - New system account 6108 «اعتبار هدیه کیف پول مصرف‌شده» (expense, kind
--   wallet_credit: not offered in the expense form, cannot be turned off).
-- - Imported sale: Dr 1107 (amount due − wallet), Dr 6108 (wallet), Cr sales,
--   shipping, tax; COGS as before. The wallet amount joins the fingerprint only
--   when there is one: a wallet debit or its refund after the import reverses
--   and rebooks the order; orders without wallet money are not touched.
-- - Orders already booked that carry wallet money are rebooked now.
-- - Key of an imported sale: + the number of the order's entries so far. With
--   0064's key an order coming back to an earlier state (refunded, completed
--   again) found its own reversed entry and was not booked again.
-- Down: the old sync function and kind check; account 6108 stays (its lines are
--   in the journal) with kind 'expense'.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.acc_accounts DROP CONSTRAINT acc_accounts_kind_check;
ALTER TABLE public.acc_accounts ADD CONSTRAINT acc_accounts_kind_check CHECK ((kind = ANY (ARRAY['cash'::text, 'bank'::text, 'pos'::text, 'cheques_receivable'::text, 'receivable'::text, 'inventory'::text, 'payable'::text, 'cheques_payable'::text, 'tax_payable'::text, 'capital'::text, 'owner_draw'::text, 'sales'::text, 'shipping_income'::text, 'cogs'::text, 'inventory_adjustment'::text, 'cash_over_short'::text, 'expense'::text, 'wallet_credit'::text])));

-- wallet credit spent on imported orders (created on first use)
CREATE FUNCTION app.acc_wallet_account(p_seller uuid) RETURNS uuid LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO public.acc_accounts (seller_id, code, name, type, kind, is_system)
  VALUES (p_seller, '6108', 'اعتبار هدیه کیف پول مصرف‌شده', 'expense', 'wallet_credit', true)
  ON CONFLICT (seller_id, code) DO NOTHING;
  SELECT id FROM public.acc_accounts WHERE seller_id = p_seller AND code = '6108' AND kind = 'wallet_credit';
$$;
REVOKE ALL ON FUNCTION app.acc_wallet_account(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_wallet_account(uuid) TO app_definer;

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

-- rebook the orders already in the books that carry wallet money (as the trigger would: app_definer)
DO $$
DECLARE r record;
BEGIN
  SET LOCAL ROLE app_definer;
  FOR r IN SELECT p.seller_id, p.invoice_id FROM public.acc_invoice_postings p
             JOIN public.invoices i ON i.seller_id = p.seller_id AND i.id = p.invoice_id
            WHERE i.wallet_amount > 0 ORDER BY p.seller_id, p.invoice_id LOOP
    PERFORM app.acc_sync_invoice(r.seller_id, r.invoice_id);
  END LOOP;
  RESET ROLE;
END $$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.acc_sync_invoice(p_seller uuid, p_invoice uuid)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  i public.invoices%ROWTYPE; st public.acc_settings%ROWTYPE; cur public.acc_invoice_postings%ROWTYPE;
  v_goods numeric; v_cogs numeric; v_fp text; v_date date; v_today date := (now() AT TIME ZONE app.business_tz())::date;
  v_entry uuid; v_state text;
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
  v_fp := CASE WHEN i.status = 'completed'
               THEN md5(concat_ws('|', i.status, v_goods, round(i.shipping_cost, 0), round(i.tax_amount, 0), v_cogs, i.purchased_at))
               ELSE 'none' END;
  IF cur.invoice_id IS NOT NULL AND cur.fingerprint IS NOT DISTINCT FROM v_fp AND cur.state <> 'error' THEN RETURN cur.state; END IF;

  BEGIN
    -- the balance of an entry is checked when it is complete, also when this runs while checks are immediate
    SET CONSTRAINTS public.acc_entries_balanced, public.acc_lines_balanced DEFERRED;
    PERFORM set_config('app.acc_system', 'on', true);
    PERFORM app.acc_ensure_chart(p_seller);
    v_date := greatest((i.purchased_at AT TIME ZONE app.business_tz())::date, coalesce(st.locked_until + 1, '-infinity'::date));
    v_entry := cur.entry_id;
    -- the order changed (or left the completed state): undo what the books hold for it
    IF cur.entry_id IS NOT NULL THEN
      PERFORM app.acc_reverse(p_seller, cur.entry_id, 'تغییر سفارش ' || i.order_number,
                              greatest(v_today, coalesce(st.locked_until + 1, v_today)));
      v_entry := NULL;
    END IF;
    IF v_fp <> 'none' AND v_goods + round(i.shipping_cost, 0) + round(i.tax_amount, 0) + v_cogs > 0 THEN
      v_entry := app.acc_post(p_seller, 'sale', v_date, 'فروش واردشده ' || i.order_number, 'invoice', i.id,
        jsonb_build_array(
          jsonb_build_object('account_id', app.acc_gateway_account(p_seller), 'debit', v_goods + round(i.shipping_cost, 0) + round(i.tax_amount, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'sales'), 'credit', v_goods),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'shipping_income'), 'credit', round(i.shipping_cost, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'tax_payable'), 'credit', round(i.tax_amount, 0)),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'cogs'), 'debit', v_cogs),
          jsonb_build_object('account_id', app.acc_account(p_seller, 'inventory'), 'credit', v_cogs)),
        'imported:' || i.id || ':' || v_fp);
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

UPDATE public.acc_accounts SET kind = 'expense' WHERE kind = 'wallet_credit';
DROP FUNCTION IF EXISTS app.acc_wallet_account(uuid);
ALTER TABLE public.acc_accounts DROP CONSTRAINT acc_accounts_kind_check;
ALTER TABLE public.acc_accounts ADD CONSTRAINT acc_accounts_kind_check CHECK ((kind = ANY (ARRAY['cash'::text, 'bank'::text, 'pos'::text, 'cheques_receivable'::text, 'receivable'::text, 'inventory'::text, 'payable'::text, 'cheques_payable'::text, 'tax_payable'::text, 'capital'::text, 'owner_draw'::text, 'sales'::text, 'shipping_income'::text, 'cogs'::text, 'inventory_adjustment'::text, 'cash_over_short'::text, 'expense'::text])));
