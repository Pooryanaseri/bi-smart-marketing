-- =============================================================================
-- 20261005000017_pdf_data_model_and_ingestion
-- Phase 0 alignment with the full project prompt (PDF §3 data model, §4 data
-- quality and ingestion).
--
--   * additive PDF columns: sellers (industry, city, region, timezone,
--     currency), customers (region, referral_code, referred_by_customer_id),
--     products (season, reorder_point, target_stock), invoices (campaign_id),
--     inventory_events (unit_cost, source, invoice_id); new customer_events.
--   * public.import_batch(kind, idempotency_key, rows): the single ingestion
--     path for customers, products and invoices. Normalises Persian/Arabic
--     digits, Iranian mobile numbers, SKUs and codes; detects duplicates;
--     validates invoice<->customer and item<->product; rejects products
--     without a cost price; maps cancel/return statuses (Persian too); reads
--     times without an offset in the seller's timezone; converts IRR/IRT.
--     Bad rows never stop a batch and leave nothing behind; every issue is
--     logged in import_errors with contact data masked. Idempotent per key
--     (GR-04); p_force re-processes. Owner (or a trusted app_worker job) only.
--   * stock follows imported invoices (sale / return / nothing when cancelled),
--     linked by inventory_events.invoice_id so a re-import never moves stock twice.
--   * public.data_quality_summary(): what the dashboard warns about.
--   * erasure (0014) now also clears region, referral_code and import issue
--     rows that carried the customer's old code.
-- =============================================================================

-- +migrate Up

-- ---------------------------------------------------------------------------
-- 1. PDF data model (§3), additive. Derived scores (RFM, CLV, churn, segment)
--    live in customer_metrics_daily, not as columns on customers.
-- ---------------------------------------------------------------------------
ALTER TABLE public.sellers
  ADD COLUMN industry   text,
  ADD COLUMN city       text,
  ADD COLUMN region     text,
  ADD COLUMN timezone   text NOT NULL DEFAULT 'Asia/Tehran',
  -- unit every money column of this seller is stored in; IRT = toman (not ISO, common in Iran)
  ADD COLUMN currency   text NOT NULL DEFAULT 'IRT' CHECK (currency IN ('IRT', 'IRR'));

ALTER TABLE public.customers
  ADD COLUMN region                  text,
  ADD COLUMN referral_code           text CHECK (referral_code IS NULL OR length(btrim(referral_code)) > 0),
  ADD COLUMN referred_by_customer_id uuid,
  ADD CONSTRAINT customers_seller_referral_code_key UNIQUE (seller_id, referral_code),
  ADD CONSTRAINT customers_referred_by_fk FOREIGN KEY (seller_id, referred_by_customer_id)
    REFERENCES public.customers (seller_id, id),
  ADD CONSTRAINT customers_not_self_referred CHECK (referred_by_customer_id IS DISTINCT FROM id);

ALTER TABLE public.products
  ADD COLUMN season        text CHECK (season IN ('spring', 'summer', 'autumn', 'winter', 'all')),
  ADD COLUMN reorder_point integer CHECK (reorder_point >= 0),
  ADD COLUMN target_stock  integer CHECK (target_stock >= 0);

ALTER TABLE public.invoices
  ADD COLUMN campaign_id uuid,
  ADD CONSTRAINT invoices_campaign_fk FOREIGN KEY (seller_id, campaign_id) REFERENCES public.campaigns (seller_id, id);
CREATE INDEX idx_invoices_seller_campaign ON public.invoices (seller_id, campaign_id) WHERE campaign_id IS NOT NULL;

ALTER TABLE public.inventory_events
  ADD COLUMN unit_cost  numeric(14, 2) CHECK (unit_cost >= 0),
  ADD COLUMN source     text NOT NULL DEFAULT 'manual' CHECK (source IN ('manual', 'invoice', 'import')),
  ADD COLUMN invoice_id uuid,
  ADD CONSTRAINT inventory_events_invoice_fk FOREIGN KEY (seller_id, invoice_id) REFERENCES public.invoices (seller_id, id);
CREATE INDEX idx_inventory_events_seller_invoice ON public.inventory_events (seller_id, invoice_id) WHERE invoice_id IS NOT NULL;

