-- =============================================================================
-- 20261005000064_accounting_imported_sales
-- Sales that reach public.invoices from outside the accounting tab (orders of
-- the online shop, CSV imports) are booked automatically, so an online shop
-- records nothing twice.
-- - When: at commit (deferred trigger), after the import wrote the invoice, its
--   items and its stock moves. Only for sellers who use the books, and only for
--   invoices dated on or after the day the books started (older ones are
--   history: their stock is in the opening stock value).
-- - What: a completed invoice -> Dr the clearing account "فروش‌های اینترنتی و
--   واردشده (درگاه)" (the owner moves the money to the bank with a transfer when
--   the gateway settles), Cr sales / shipping / VAT; Dr cost of goods sold, Cr
--   inventory at the items' cost. Returned, cancelled, fraudulent or invalid ->
--   not in the books (an earlier posting is reversed). A later change of the
--   order (refund, other amounts) reverses the posting and books the new one.
-- - Never in the way: a refusal (e.g. a lock date) is recorded on the invoice's
--   sync row and shown to the owner; the import itself always goes through.
--   Inside a locked period the posting is dated the day after the lock.
-- - Invoices created by the accounting tab are not touched (they post themselves).
-- Reversible (guarded when postings exist).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA app TO app_definer;

ALTER TABLE public.acc_settings ADD COLUMN books_started_on date;
UPDATE public.acc_settings s SET books_started_on = coalesce(
  (SELECT min(e.entry_date) FROM public.acc_entries e WHERE e.seller_id = s.seller_id), (now() AT TIME ZONE 'Asia/Tehran')::date);
ALTER TABLE public.acc_settings ALTER COLUMN books_started_on SET DEFAULT ((now() AT TIME ZONE 'Asia/Tehran')::date);
ALTER TABLE public.acc_settings ALTER COLUMN books_started_on SET NOT NULL;

CREATE TABLE public.acc_invoice_postings (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  invoice_id  uuid NOT NULL,
  entry_id    uuid,
  fingerprint text,
  state       text NOT NULL CHECK (state IN ('posted', 'not_in_books', 'error')),
  error       text CHECK (error IS NULL OR length(error) <= 200),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, invoice_id),
  FOREIGN KEY (seller_id, invoice_id) REFERENCES public.invoices (seller_id, id),
  FOREIGN KEY (seller_id, entry_id) REFERENCES public.acc_entries (seller_id, id)
);
CREATE INDEX idx_acc_invoice_postings_state ON public.acc_invoice_postings (seller_id, state);
ALTER TABLE public.acc_invoice_postings ENABLE ROW LEVEL SECURITY;
CREATE POLICY acc_invoice_postings_owner_select ON public.acc_invoice_postings FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acc_invoice_postings_definer_tenant ON public.acc_invoice_postings FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER acc_invoice_postings_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_invoice_postings FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.acc_invoice_postings FROM anon, authenticated;
GRANT SELECT ON public.acc_invoice_postings TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.acc_invoice_postings TO app_definer;

-- a posting the system makes (not a person): only inside acc_sync_invoice
CREATE FUNCTION app.acc_system_posting() RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT current_user = 'app_definer' AND coalesce(current_setting('app.acc_system', true), '') = 'on'
$$;

-- value (at the average cost) of the stock moves of imported invoices dated from the start of the books:
-- added back when the opening stock is valued, because those sales are booked with their own cost
CREATE FUNCTION app.acc_imported_moves_value(p_seller uuid) RETURNS numeric LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(round(-sum(e.quantity * p.cost_price), 0), 0)
  FROM public.inventory_events e
  JOIN public.invoices i ON i.seller_id = e.seller_id AND i.id = e.invoice_id AND i.posted_entry_id IS NULL
  JOIN public.products p ON p.seller_id = e.seller_id AND p.id = e.product_id
  WHERE e.seller_id = p_seller
    AND (i.purchased_at AT TIME ZONE app.business_tz())::date >= coalesce(
          (SELECT s.books_started_on FROM public.acc_settings s WHERE s.seller_id = p_seller), (now() AT TIME ZONE app.business_tz())::date)
$$;

-- the clearing account of imported sales (created on first use)
CREATE FUNCTION app.acc_gateway_account(p_seller uuid) RETURNS uuid LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO public.acc_accounts (seller_id, code, name, type, kind, is_system)
  VALUES (p_seller, '1107', 'فروش‌های اینترنتی و واردشده (درگاه)', 'asset', 'bank', true)
  ON CONFLICT (seller_id, code) DO NOTHING;
  SELECT id FROM public.acc_accounts WHERE seller_id = p_seller AND code = '1107';
