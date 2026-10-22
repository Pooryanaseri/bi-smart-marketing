-- =============================================================================
-- 20261005000073_import_speed
-- Imports measured on a store with 50k customers: 2,000 customers 6.5 s and
-- 1,000 invoices 6.5 s + 18.3 s of ledger posting at commit. Causes and fixes:
-- - import_batch (customers): the possible-duplicate check normalized every
--   phone of the store once per batch (an index on app.normalize_phone(phone)
--   is not usable under row-level security: the function is not leakproof).
--   customers.phone_norm (generated, stored) + index (seller_id, phone_norm):
--   one index lookup per imported row. The unusable index is dropped.
-- - app.claimed_membership_role(): ran in every policy check and row trigger
--   (46,000 membership lookups for 1,000 invoices). Now memoized for the
--   transaction and the exact claims (md5); the memo is cleared by any change
--   to seller_members or sellers (statement triggers), so revocation still
--   counts at once. Same result in every case; only repeated lookups go.
-- - app.current_seller_id(): the same memo per transaction, claims and role
--   setting (42,000 calls for 1,000 invoices, each re-reading the claims).
-- - acc_sync_invoice: acc_ensure_chart only while the books have no entry.
-- - invoices_acc_sync: fires on the columns the posting depends on (status,
--   amounts, date, wallet amount, payment method, customer, posted entry),
--   not on unrelated updates (referral, campaign, updated_at).
-- Down: previous definitions, trigger and no memo triggers.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.customers ADD COLUMN phone_norm text GENERATED ALWAYS AS (app.normalize_phone(phone)) STORED;
CREATE INDEX idx_customers_seller_phone_norm ON public.customers (seller_id, phone_norm) WHERE phone_norm IS NOT NULL;
DROP INDEX public.idx_customers_seller_normalized_phone;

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
CREATE OR REPLACE FUNCTION app.claimed_membership_role()
 RETURNS text
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0073: the membership behind the claims, looked up once per transaction and identity instead of in every policy check
-- and row trigger (a 1000-invoice import made 46,000 lookups). The memo is transaction-local, keyed by a hash of the
-- exact claims (other claims = another lookup), and cleared by any change to seller_members or sellers, so a revoked
-- membership counts at once, also inside the same transaction.
DECLARE
  v_claims text := coalesce(nullif(current_setting('request.jwt.claim', true), ''), nullif(current_setting('request.jwt.claims', true), ''));
  v_key    text;
  v_memo   text := current_setting('app.membership_memo', true);
  v_role   text;
BEGIN
  IF v_claims IS NULL THEN RETURN NULL; END IF;
  v_key := md5(v_claims) || ':';
  IF v_memo IS NOT NULL AND left(v_memo, 33) = v_key THEN
    RETURN nullif(substr(v_memo, 34), '');
  END IF;
  SELECT sm.role INTO v_role
    FROM public.seller_members sm
    JOIN public.sellers s ON s.id = sm.seller_id AND s.status = 'active'
   WHERE sm.user_id = nullif(v_claims::jsonb ->> 'sub', '')::uuid
     AND sm.seller_id = nullif(v_claims::jsonb ->> 'seller_id', '')::uuid
     AND sm.status = 'active';
  PERFORM set_config('app.membership_memo', v_key || coalesce(v_role, ''), true);
  RETURN v_role;
END
$function$;
CREATE OR REPLACE FUNCTION app.current_seller_id()
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
-- 0073: same answer as before (the claimed seller for a trusted server role or an active member, else NULL), worked out
-- once per transaction, identity and database role instead of in every policy check and row trigger (42,000 times for
-- 1,000 imported invoices). Transaction-local, keyed by a hash of the claims and the role setting, cleared with the
-- membership memo by any change to seller_members or sellers.
DECLARE
  v_claims  text := coalesce(nullif(current_setting('request.jwt.claim', true), ''), nullif(current_setting('request.jwt.claims', true), ''));
  v_key     text;
  v_memo    text := current_setting('app.seller_memo', true);
  v_claimed uuid;
  v         uuid;