CREATE TABLE public.customer_events (
  id          uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  customer_id uuid NOT NULL,
  event_type  text NOT NULL CHECK (event_type IN ('viewed_product', 'added_to_cart', 'abandoned_cart', 'purchased',
                'returned', 'complained', 'reviewed', 'clicked_campaign', 'unsubscribed', 'referred_friend')),
  metadata    jsonb NOT NULL DEFAULT '{}'::jsonb,
  occurred_at timestamptz NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT customer_events_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id)
);
CREATE INDEX idx_customer_events_seller_customer_time ON public.customer_events (seller_id, customer_id, occurred_at DESC);
CREATE INDEX idx_customer_events_seller_type_time ON public.customer_events (seller_id, event_type, occurred_at DESC);
ALTER TABLE public.customer_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY customer_events_tenant_select ON public.customer_events FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customer_events_tenant_insert ON public.customer_events FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY customer_events_definer_tenant ON public.customer_events FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER customer_events_enforce_seller_id BEFORE INSERT OR UPDATE ON public.customer_events
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.customer_events FROM anon, authenticated;
GRANT SELECT, INSERT ON public.customer_events TO authenticated;          -- append-only for tenants
GRANT SELECT, INSERT ON public.customer_events TO app_definer;

-- ---------------------------------------------------------------------------
-- 2. Ingestion (§4): batches and per-row issues. Written only by import_batch().
-- ---------------------------------------------------------------------------
CREATE TABLE public.import_batches (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  kind            text NOT NULL CHECK (kind IN ('customers', 'products', 'invoices')),
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  status          text NOT NULL CHECK (status IN ('processing', 'completed', 'completed_with_errors')),
  summary         jsonb,
  attempts        integer NOT NULL DEFAULT 1,
  created_by      uuid,
  started_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  CONSTRAINT import_batches_seller_key UNIQUE (seller_id, idempotency_key),
  CONSTRAINT import_batches_seller_id_id_key UNIQUE (seller_id, id)
);
CREATE INDEX idx_import_batches_seller_started ON public.import_batches (seller_id, started_at DESC);

CREATE TABLE public.import_errors (
  id            uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  batch_id      uuid NOT NULL,
  row_number    integer NOT NULL,
  record_key    text,
  severity      text NOT NULL CHECK (severity IN ('error', 'warning')),
  code          text NOT NULL,
  field         text,
  value_preview text,                       -- masked for contact data (data minimisation)
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT import_errors_batch_fk FOREIGN KEY (seller_id, batch_id) REFERENCES public.import_batches (seller_id, id) ON DELETE CASCADE
);
CREATE INDEX idx_import_errors_seller_batch ON public.import_errors (seller_id, batch_id, row_number);
CREATE INDEX idx_import_errors_seller_created ON public.import_errors (seller_id, created_at);

ALTER TABLE public.import_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.import_errors ENABLE ROW LEVEL SECURITY;
CREATE POLICY import_batches_tenant_select ON public.import_batches FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY import_errors_tenant_select ON public.import_errors FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY import_batches_definer_tenant ON public.import_batches FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY import_errors_definer_tenant ON public.import_errors FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.import_batches, public.import_errors FROM anon, authenticated;
GRANT SELECT ON public.import_batches, public.import_errors TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.import_batches, public.import_errors TO app_definer;