$$;

CREATE OR REPLACE FUNCTION app.acc_post(p_seller uuid, p_kind text, p_date date, p_description text, p_source_type text, p_source_id uuid, p_lines jsonb, p_idempotency_key text, p_reverses uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_id uuid; v_lock date; l jsonb; n integer := 0; a public.acc_accounts%ROWTYPE; v_d numeric; v_c numeric;
BEGIN
  IF p_date IS NULL THEN RAISE EXCEPTION 'entry date is required' USING ERRCODE = '22023'; END IF;
  SELECT id INTO v_id FROM public.acc_entries WHERE seller_id = p_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN RETURN v_id; END IF;
  SELECT locked_until INTO v_lock FROM public.acc_settings WHERE seller_id = p_seller;
  IF v_lock IS NOT NULL AND p_date <= v_lock THEN
    RAISE EXCEPTION 'the books are locked until %: date the entry later', v_lock USING ERRCODE = '55000';
  END IF;
  -- 0063: staff record recent days only; older dates are the owner's (a back-dated document changes closed months)
  -- (0064: postings the system makes for imported sales are not a staff member's back-dating)
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND p_kind <> 'opening' AND NOT app.acc_system_posting()
     AND p_date < (now() AT TIME ZONE app.business_tz())::date - 7 THEN
    RAISE EXCEPTION 'staff record documents of the last 7 days only' USING ERRCODE = '42501';
  END IF;
  IF p_date > (now() AT TIME ZONE app.business_tz())::date + 1 THEN
    RAISE EXCEPTION 'an entry cannot be dated in the future' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.acc_entries (seller_id, entry_no, entry_date, kind, description, source_type, source_id, reverses_id, created_by, idempotency_key)
  VALUES (p_seller, app.acc_next_no(p_seller, 'entry'), p_date, p_kind, left(btrim(p_description), 300), p_source_type, p_source_id,
          p_reverses, app.current_user_id(), p_idempotency_key)
  RETURNING id INTO v_id;
  FOR l IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    v_d := round(coalesce((l ->> 'debit')::numeric, 0), 0);
    v_c := round(coalesce((l ->> 'credit')::numeric, 0), 0);
    CONTINUE WHEN v_d = 0 AND v_c = 0;
    IF v_d < 0 OR v_c < 0 OR (v_d > 0 AND v_c > 0) THEN RAISE EXCEPTION 'a line is either a debit or a credit, not negative' USING ERRCODE = '22023'; END IF;
    SELECT * INTO a FROM public.acc_accounts WHERE seller_id = p_seller AND id = (l ->> 'account_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown account' USING ERRCODE = 'P0002'; END IF;
    IF NOT a.active AND p_kind <> 'reversal' THEN RAISE EXCEPTION 'account % is inactive', a.name USING ERRCODE = '22023'; END IF;
    IF a.kind = 'receivable' AND l ->> 'customer_id' IS NULL THEN RAISE EXCEPTION 'a receivable line needs a customer' USING ERRCODE = '22023'; END IF;
    IF a.kind = 'payable' AND l ->> 'supplier_id' IS NULL THEN RAISE EXCEPTION 'a payable line needs a supplier' USING ERRCODE = '22023'; END IF;
    n := n + 1;
    INSERT INTO public.acc_lines (seller_id, entry_id, line_no, account_id, debit, credit, customer_id, supplier_id, memo)
    VALUES (p_seller, v_id, n, a.id, v_d, v_c, (l ->> 'customer_id')::uuid, (l ->> 'supplier_id')::uuid, left(l ->> 'memo', 200));
  END LOOP;
  -- the deferred trigger checks the balance at commit; checked here too for a clear error now
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0) INTO v_d, v_c FROM public.acc_lines WHERE entry_id = v_id;
  IF n < 2 OR v_d <> v_c THEN
    RAISE EXCEPTION 'the entry does not balance (debit %, credit %)', v_d, v_c USING ERRCODE = '23514';
  END IF;
  RETURN v_id;
END $function$;


CREATE OR REPLACE FUNCTION app.acc_book_opening_stock(p_seller uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v numeric;
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_entries WHERE seller_id = p_seller) THEN RETURN; END IF;
  -- 0064: without the stock moves of imported sales dated from the start of the books: those are booked
  -- one by one as cost of goods sold (a first CSV batch would otherwise be counted out twice)
  v := app.acc_stock_value(p_seller) + app.acc_imported_moves_value(p_seller);
  IF v > 0 THEN
    PERFORM app.acc_post(p_seller, 'opening', (now() AT TIME ZONE app.business_tz())::date, 'ارزش موجودی کالا هنگام شروع دفاتر', NULL, NULL,
      jsonb_build_array(jsonb_build_object('account_id', app.acc_account(p_seller, 'inventory'), 'debit', v),
                        jsonb_build_object('account_id', app.acc_account(p_seller, 'capital'), 'credit', v)),
      'auto-opening-stock');
  END IF;
END $function$;

-- Bring the books in line with one imported invoice. Never raises: a refusal is kept on the sync row.
CREATE FUNCTION app.acc_sync_invoice(p_seller uuid, p_invoice uuid) RETURNS text LANGUAGE plpgsql SET search_path = '' AS $$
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
END $$;

-- at commit, for every invoice written outside the accounting tab
CREATE FUNCTION app.acc_sync_invoice_trigger() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  BEGIN
    PERFORM app.acc_sync_invoice(NEW.seller_id, NEW.id);
  EXCEPTION WHEN OTHERS THEN
    NULL;   -- no seller session (seed, migrations) or no books: nothing to keep in step
  END;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER invoices_acc_sync AFTER INSERT OR UPDATE ON public.invoices DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (NEW.posted_entry_id IS NULL) EXECUTE FUNCTION app.acc_sync_invoice_trigger();

-- owner: what imported sales the books hold, and which could not be booked
CREATE FUNCTION public.acc_imported_summary() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v jsonb;
BEGIN
  PERFORM app.acc_require_owner();
  SELECT jsonb_build_object(
    'posted', count(*) FILTER (WHERE p.state = 'posted'),
    'not_in_books', count(*) FILTER (WHERE p.state = 'not_in_books'),
    'errors', coalesce(jsonb_agg(jsonb_build_object('invoice_id', p.invoice_id, 'order_number', i.order_number, 'error', p.error) ORDER BY i.order_number)
                         FILTER (WHERE p.state = 'error'), '[]'),
    'books_started_on', (SELECT s.books_started_on FROM public.acc_settings s WHERE s.seller_id = v_seller))
  INTO v
  FROM public.acc_invoice_postings p JOIN public.invoices i ON i.seller_id = p.seller_id AND i.id = p.invoice_id
  WHERE p.seller_id = v_seller;
  RETURN v;
END $$;

-- owner: try the failed ones again (e.g. after the lock date was moved or the chart fixed)
CREATE FUNCTION public.acc_retry_imported() RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); r record; n integer := 0;
BEGIN
  PERFORM app.acc_require_owner();
  FOR r IN SELECT invoice_id FROM public.acc_invoice_postings WHERE seller_id = v_seller AND state = 'error' LOOP
    IF app.acc_sync_invoice(v_seller, r.invoice_id) <> 'error' THEN n := n + 1; END IF;
  END LOOP;
  RETURN n;
END $$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION app.acc_sync_invoice_trigger() OWNER TO app_definer;
ALTER FUNCTION public.acc_imported_summary() OWNER TO app_definer;
ALTER FUNCTION public.acc_retry_imported() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION app.acc_imported_moves_value(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_imported_moves_value(uuid) TO app_definer;
REVOKE ALL ON FUNCTION app.acc_system_posting(), app.acc_gateway_account(uuid), app.acc_sync_invoice(uuid, uuid), app.acc_sync_invoice_trigger(),
  public.acc_imported_summary(), public.acc_retry_imported() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_system_posting(), app.acc_gateway_account(uuid), app.acc_sync_invoice(uuid, uuid) TO app_definer;
GRANT EXECUTE ON FUNCTION app.acc_sync_invoice_trigger() TO app_definer, authenticated, app_worker;
GRANT EXECUTE ON FUNCTION public.acc_imported_summary(), public.acc_retry_imported() TO authenticated;

REVOKE CREATE ON SCHEMA app FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_invoice_postings) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0064: imported sales are in the books (export the journal, then use --allow-data-loss)';
  END IF;
END $$;
DROP TRIGGER IF EXISTS invoices_acc_sync ON public.invoices;
DROP FUNCTION IF EXISTS public.acc_retry_imported();
DROP FUNCTION IF EXISTS public.acc_imported_summary();
DROP FUNCTION IF EXISTS app.acc_sync_invoice_trigger();
DROP FUNCTION IF EXISTS app.acc_sync_invoice(uuid, uuid);
CREATE OR REPLACE FUNCTION app.acc_post(p_seller uuid, p_kind text, p_date date, p_description text, p_source_type text, p_source_id uuid, p_lines jsonb, p_idempotency_key text, p_reverses uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_id uuid; v_lock date; l jsonb; n integer := 0; a public.acc_accounts%ROWTYPE; v_d numeric; v_c numeric;
BEGIN
  IF p_date IS NULL THEN RAISE EXCEPTION 'entry date is required' USING ERRCODE = '22023'; END IF;
  SELECT id INTO v_id FROM public.acc_entries WHERE seller_id = p_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN RETURN v_id; END IF;
  SELECT locked_until INTO v_lock FROM public.acc_settings WHERE seller_id = p_seller;
  IF v_lock IS NOT NULL AND p_date <= v_lock THEN
    RAISE EXCEPTION 'the books are locked until %: date the entry later', v_lock USING ERRCODE = '55000';
  END IF;
  -- 0063: staff record recent days only; older dates are the owner's (a back-dated document changes closed months)
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND p_kind <> 'opening' AND p_date < (now() AT TIME ZONE app.business_tz())::date - 7 THEN
    RAISE EXCEPTION 'staff record documents of the last 7 days only' USING ERRCODE = '42501';
  END IF;
  IF p_date > (now() AT TIME ZONE app.business_tz())::date + 1 THEN
    RAISE EXCEPTION 'an entry cannot be dated in the future' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.acc_entries (seller_id, entry_no, entry_date, kind, description, source_type, source_id, reverses_id, created_by, idempotency_key)
  VALUES (p_seller, app.acc_next_no(p_seller, 'entry'), p_date, p_kind, left(btrim(p_description), 300), p_source_type, p_source_id,
          p_reverses, app.current_user_id(), p_idempotency_key)
  RETURNING id INTO v_id;
  FOR l IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    v_d := round(coalesce((l ->> 'debit')::numeric, 0), 0);
    v_c := round(coalesce((l ->> 'credit')::numeric, 0), 0);
    CONTINUE WHEN v_d = 0 AND v_c = 0;
    IF v_d < 0 OR v_c < 0 OR (v_d > 0 AND v_c > 0) THEN RAISE EXCEPTION 'a line is either a debit or a credit, not negative' USING ERRCODE = '22023'; END IF;
    SELECT * INTO a FROM public.acc_accounts WHERE seller_id = p_seller AND id = (l ->> 'account_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown account' USING ERRCODE = 'P0002'; END IF;
    IF NOT a.active AND p_kind <> 'reversal' THEN RAISE EXCEPTION 'account % is inactive', a.name USING ERRCODE = '22023'; END IF;
    IF a.kind = 'receivable' AND l ->> 'customer_id' IS NULL THEN RAISE EXCEPTION 'a receivable line needs a customer' USING ERRCODE = '22023'; END IF;
    IF a.kind = 'payable' AND l ->> 'supplier_id' IS NULL THEN RAISE EXCEPTION 'a payable line needs a supplier' USING ERRCODE = '22023'; END IF;
    n := n + 1;
    INSERT INTO public.acc_lines (seller_id, entry_id, line_no, account_id, debit, credit, customer_id, supplier_id, memo)
    VALUES (p_seller, v_id, n, a.id, v_d, v_c, (l ->> 'customer_id')::uuid, (l ->> 'supplier_id')::uuid, left(l ->> 'memo', 200));
  END LOOP;
  -- the deferred trigger checks the balance at commit; checked here too for a clear error now
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0) INTO v_d, v_c FROM public.acc_lines WHERE entry_id = v_id;
  IF n < 2 OR v_d <> v_c THEN
    RAISE EXCEPTION 'the entry does not balance (debit %, credit %)', v_d, v_c USING ERRCODE = '23514';
  END IF;
  RETURN v_id;
END $function$;
CREATE OR REPLACE FUNCTION app.acc_book_opening_stock(p_seller uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v numeric;
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_entries WHERE seller_id = p_seller) THEN RETURN; END IF;
  v := app.acc_stock_value(p_seller);
  IF v > 0 THEN
    PERFORM app.acc_post(p_seller, 'opening', (now() AT TIME ZONE app.business_tz())::date, 'ارزش موجودی کالا هنگام شروع دفاتر', NULL, NULL,
      jsonb_build_array(jsonb_build_object('account_id', app.acc_account(p_seller, 'inventory'), 'debit', v),
                        jsonb_build_object('account_id', app.acc_account(p_seller, 'capital'), 'credit', v)),
      'auto-opening-stock');
  END IF;
END $function$;
DROP FUNCTION IF EXISTS app.acc_gateway_account(uuid);
DROP FUNCTION IF EXISTS app.acc_imported_moves_value(uuid);
DROP FUNCTION IF EXISTS app.acc_system_posting();
DROP TABLE IF EXISTS public.acc_invoice_postings;
ALTER TABLE public.acc_settings DROP COLUMN IF EXISTS books_started_on;