BEGIN
  IF v_claims IS NULL THEN RETURN NULL; END IF;
  v_key := md5(v_claims || '|' || coalesce(current_setting('role', true), '')) || ':';
  IF v_memo IS NOT NULL AND left(v_memo, 33) = v_key THEN
    RETURN nullif(substr(v_memo, 34), '')::uuid;
  END IF;
  v_claimed := nullif(v_claims::jsonb ->> 'seller_id', '')::uuid;
  v := CASE WHEN v_claimed IS NULL THEN NULL
            WHEN app.is_trusted_server_role() THEN v_claimed
            WHEN app.claimed_membership_role() IS NOT NULL THEN v_claimed END;
  PERFORM set_config('app.seller_memo', v_key || coalesce(v::text, ''), true);
  RETURN v;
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
    -- 0073: the chart and the opening stock are set up before the first entry; once the books have entries this is a no-op,
    -- so it is not repeated for every imported invoice
    IF NOT EXISTS (SELECT 1 FROM public.acc_entries WHERE seller_id = p_seller) THEN PERFORM app.acc_ensure_chart(p_seller); END IF;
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

/** Any change to memberships or sellers clears the transaction's membership memo (0073). */
CREATE FUNCTION app.clear_membership_memo() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  PERFORM set_config('app.membership_memo', '', true);
  PERFORM set_config('app.seller_memo', '', true);
  RETURN NULL;
END $$;
CREATE TRIGGER seller_members_clear_memo AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.seller_members
  FOR EACH STATEMENT EXECUTE FUNCTION app.clear_membership_memo();
CREATE TRIGGER sellers_clear_memo AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.sellers
  FOR EACH STATEMENT EXECUTE FUNCTION app.clear_membership_memo();

DROP TRIGGER invoices_acc_sync ON public.invoices;
CREATE CONSTRAINT TRIGGER invoices_acc_sync
  AFTER INSERT OR UPDATE OF status, subtotal, discount_amount, shipping_cost, tax_amount, total_amount, purchased_at,
                            wallet_amount, payment_method, customer_id, posted_entry_id
  ON public.invoices DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.posted_entry_id IS NULL)
  EXECUTE FUNCTION app.acc_sync_invoice_trigger();

-- +migrate Down

DROP TRIGGER invoices_acc_sync ON public.invoices;
CREATE CONSTRAINT TRIGGER invoices_acc_sync AFTER INSERT OR UPDATE ON public.invoices DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.posted_entry_id IS NULL)) EXECUTE FUNCTION app.acc_sync_invoice_trigger();
DROP TRIGGER IF EXISTS sellers_clear_memo ON public.sellers;
DROP TRIGGER IF EXISTS seller_members_clear_memo ON public.seller_members;
DROP FUNCTION IF EXISTS app.clear_membership_memo();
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
    SELECT DISTINCT ON (k.rn) v_seller, v_batch.id, k.rn, k.key, 'warning', 'possible_duplicate_customer', 'phone', o.code
      FROM unnest(v_seen, v_seen_row) AS k(key, rn)
      JOIN public.customers c ON c.seller_id = v_seller AND c.code = k.key AND c.phone IS NOT NULL
      JOIN public.customers o ON o.seller_id = v_seller AND o.phone IS NOT NULL AND o.code <> c.code
                             AND app.normalize_phone(o.phone) = app.normalize_phone(c.phone)
     ORDER BY k.rn, o.code;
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
CREATE OR REPLACE FUNCTION app.claimed_membership_role()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT sm.role
  FROM public.seller_members sm
  JOIN public.sellers s ON s.id = sm.seller_id AND s.status = 'active'
  WHERE sm.user_id = app.current_user_id()
    AND sm.seller_id = nullif(app.current_claims() ->> 'seller_id', '')::uuid
    AND sm.status = 'active'
$function$;
CREATE OR REPLACE FUNCTION app.current_seller_id()
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN x.claimed IS NULL THEN NULL
    WHEN app.is_trusted_server_role() THEN x.claimed
    WHEN app.claimed_membership_role() IS NOT NULL THEN x.claimed
  END
  FROM (SELECT app.raw_claimed_seller_id() AS claimed) x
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
CREATE INDEX idx_customers_seller_normalized_phone ON public.customers USING btree (seller_id, app.normalize_phone(phone)) WHERE (phone IS NOT NULL);
DROP INDEX IF EXISTS public.idx_customers_seller_phone_norm;
ALTER TABLE public.customers DROP COLUMN IF EXISTS phone_norm;