-- the importer writes core tables as app_definer (RLS still scopes it to the caller's seller)
GRANT INSERT ON public.customers TO app_definer;
GRANT UPDATE (region, referral_code, referred_by_customer_id) ON public.customers TO app_definer;
GRANT INSERT, UPDATE ON public.products TO app_definer;
GRANT INSERT ON public.product_categories TO app_definer;
GRANT INSERT, UPDATE ON public.invoices TO app_definer;
GRANT INSERT, DELETE ON public.invoice_items TO app_definer;
GRANT INSERT, DELETE ON public.inventory_events TO app_definer;

-- ---------------------------------------------------------------------------
-- 3. Normalisation helpers (pure, immutable)
-- ---------------------------------------------------------------------------
CREATE FUNCTION app.normalize_digits(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT translate(p, '۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩', '01234567890123456789')
$$;

-- Iranian mobile numbers -> +989XXXXXXXXX; anything else -> NULL
CREATE FUNCTION app.normalize_phone(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE
    WHEN d ~ '^\+989[0-9]{9}$' THEN d
    WHEN d ~ '^00989[0-9]{9}$' THEN '+' || substr(d, 3)
    WHEN d ~ '^989[0-9]{9}$'   THEN '+' || d
    WHEN d ~ '^09[0-9]{9}$'    THEN '+98' || substr(d, 2)
    WHEN d ~ '^9[0-9]{9}$'     THEN '+98' || d
  END
  FROM (SELECT regexp_replace(app.normalize_digits(coalesce(p, '')), '[^0-9+]', '', 'g') AS d) x
$$;

CREATE FUNCTION app.normalize_code(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT nullif(upper(regexp_replace(btrim(app.normalize_digits(p)), '\s+', ' ', 'g')), '')
$$;

CREATE FUNCTION app.normalize_sku(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT nullif(upper(regexp_replace(btrim(app.normalize_digits(p)), '[\s_]+', '-', 'g')), '')
$$;

CREATE INDEX idx_customers_seller_normalized_phone ON public.customers (seller_id, app.normalize_phone(phone)) WHERE phone IS NOT NULL;

CREATE FUNCTION app.parse_amount(p text) RETURNS numeric
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE WHEN v ~ '^[0-9]+(\.[0-9]+)?$' THEN v::numeric END
  FROM (SELECT regexp_replace(app.normalize_digits(btrim(coalesce(p, ''))), '[,٬،\s]', '', 'g') AS v) x
$$;

CREATE FUNCTION app.parse_bool(p text) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE
    WHEN lower(btrim(p)) IN ('true', '1', 'yes', 'y', 'بله', 'آری', 'دارد') THEN true
    WHEN lower(btrim(p)) IN ('false', '0', 'no', 'n', 'خیر', 'ندارد') THEN false
  END
$$;

-- contact data is never stored in clear in error rows
CREATE FUNCTION app.mask_value(p text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE WHEN p IS NULL THEN NULL
              WHEN length(p) <= 4 THEN repeat('*', length(p))
              ELSE left(p, 2) || repeat('*', least(length(p) - 4, 12)) || right(p, 2) END
$$;

-- ---------------------------------------------------------------------------
-- 4. import_batch(kind, idempotency_key, rows)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.import_batch(p_kind text, p_idempotency_key text, p_rows jsonb, p_force boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

-- issue helper
CREATE FUNCTION app.issue(p_severity text, p_code text, p_field text, p_value text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT jsonb_build_object('severity', p_severity, 'code', p_code, 'field', p_field, 'value', left(p_value, 80))
$$;

-- ---- customers --------------------------------------------------------------
CREATE FUNCTION app.import_customer_row(p_seller uuid, r jsonb, p_seen text[],
  OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_phone text;  v_email text;  v_birth date;  v_consent boolean;
  cur public.customers%ROWTYPE;
  v_exists boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := app.normalize_code(r ->> 'code');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_code', 'code', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'code', key); fatal := true; outcome := 'error'; RETURN;
  END IF;

  IF nullif(btrim(r ->> 'phone'), '') IS NOT NULL THEN
    v_phone := app.normalize_phone(r ->> 'phone');
    IF v_phone IS NULL THEN issues := issues || app.issue('warning', 'invalid_phone', 'phone', app.mask_value(r ->> 'phone')); END IF;
  END IF;
  IF nullif(btrim(r ->> 'email'), '') IS NOT NULL THEN
    v_email := lower(btrim(r ->> 'email'));
    IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
      issues := issues || app.issue('warning', 'invalid_email', 'email', app.mask_value(v_email)); v_email := NULL;
    END IF;
  END IF;
  IF nullif(btrim(r ->> 'birth_date'), '') IS NOT NULL THEN
    BEGIN
      v_birth := app.normalize_digits(btrim(r ->> 'birth_date'))::date;
      IF v_birth > current_date OR v_birth < date '1900-01-01' THEN RAISE EXCEPTION 'out of range'; END IF;
    EXCEPTION WHEN OTHERS THEN
      v_birth := NULL; issues := issues || app.issue('warning', 'invalid_birth_date', 'birth_date', NULL);
    END;
  END IF;
  v_consent := app.parse_bool(r ->> 'marketing_consent');


  SELECT * INTO cur FROM public.customers WHERE seller_id = p_seller AND code = key FOR UPDATE;
  v_exists := FOUND;                                  -- PERFORM below resets FOUND
  IF v_exists AND cur.erased_at IS NOT NULL THEN
    issues := issues || app.issue('warning', 'erased_customer_skipped', 'code', NULL); outcome := 'skipped'; RETURN;
  END IF;

  PERFORM set_config('app.consent_source', 'import', true);
  IF NOT v_exists THEN
    INSERT INTO public.customers (seller_id, code, first_name, last_name, phone, email, birth_date, city, region, marketing_consent)
    VALUES (p_seller, key, nullif(btrim(r ->> 'first_name'), ''), nullif(btrim(r ->> 'last_name'), ''), v_phone, v_email,
            v_birth, nullif(btrim(r ->> 'city'), ''), nullif(btrim(r ->> 'region'), ''), coalesce(v_consent, false));
    outcome := 'inserted';
  ELSE
    -- an import never grants consent; it may record an opt-out
    IF v_consent IS TRUE AND NOT cur.marketing_consent THEN
      issues := issues || app.issue('warning', 'consent_not_granted_by_import', 'marketing_consent', NULL);
    END IF;
    UPDATE public.customers SET
      first_name = coalesce(nullif(btrim(r ->> 'first_name'), ''), first_name),
      last_name  = coalesce(nullif(btrim(r ->> 'last_name'), ''), last_name),
      phone      = coalesce(v_phone, phone),
      email      = coalesce(v_email, email),
      birth_date = coalesce(v_birth, birth_date),
      city       = coalesce(nullif(btrim(r ->> 'city'), ''), city),
      region     = coalesce(nullif(btrim(r ->> 'region'), ''), region),
      marketing_consent = CASE WHEN v_consent IS FALSE THEN false ELSE marketing_consent END
    WHERE seller_id = p_seller AND id = cur.id;
    outcome := 'updated';
  END IF;
  PERFORM set_config('app.consent_source', '', true);
END
$$;

-- ---- products ---------------------------------------------------------------
CREATE FUNCTION app.import_product_row(p_seller uuid, r jsonb, p_seen text[], p_currency text,
  OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_rate numeric;  v_cost numeric;  v_price numeric;  v_cat uuid;  v_season text;
  v_reorder integer;  v_target integer;  v_active boolean;
  cur public.products%ROWTYPE;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := app.normalize_sku(r ->> 'sku');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_sku', 'sku', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'sku', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_rate := app.currency_rate(r ->> 'currency', p_currency);
  IF v_rate IS NULL THEN
    issues := issues || app.issue('error', 'unsupported_currency', 'currency', r ->> 'currency'); fatal := true; outcome := 'error'; RETURN;
  END IF;

  IF nullif(btrim(r ->> 'cost_price'), '') IS NOT NULL THEN
    v_cost := app.parse_amount(r ->> 'cost_price') * v_rate;
    IF v_cost IS NULL THEN issues := issues || app.issue('error', 'invalid_amount', 'cost_price', r ->> 'cost_price'); fatal := true; END IF;
  END IF;
  IF nullif(btrim(r ->> 'sale_price'), '') IS NOT NULL THEN
    v_price := app.parse_amount(r ->> 'sale_price') * v_rate;
    IF v_price IS NULL THEN issues := issues || app.issue('error', 'invalid_amount', 'sale_price', r ->> 'sale_price'); fatal := true; END IF;
  END IF;
  v_season := CASE lower(btrim(coalesce(r ->> 'season', '')))
    WHEN '' THEN NULL WHEN 'spring' THEN 'spring' WHEN 'بهار' THEN 'spring' WHEN 'summer' THEN 'summer' WHEN 'تابستان' THEN 'summer'
    WHEN 'autumn' THEN 'autumn' WHEN 'fall' THEN 'autumn' WHEN 'پاییز' THEN 'autumn' WHEN 'winter' THEN 'winter' WHEN 'زمستان' THEN 'winter'
    WHEN 'all' THEN 'all' WHEN 'همه' THEN 'all' ELSE 'invalid' END;
  IF v_season = 'invalid' THEN v_season := NULL; issues := issues || app.issue('warning', 'invalid_season', 'season', r ->> 'season'); END IF;
  v_reorder := app.parse_amount(r ->> 'reorder_point')::integer;
  v_target  := app.parse_amount(r ->> 'target_stock')::integer;
  v_active  := app.parse_bool(r ->> 'active');
  IF fatal THEN outcome := 'error'; RETURN; END IF;

  SELECT * INTO cur FROM public.products WHERE seller_id = p_seller AND sku = key FOR UPDATE;
  IF NOT FOUND THEN
    IF nullif(btrim(r ->> 'name'), '') IS NULL THEN issues := issues || app.issue('error', 'missing_name', 'name', NULL); fatal := true; END IF;
    -- without a cost price net profit cannot be computed (PDF §4: no silent profit on incomplete data)
    IF v_cost IS NULL THEN issues := issues || app.issue('error', 'missing_cost', 'cost_price', NULL); fatal := true; END IF;
    IF v_price IS NULL THEN issues := issues || app.issue('error', 'missing_price', 'sale_price', NULL); fatal := true; END IF;
    IF fatal THEN outcome := 'error'; RETURN; END IF;
  END IF;
  IF coalesce(v_price, cur.sale_price) < coalesce(v_cost, cur.cost_price) THEN
    issues := issues || app.issue('warning', 'negative_margin', 'sale_price', NULL);
  END IF;

  IF nullif(btrim(r ->> 'category'), '') IS NOT NULL THEN
    SELECT id INTO v_cat FROM public.product_categories
     WHERE seller_id = p_seller AND lower(name) = lower(btrim(r ->> 'category')) ORDER BY created_at LIMIT 1;
    IF v_cat IS NULL THEN
      INSERT INTO public.product_categories (seller_id, name) VALUES (p_seller, btrim(r ->> 'category')) RETURNING id INTO v_cat;
    END IF;
  END IF;

  IF cur.id IS NULL THEN
    INSERT INTO public.products (seller_id, category_id, sku, name, cost_price, sale_price, is_active, season, reorder_point, target_stock)
    VALUES (p_seller, v_cat, key, btrim(r ->> 'name'), v_cost, v_price, coalesce(v_active, true), v_season, v_reorder, v_target);
    outcome := 'inserted';
  ELSE
    UPDATE public.products SET
      category_id = coalesce(v_cat, category_id), name = coalesce(nullif(btrim(r ->> 'name'), ''), name),
      cost_price = coalesce(v_cost, cost_price), sale_price = coalesce(v_price, sale_price),
      is_active = coalesce(v_active, is_active), season = coalesce(v_season, season),
      reorder_point = coalesce(v_reorder, reorder_point), target_stock = coalesce(v_target, target_stock)
    WHERE seller_id = p_seller AND id = cur.id;
    outcome := 'updated';
  END IF;
END
$$;

-- amounts arrive in IRR or IRT; stored in the seller's currency
CREATE FUNCTION app.currency_rate(p_from text, p_to text) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT CASE
    WHEN nullif(btrim(coalesce(p_from, '')), '') IS NULL THEN 1
    WHEN upper(btrim(p_from)) IN ('IRT', 'TOMAN', 'تومان') THEN CASE p_to WHEN 'IRT' THEN 1 WHEN 'IRR' THEN 10 END
    WHEN upper(btrim(p_from)) IN ('IRR', 'RIAL', 'ریال') THEN CASE p_to WHEN 'IRR' THEN 1 WHEN 'IRT' THEN 0.1 END
  END
$$;

-- ---- invoices (one row = one invoice with an "items" array) -----------------
CREATE FUNCTION app.import_invoice_row(p_seller uuid, r jsonb, p_seen text[], p_tz text, p_currency text,
  OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
LANGUAGE plpgsql
SET search_path = ''
AS $$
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
$$;

-- ---------------------------------------------------------------------------
-- 5. Data quality (§4: never show RFM/profit on incomplete data without a warning)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.data_quality_summary()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'products_without_cost', (SELECT count(*) FROM public.products p WHERE p.is_active AND p.cost_price = 0),
    'products_negative_margin', (SELECT count(*) FROM public.products p WHERE p.is_active AND p.sale_price < p.cost_price),
    'invoices_total_mismatch', (SELECT count(*) FROM public.invoices i
        WHERE abs(i.total_amount - (i.subtotal - i.discount_amount + i.shipping_cost + i.tax_amount)) > 1),
    'invoices_without_items', (SELECT count(*) FROM public.invoices i
        WHERE NOT EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id)),
    'customers_without_contact', (SELECT count(*) FROM public.customers c
        WHERE c.erased_at IS NULL AND c.phone IS NULL AND c.email IS NULL),
    'last_purchase_at', (SELECT max(i.purchased_at) FROM public.invoices i),
    'last_import', (SELECT jsonb_build_object('kind', b.kind, 'status', b.status, 'finished_at', b.finished_at,
                                              'rejected', (b.summary ->> 'rejected')::int, 'warnings', (b.summary ->> 'warnings')::int)
                      FROM public.import_batches b ORDER BY b.started_at DESC LIMIT 1),
    'open_import_errors', (SELECT count(*) FROM public.import_errors e WHERE e.severity = 'error'
                             AND e.created_at > now() - interval '30 days')
  )
$$;
REVOKE ALL ON FUNCTION public.data_quality_summary() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.data_quality_summary() TO authenticated;

-- ownership and grants for the importer
GRANT CREATE ON SCHEMA public, app TO app_definer;
ALTER FUNCTION public.import_batch(text, text, jsonb, boolean) OWNER TO app_definer;
ALTER FUNCTION app.import_customer_row(uuid, jsonb, text[]) OWNER TO app_definer;
ALTER FUNCTION app.import_product_row(uuid, jsonb, text[], text) OWNER TO app_definer;
ALTER FUNCTION app.import_invoice_row(uuid, jsonb, text[], text, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public, app FROM app_definer;
REVOKE ALL ON FUNCTION app.import_customer_row(uuid, jsonb, text[]), app.import_product_row(uuid, jsonb, text[], text),
                       app.import_invoice_row(uuid, jsonb, text[], text, text), app.issue(text, text, text, text),
                       app.currency_rate(text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.issue(text, text, text, text), app.currency_rate(text, text) TO app_definer;
REVOKE ALL ON FUNCTION public.import_batch(text, text, jsonb, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.import_batch(text, text, jsonb, boolean) TO authenticated, app_worker;

-- erasure covers the new identifying columns
CREATE OR REPLACE FUNCTION app.guard_customer_erasure() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  -- Both conditions: the flag is set inside erase_customer(), and that function
  -- runs as app_definer. A client that sets the GUC itself is still refused.
  v_erasing boolean := coalesce(current_setting('app.erasing', true), '') = 'on'
                       AND current_user = 'app_definer';
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF (NEW.erased_at IS NOT NULL OR NEW.erased_by IS NOT NULL) THEN
      RAISE EXCEPTION 'erased_at can only be set by erase_customer()' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF (NEW.erased_at IS DISTINCT FROM OLD.erased_at OR NEW.erased_by IS DISTINCT FROM OLD.erased_by)
     AND NOT v_erasing THEN
    RAISE EXCEPTION 'erased_at can only be set by erase_customer()' USING ERRCODE = '42501';
  END IF;

  IF OLD.erased_at IS NOT NULL AND (
       NEW.first_name IS NOT NULL OR NEW.last_name IS NOT NULL OR NEW.phone IS NOT NULL OR
       NEW.email IS NOT NULL OR NEW.birth_date IS NOT NULL OR NEW.city IS NOT NULL OR
       NEW.region IS NOT NULL OR NEW.referral_code IS NOT NULL OR
       NEW.code IS DISTINCT FROM OLD.code OR NEW.erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer % was erased; identifying data cannot be restored', OLD.id USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;

CREATE OR REPLACE FUNCTION public.erase_customer(p_customer_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller     uuid := app.require_seller();
  v_user       uuid := app.current_user_id();
  v_was_erased timestamptz;
  v_old_code   text;
  v_suppressed integer;
  v_at         timestamptz := now();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can erase customer data' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 5 THEN
    RAISE EXCEPTION 'a reason is required for erasure' USING ERRCODE = '22023';
  END IF;

  SELECT erased_at, code INTO v_was_erased, v_old_code FROM public.customers
   WHERE seller_id = v_seller AND id = p_customer_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_was_erased IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_erased', 'erased_at', v_was_erased);
  END IF;

  PERFORM set_config('app.erasing', 'on', true);
  PERFORM set_config('app.consent_source', 'system', true);
  PERFORM set_config('app.consent_evidence', 'erasure: ' || left(btrim(p_reason), 200), true);
  UPDATE public.customers
     SET first_name = NULL, last_name = NULL, phone = NULL, email = NULL, birth_date = NULL, city = NULL,
         region = NULL, referral_code = NULL,
         code = 'erased-' || left(md5(id::text), 12),
         marketing_consent = false, archived_for_marketing = true,
         erased_at = v_at, erased_by = v_user
   WHERE seller_id = v_seller AND id = p_customer_id;
  PERFORM set_config('app.erasing', '', true);
  PERFORM set_config('app.consent_source', '', true);
  PERFORM set_config('app.consent_evidence', '', true);

  -- import issue rows referenced the customer by its old code (migration 0017)
  UPDATE public.import_errors SET record_key = NULL, value_preview = NULL
   WHERE seller_id = v_seller AND record_key = v_old_code;

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'erased', next_attempt_at = NULL
   WHERE seller_id = v_seller AND customer_id = p_customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_suppressed = ROW_COUNT;

  PERFORM app.audit_append(v_seller, 'customer.erased', 'customer', p_customer_id, NULL,
                           jsonb_build_object('reason', left(btrim(p_reason), 200), 'erased_at', v_at,
                                              'pending_messages_suppressed', v_suppressed));

  RETURN jsonb_build_object('status', 'erased', 'erased_at', v_at, 'pending_messages_suppressed', v_suppressed);
END
$$;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.import_batches) OR EXISTS (SELECT 1 FROM public.customer_events)
      OR EXISTS (SELECT 1 FROM public.inventory_events WHERE invoice_id IS NOT NULL))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0017: import history, customer events or invoice-linked stock exist (use --allow-data-loss after exporting)';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION app.guard_customer_erasure() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  -- Both conditions: the flag is set inside erase_customer(), and that function
  -- runs as app_definer. A client that sets the GUC itself is still refused.
  v_erasing boolean := coalesce(current_setting('app.erasing', true), '') = 'on'
                       AND current_user = 'app_definer';
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF (NEW.erased_at IS NOT NULL OR NEW.erased_by IS NOT NULL) THEN
      RAISE EXCEPTION 'erased_at can only be set by erase_customer()' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF (NEW.erased_at IS DISTINCT FROM OLD.erased_at OR NEW.erased_by IS DISTINCT FROM OLD.erased_by)
     AND NOT v_erasing THEN
    RAISE EXCEPTION 'erased_at can only be set by erase_customer()' USING ERRCODE = '42501';
  END IF;

  IF OLD.erased_at IS NOT NULL AND (
       NEW.first_name IS NOT NULL OR NEW.last_name IS NOT NULL OR NEW.phone IS NOT NULL OR
       NEW.email IS NOT NULL OR NEW.birth_date IS NOT NULL OR NEW.city IS NOT NULL OR
       NEW.code IS DISTINCT FROM OLD.code OR NEW.erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer % was erased; identifying data cannot be restored', OLD.id USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;

CREATE OR REPLACE FUNCTION public.erase_customer(p_customer_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller     uuid := app.require_seller();
  v_user       uuid := app.current_user_id();
  v_was_erased timestamptz;
  v_suppressed integer;
  v_at         timestamptz := now();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can erase customer data' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 5 THEN
    RAISE EXCEPTION 'a reason is required for erasure' USING ERRCODE = '22023';
  END IF;

  SELECT erased_at INTO v_was_erased FROM public.customers
   WHERE seller_id = v_seller AND id = p_customer_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_was_erased IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_erased', 'erased_at', v_was_erased);
  END IF;

  PERFORM set_config('app.erasing', 'on', true);
  PERFORM set_config('app.consent_source', 'system', true);
  PERFORM set_config('app.consent_evidence', 'erasure: ' || left(btrim(p_reason), 200), true);
  UPDATE public.customers
     SET first_name = NULL, last_name = NULL, phone = NULL, email = NULL, birth_date = NULL, city = NULL,
         code = 'erased-' || left(md5(id::text), 12),
         marketing_consent = false, archived_for_marketing = true,
         erased_at = v_at, erased_by = v_user
   WHERE seller_id = v_seller AND id = p_customer_id;
  PERFORM set_config('app.erasing', '', true);
  PERFORM set_config('app.consent_source', '', true);
  PERFORM set_config('app.consent_evidence', '', true);

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'erased', next_attempt_at = NULL
   WHERE seller_id = v_seller AND customer_id = p_customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_suppressed = ROW_COUNT;

  PERFORM app.audit_append(v_seller, 'customer.erased', 'customer', p_customer_id, NULL,
                           jsonb_build_object('reason', left(btrim(p_reason), 200), 'erased_at', v_at,
                                              'pending_messages_suppressed', v_suppressed));

  RETURN jsonb_build_object('status', 'erased', 'erased_at', v_at, 'pending_messages_suppressed', v_suppressed);
END
$$;

DROP FUNCTION IF EXISTS public.data_quality_summary();
DROP FUNCTION IF EXISTS public.import_batch(text, text, jsonb, boolean);
DROP FUNCTION IF EXISTS app.import_invoice_row(uuid, jsonb, text[], text, text);
DROP FUNCTION IF EXISTS app.import_product_row(uuid, jsonb, text[], text);
DROP FUNCTION IF EXISTS app.import_customer_row(uuid, jsonb, text[]);
DROP FUNCTION IF EXISTS app.currency_rate(text, text);
DROP FUNCTION IF EXISTS app.issue(text, text, text, text);
DROP INDEX IF EXISTS public.idx_customers_seller_normalized_phone;
DROP FUNCTION IF EXISTS app.mask_value(text);
DROP FUNCTION IF EXISTS app.parse_bool(text);
DROP FUNCTION IF EXISTS app.parse_amount(text);
DROP FUNCTION IF EXISTS app.normalize_sku(text);
DROP FUNCTION IF EXISTS app.normalize_code(text);
DROP FUNCTION IF EXISTS app.normalize_phone(text);
DROP FUNCTION IF EXISTS app.normalize_digits(text);

REVOKE INSERT, DELETE ON public.inventory_events FROM app_definer;
REVOKE INSERT, DELETE ON public.invoice_items FROM app_definer;
REVOKE INSERT, UPDATE ON public.invoices FROM app_definer;
REVOKE INSERT ON public.product_categories FROM app_definer;
REVOKE INSERT, UPDATE ON public.products FROM app_definer;
REVOKE INSERT ON public.customers FROM app_definer;

DROP POLICY IF EXISTS import_errors_definer_tenant ON public.import_errors;
DROP POLICY IF EXISTS import_batches_definer_tenant ON public.import_batches;
DROP POLICY IF EXISTS import_errors_tenant_select ON public.import_errors;
DROP POLICY IF EXISTS import_batches_tenant_select ON public.import_batches;
DROP TABLE IF EXISTS public.import_errors;
DROP TABLE IF EXISTS public.import_batches;

DROP TRIGGER IF EXISTS customer_events_enforce_seller_id ON public.customer_events;
DROP POLICY IF EXISTS customer_events_definer_tenant ON public.customer_events;
DROP POLICY IF EXISTS customer_events_tenant_insert ON public.customer_events;
DROP POLICY IF EXISTS customer_events_tenant_select ON public.customer_events;
DROP TABLE IF EXISTS public.customer_events;

DROP INDEX IF EXISTS public.idx_inventory_events_seller_invoice;
ALTER TABLE public.inventory_events DROP CONSTRAINT IF EXISTS inventory_events_invoice_fk,
  DROP COLUMN IF EXISTS invoice_id, DROP COLUMN IF EXISTS source, DROP COLUMN IF EXISTS unit_cost;
DROP INDEX IF EXISTS public.idx_invoices_seller_campaign;
ALTER TABLE public.invoices DROP CONSTRAINT IF EXISTS invoices_campaign_fk, DROP COLUMN IF EXISTS campaign_id;
ALTER TABLE public.products DROP COLUMN IF EXISTS target_stock, DROP COLUMN IF EXISTS reorder_point, DROP COLUMN IF EXISTS season;
ALTER TABLE public.customers DROP CONSTRAINT IF EXISTS customers_not_self_referred,
  DROP CONSTRAINT IF EXISTS customers_referred_by_fk, DROP CONSTRAINT IF EXISTS customers_seller_referral_code_key,
  DROP COLUMN IF EXISTS referred_by_customer_id, DROP COLUMN IF EXISTS referral_code, DROP COLUMN IF EXISTS region;
ALTER TABLE public.sellers DROP COLUMN IF EXISTS currency, DROP COLUMN IF EXISTS timezone, DROP COLUMN IF EXISTS region,
  DROP COLUMN IF EXISTS city, DROP COLUMN IF EXISTS industry;
