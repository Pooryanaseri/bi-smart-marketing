-- =============================================================================
-- 20261005000038_competitor_tracking
-- Phase 5 (part 1): competitor price tracking without any external access
-- (PDF §17, §20 Competitors API, §3 data model "Competitor Tracking").
--
-- Legal boundary (PDF §17 / scraping rules): official APIs first, respect ToS
-- and rate limits, never bypass authentication, store only the fields needed,
-- a kill switch for every external connector, Ghost Shopper only after legal
-- review. This migration therefore builds the tracking, the manual / CSV price
-- entry, the alerts and the connector machinery (queue, rate limit, backoff,
-- circuit breaker, kill switch); an external connector can only be enabled by
-- the owner with a recorded legal attestation, and no network adapter ships.
--
-- competitor_tracking               PDF columns: product, competitor, source,
--                                   URL / identifier, last and current price,
--                                   availability, checked_at, error_count, status
-- competitor_price_observations     every observed price (manual, csv, adapter)
-- competitor_connectors             per seller and source: enabled, legal
--                                   attestation, rate limit, failures, circuit
-- competitor_checks                 the check queue (attempts, backoff)
-- public.competitor_alerts(as_of)   competitor below our price or a significant
--                                   change; recommendation from the margin:
--                                   price review / bundle / service perk / no
--                                   action - never an automatic price change
-- Down: refused while tracked products exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.analytics_settings
  ADD COLUMN competitor_gap_pct numeric(5, 2) NOT NULL DEFAULT 3 CHECK (competitor_gap_pct BETWEEN 0 AND 100),
  ADD COLUMN competitor_change_pct numeric(5, 2) NOT NULL DEFAULT 5 CHECK (competitor_change_pct BETWEEN 0 AND 100),
  ADD COLUMN competitor_stale_days integer NOT NULL DEFAULT 7 CHECK (competitor_stale_days BETWEEN 1 AND 90);

CREATE TABLE public.competitor_tracking (
  id                            uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id                     uuid NOT NULL REFERENCES public.sellers (id),
  product_id                    uuid NOT NULL,
  competitor_name               text NOT NULL CHECK (length(btrim(competitor_name)) BETWEEN 1 AND 120),
  source                        text NOT NULL CHECK (source ~ '^[a-z][a-z0-9_]{1,30}$'),
  source_url                    text CHECK (source_url IS NULL OR (source_url ~ '^https://[^/@\s]+(/\S*)?$' AND length(source_url) <= 500)),
  competitor_product_identifier text CHECK (competitor_product_identifier IS NULL OR length(competitor_product_identifier) <= 120),
  last_price                    numeric(14, 2) CHECK (last_price > 0),
  current_price                 numeric(14, 2) CHECK (current_price > 0),
  currency                      text NOT NULL DEFAULT 'IRT' CHECK (currency IN ('IRT', 'IRR')),
  availability                  text NOT NULL DEFAULT 'unknown' CHECK (availability IN ('in_stock', 'out_of_stock', 'unknown')),
  checked_at                    timestamptz,
  error_count                   integer NOT NULL DEFAULT 0 CHECK (error_count >= 0),
  status                        text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'paused', 'error', 'removed')),
  created_by                    uuid,
  created_at                    timestamptz NOT NULL DEFAULT now(),
  updated_at                    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT competitor_tracking_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT competitor_tracking_product_fk FOREIGN KEY (seller_id, product_id) REFERENCES public.products (seller_id, id),
  CONSTRAINT competitor_tracking_target CHECK (source_url IS NOT NULL OR competitor_product_identifier IS NOT NULL OR source = 'manual')
);
CREATE UNIQUE INDEX competitor_tracking_unique ON public.competitor_tracking
  (seller_id, product_id, source, lower(competitor_name), coalesce(source_url, ''), coalesce(competitor_product_identifier, ''))
  WHERE status <> 'removed';
CREATE INDEX idx_competitor_tracking_seller_product ON public.competitor_tracking (seller_id, product_id);
CREATE INDEX idx_competitor_tracking_seller_checked ON public.competitor_tracking (seller_id, checked_at);

CREATE TABLE public.competitor_price_observations (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  tracking_id     uuid NOT NULL,
  price           numeric(14, 2) NOT NULL CHECK (price > 0),
  availability    text NOT NULL CHECK (availability IN ('in_stock', 'out_of_stock', 'unknown')),
  observed_at     timestamptz NOT NULL,
  origin          text NOT NULL CHECK (origin ~ '^(manual|csv|adapter:[a-z][a-z0-9_]{1,30})$'),
  recorded_by     uuid,
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT competitor_price_observations_tracking_fk FOREIGN KEY (seller_id, tracking_id) REFERENCES public.competitor_tracking (seller_id, id),
  CONSTRAINT competitor_price_observations_idempotency UNIQUE (seller_id, idempotency_key)
);
CREATE INDEX idx_competitor_obs_tracking_time ON public.competitor_price_observations (seller_id, tracking_id, observed_at DESC);

CREATE TABLE public.competitor_connectors (
  id                    uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id             uuid NOT NULL REFERENCES public.sellers (id),
  source                text NOT NULL CHECK (source ~ '^[a-z][a-z0-9_]{1,30}$'),
  enabled               boolean NOT NULL DEFAULT false,
  legal_attestation     text,
  legal_attested_by     uuid,
  legal_attested_at     timestamptz,
  rate_limit_per_minute integer NOT NULL DEFAULT 6 CHECK (rate_limit_per_minute BETWEEN 1 AND 60),
  consecutive_failures  integer NOT NULL DEFAULT 0 CHECK (consecutive_failures >= 0),
  circuit_open_until    timestamptz,
  last_success_at       timestamptz,
  last_error            text,
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT competitor_connectors_unique UNIQUE (seller_id, source),
  -- an external connector is never on without a recorded legal attestation (PDF §17)
  CONSTRAINT competitor_connectors_legal CHECK (NOT enabled OR (legal_attestation IS NOT NULL AND legal_attested_by IS NOT NULL)),
  CONSTRAINT competitor_connectors_external CHECK (source NOT IN ('manual', 'csv'))
);

CREATE TABLE public.competitor_checks (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  tracking_id     uuid NOT NULL,
  status          text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'done', 'failed', 'skipped')),
  attempts        integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 10),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  started_at      timestamptz,
  finished_at     timestamptz,
  error           text,
  requested_by    uuid,
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT competitor_checks_tracking_fk FOREIGN KEY (seller_id, tracking_id) REFERENCES public.competitor_tracking (seller_id, id),
  CONSTRAINT competitor_checks_idempotency UNIQUE (seller_id, idempotency_key)
);
CREATE INDEX idx_competitor_checks_due ON public.competitor_checks (seller_id, status, next_attempt_at);
-- one open check per tracked product
CREATE UNIQUE INDEX competitor_checks_one_open ON public.competitor_checks (seller_id, tracking_id) WHERE status IN ('queued', 'running');

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['competitor_tracking', 'competitor_price_observations', 'competitor_connectors', 'competitor_checks'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()))', t || '_tenant_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR ALL TO app_definer USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()))', t || '_definer_tenant', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id()', t || '_enforce_seller_id', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM anon, authenticated', t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated', t);
    EXECUTE format('GRANT SELECT, INSERT ON public.%I TO app_definer', t);
  END LOOP;
END $$;
GRANT UPDATE (last_price, current_price, availability, checked_at, error_count, status, updated_at) ON public.competitor_tracking TO app_definer;
GRANT UPDATE (enabled, legal_attestation, legal_attested_by, legal_attested_at, rate_limit_per_minute, consecutive_failures,
              circuit_open_until, last_success_at, last_error, updated_at) ON public.competitor_connectors TO app_definer;
GRANT UPDATE (status, attempts, next_attempt_at, started_at, finished_at, error) ON public.competitor_checks TO app_definer;
CREATE TRIGGER competitor_tracking_audit AFTER INSERT OR UPDATE OF status ON public.competitor_tracking
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('competitor_tracking', 'seller_id', 'product_id,competitor_name,source,source_url,status');
CREATE TRIGGER competitor_connectors_audit AFTER INSERT OR UPDATE OF enabled, legal_attestation ON public.competitor_connectors
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('competitor_connector', 'seller_id', 'source,enabled,legal_attestation,rate_limit_per_minute');

/** A member starts tracking a competitor's offer of one of the seller's products (PDF: POST /competitors/tracked-products). */
CREATE FUNCTION public.track_competitor_product(p_product_id uuid, p_competitor_name text, p_source text, p_source_url text DEFAULT NULL,
                                                p_identifier text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  v_id     uuid;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'a signed-in member tracks competitors' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.products WHERE seller_id = v_seller AND id = p_product_id) THEN
    RAISE EXCEPTION 'product not found' USING ERRCODE = 'P0002';
  END IF;
  SELECT id INTO v_id FROM public.competitor_tracking
   WHERE seller_id = v_seller AND product_id = p_product_id AND source = p_source AND lower(competitor_name) = lower(btrim(p_competitor_name))
     AND coalesce(source_url, '') = coalesce(p_source_url, '') AND coalesce(competitor_product_identifier, '') = coalesce(p_identifier, '')
     AND status <> 'removed';
  IF FOUND THEN RETURN jsonb_build_object('tracking_id', v_id, 'duplicate', true); END IF;
  INSERT INTO public.competitor_tracking (seller_id, product_id, competitor_name, source, source_url, competitor_product_identifier, created_by)
  VALUES (v_seller, p_product_id, btrim(p_competitor_name), p_source, nullif(btrim(p_source_url), ''), nullif(btrim(p_identifier), ''), v_user)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('tracking_id', v_id, 'duplicate', false);
END
$$;

/**
 * Records one observed competitor price. Members record manual / CSV prices; the worker records adapter results
 * (origin adapter:<source>, only through complete_competitor_check). The previous current price becomes last_price;
 * an older observation than the current one is kept in history but does not overwrite the current price. Idempotent per key.
 */
CREATE FUNCTION app.record_competitor_price_internal(p_seller uuid, p_tracking_id uuid, p_price numeric, p_availability text,
                                                     p_observed_at timestamptz, p_origin text, p_user uuid, p_key text)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  t    public.competitor_tracking%ROWTYPE;
  v_id uuid;
BEGIN
  SELECT id INTO v_id FROM public.competitor_price_observations WHERE seller_id = p_seller AND idempotency_key = p_key;
  IF FOUND THEN RETURN jsonb_build_object('observation_id', v_id, 'duplicate', true); END IF;
  SELECT * INTO t FROM public.competitor_tracking WHERE seller_id = p_seller AND id = p_tracking_id FOR UPDATE;
  IF NOT FOUND OR t.status = 'removed' THEN RAISE EXCEPTION 'tracked product not found' USING ERRCODE = 'P0002'; END IF;
  IF p_observed_at > now() + interval '5 minutes' THEN RAISE EXCEPTION 'an observation cannot be in the future' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.competitor_price_observations (seller_id, tracking_id, price, availability, observed_at, origin, recorded_by, idempotency_key)
  VALUES (p_seller, t.id, p_price, coalesce(p_availability, 'unknown'), p_observed_at, p_origin, p_user, p_key)
  RETURNING id INTO v_id;
  IF t.checked_at IS NULL OR p_observed_at >= t.checked_at THEN
    UPDATE public.competitor_tracking
       SET last_price = t.current_price, current_price = p_price, availability = coalesce(p_availability, 'unknown'),
           checked_at = p_observed_at, error_count = 0, status = CASE WHEN t.status = 'error' THEN 'active' ELSE t.status END, updated_at = now()
     WHERE id = t.id;
  END IF;
  RETURN jsonb_build_object('observation_id', v_id, 'duplicate', false);
END
$$;

CREATE FUNCTION public.record_competitor_price(p_tracking_id uuid, p_price numeric, p_availability text, p_observed_at timestamptz,
                                               p_origin text, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'a signed-in member records prices' USING ERRCODE = '42501'; END IF;
  IF p_origin NOT IN ('manual', 'csv') THEN RAISE EXCEPTION 'members record manual or csv prices; adapters go through the check queue' USING ERRCODE = '42501'; END IF;
  RETURN app.record_competitor_price_internal(v_seller, p_tracking_id, p_price, p_availability, coalesce(p_observed_at, now()), p_origin, v_user, p_idempotency_key);
END
$$;

/** Owner: pause / resume / remove a tracked product. */
CREATE FUNCTION public.set_competitor_tracking_status(p_tracking_id uuid, p_status text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR app.current_user_id() IS NULL THEN
    RAISE EXCEPTION 'only the owner changes tracking' USING ERRCODE = '42501';
  END IF;
  IF p_status NOT IN ('active', 'paused', 'removed') THEN RAISE EXCEPTION 'status is active, paused or removed' USING ERRCODE = '22023'; END IF;
  UPDATE public.competitor_tracking SET status = p_status, updated_at = now() WHERE seller_id = v_seller AND id = p_tracking_id AND status <> 'removed';
  IF NOT FOUND THEN RAISE EXCEPTION 'tracked product not found' USING ERRCODE = 'P0002'; END IF;
  RETURN jsonb_build_object('tracking_id', p_tracking_id, 'status', p_status);
END
$$;

/**
 * Owner: turns an external connector on (only with a written legal attestation: ToS / official API checked, no
 * authentication bypass, rate limit) or off. Turning off is always allowed and immediate.
 */
CREATE FUNCTION public.set_competitor_connector(p_source text, p_enabled boolean, p_legal_attestation text DEFAULT NULL,
                                                p_rate_limit_per_minute integer DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR v_user IS NULL THEN
    RAISE EXCEPTION 'only the owner switches connectors' USING ERRCODE = '42501';
  END IF;
  IF p_enabled AND length(btrim(coalesce(p_legal_attestation, ''))) < 20 THEN
    RAISE EXCEPTION 'enabling an external connector needs a written legal attestation (ToS / official API, no auth bypass, rate limit)' USING ERRCODE = '23514';
  END IF;
  INSERT INTO public.competitor_connectors (seller_id, source, enabled, legal_attestation, legal_attested_by, legal_attested_at, rate_limit_per_minute)
  VALUES (v_seller, p_source, p_enabled, CASE WHEN p_enabled THEN btrim(p_legal_attestation) END, CASE WHEN p_enabled THEN v_user END,
          CASE WHEN p_enabled THEN now() END, coalesce(p_rate_limit_per_minute, 6))
  ON CONFLICT (seller_id, source) DO UPDATE
    SET enabled = EXCLUDED.enabled,
        legal_attestation = CASE WHEN EXCLUDED.enabled THEN EXCLUDED.legal_attestation ELSE public.competitor_connectors.legal_attestation END,
        legal_attested_by = CASE WHEN EXCLUDED.enabled THEN EXCLUDED.legal_attested_by ELSE public.competitor_connectors.legal_attested_by END,
        legal_attested_at = CASE WHEN EXCLUDED.enabled THEN EXCLUDED.legal_attested_at ELSE public.competitor_connectors.legal_attested_at END,
        rate_limit_per_minute = coalesce(p_rate_limit_per_minute, public.competitor_connectors.rate_limit_per_minute),
        updated_at = now();
  RETURN jsonb_build_object('source', p_source, 'enabled', p_enabled);
END
$$;

/** Kill switch (PDF: POST /competitors/crawler/disable): any member turns every external connector off at once. */
CREATE FUNCTION public.disable_competitor_crawler()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_n      integer;
BEGIN
  IF app.current_user_id() IS NULL THEN RAISE EXCEPTION 'a signed-in member uses the kill switch' USING ERRCODE = '42501'; END IF;
  UPDATE public.competitor_connectors SET enabled = false, updated_at = now() WHERE seller_id = v_seller AND enabled;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  UPDATE public.competitor_checks SET status = 'skipped', finished_at = now(), error = 'kill switch'
   WHERE seller_id = v_seller AND status = 'queued';
  RETURN jsonb_build_object('disabled_connectors', v_n);
END
$$;

/** A member asks for a check of one tracked product (PDF: POST /competitors/{id}/check). Idempotent; one open check per product. */
CREATE FUNCTION public.request_competitor_check(p_tracking_id uuid, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  t        public.competitor_tracking%ROWTYPE;
  v_id     uuid;
  c        public.competitor_connectors%ROWTYPE;
BEGIN
  IF app.current_user_id() IS NULL THEN RAISE EXCEPTION 'a signed-in member requests checks' USING ERRCODE = '42501'; END IF;
  SELECT id INTO v_id FROM public.competitor_checks WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN RETURN jsonb_build_object('check_id', v_id, 'duplicate', true); END IF;
  SELECT * INTO t FROM public.competitor_tracking WHERE seller_id = v_seller AND id = p_tracking_id;
  IF NOT FOUND OR t.status = 'removed' THEN RAISE EXCEPTION 'tracked product not found' USING ERRCODE = 'P0002'; END IF;
  IF t.source IN ('manual', 'csv') THEN RAISE EXCEPTION 'a manual source has no automatic check: record the price instead' USING ERRCODE = '55000'; END IF;
  SELECT * INTO c FROM public.competitor_connectors WHERE seller_id = v_seller AND source = t.source;
  IF NOT FOUND OR NOT c.enabled THEN
    RAISE EXCEPTION 'connector % is off (kill switch, or no legal attestation yet)', t.source USING ERRCODE = '55000';
  END IF;
  SELECT id INTO v_id FROM public.competitor_checks WHERE seller_id = v_seller AND tracking_id = t.id AND status IN ('queued', 'running');
  IF FOUND THEN RETURN jsonb_build_object('check_id', v_id, 'duplicate', true, 'reason', 'already queued'); END IF;
  INSERT INTO public.competitor_checks (seller_id, tracking_id, requested_by, idempotency_key)
  VALUES (v_seller, t.id, app.current_user_id(), p_idempotency_key) RETURNING id INTO v_id;
  RETURN jsonb_build_object('check_id', v_id, 'duplicate', false, 'status', 'queued');
END
$$;

/**
 * Worker: claims due checks of enabled connectors whose circuit is closed, within each connector's rate limit
 * (checks started in the last minute). Returns what to fetch; marks them running.
 */
CREATE FUNCTION public.claim_competitor_checks(p_limit integer DEFAULT 10)
RETURNS TABLE (check_id uuid, tracking_id uuid, source text, source_url text, competitor_product_identifier text, attempts integer)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  RETURN QUERY
  WITH conn AS (
    SELECT cc.source, cc.rate_limit_per_minute -
           (SELECT count(*) FROM public.competitor_checks k JOIN public.competitor_tracking tt ON tt.seller_id = k.seller_id AND tt.id = k.tracking_id
             WHERE k.seller_id = v_seller AND tt.source = cc.source AND k.started_at > now() - interval '1 minute')::integer AS room
    FROM public.competitor_connectors cc
    WHERE cc.seller_id = v_seller AND cc.enabled AND (cc.circuit_open_until IS NULL OR cc.circuit_open_until <= now())
  ), due AS (
    SELECT k.id, t.id AS tid, t.source AS src, t.source_url AS url, t.competitor_product_identifier AS ident, k.attempts AS att,
           row_number() OVER (PARTITION BY t.source ORDER BY k.next_attempt_at, k.created_at) AS rn, conn.room
    FROM public.competitor_checks k
    JOIN public.competitor_tracking t ON t.seller_id = k.seller_id AND t.id = k.tracking_id AND t.status IN ('active', 'error')
    JOIN conn ON conn.source = t.source
    WHERE k.seller_id = v_seller AND k.status = 'queued' AND k.next_attempt_at <= now()
  ), picked AS (
    SELECT * FROM due WHERE rn <= room ORDER BY rn LIMIT greatest(1, least(p_limit, 100))
  ), upd AS (
    UPDATE public.competitor_checks k SET status = 'running', started_at = now(), attempts = k.attempts + 1
      FROM picked WHERE k.id = picked.id RETURNING k.id
  )
  SELECT picked.id, picked.tid, picked.src, picked.url, picked.ident, picked.att + 1 FROM picked JOIN upd ON upd.id = picked.id;
END
$$;

/**
 * Worker: the result of one check. Success records the price (origin adapter:<source>) and closes the circuit;
 * failure retries with exponential backoff (2^attempt minutes, at most 5 attempts), and 5 consecutive failures
 * of a connector open its circuit for 30 minutes.
 */
CREATE FUNCTION public.complete_competitor_check(p_check_id uuid, p_ok boolean, p_price numeric DEFAULT NULL,
                                                 p_availability text DEFAULT NULL, p_error text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  k        public.competitor_checks%ROWTYPE;
  t        public.competitor_tracking%ROWTYPE;
  v_fails  integer;
BEGIN
  SELECT * INTO k FROM public.competitor_checks WHERE seller_id = v_seller AND id = p_check_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'check not found' USING ERRCODE = 'P0002'; END IF;
  IF k.status <> 'running' THEN RAISE EXCEPTION 'check is %', k.status USING ERRCODE = '55000'; END IF;
  SELECT * INTO t FROM public.competitor_tracking WHERE seller_id = v_seller AND id = k.tracking_id;
  IF p_ok THEN
    PERFORM app.record_competitor_price_internal(v_seller, t.id, p_price, p_availability, now(), 'adapter:' || t.source, NULL, 'check:' || k.id);
    UPDATE public.competitor_checks SET status = 'done', finished_at = now(), error = NULL WHERE id = k.id;
    UPDATE public.competitor_connectors SET consecutive_failures = 0, circuit_open_until = NULL, last_success_at = now(), last_error = NULL, updated_at = now()
     WHERE seller_id = v_seller AND source = t.source;
    RETURN jsonb_build_object('check_id', k.id, 'status', 'done');
  END IF;
  UPDATE public.competitor_connectors
     SET consecutive_failures = consecutive_failures + 1, last_error = left(p_error, 300), updated_at = now(),
         circuit_open_until = CASE WHEN consecutive_failures + 1 >= 5 THEN now() + interval '30 minutes' ELSE circuit_open_until END
   WHERE seller_id = v_seller AND source = t.source
   RETURNING consecutive_failures INTO v_fails;
  IF k.attempts >= 5 THEN
    UPDATE public.competitor_checks SET status = 'failed', finished_at = now(), error = left(p_error, 300) WHERE id = k.id;
    UPDATE public.competitor_tracking SET error_count = error_count + 1, status = CASE WHEN error_count + 1 >= 5 THEN 'error' ELSE status END, updated_at = now()
     WHERE id = t.id;
    RETURN jsonb_build_object('check_id', k.id, 'status', 'failed', 'connector_failures', v_fails);
  END IF;
  UPDATE public.competitor_checks
     SET status = 'queued', next_attempt_at = now() + make_interval(mins => power(2, k.attempts)::integer), error = left(p_error, 300)
   WHERE id = k.id;
  RETURN jsonb_build_object('check_id', k.id, 'status', 'queued', 'retry_in_minutes', power(2, k.attempts)::integer, 'connector_failures', v_fails);
END
$$;

/**
 * Alerts (PDF §17 step 4-6): a competitor below our price by competitor_gap_pct or more, or a change of
 * competitor_change_pct or more, or a stale observation. Recommendation from the margin, never an automatic
 * price change: no_action (gap small or competitor out of stock), service_perk (matching would erase the
 * margin), bundle (a recommendable bundle exists for the product), price_review (the owner decides).
 */
CREATE FUNCTION public.competitor_alerts(p_as_of date)
RETURNS TABLE (tracking_id uuid, product_id uuid, sku text, product_name text, competitor_name text, source text, our_price numeric,
               cost_price numeric, competitor_price numeric, previous_price numeric, gap_pct numeric, change_pct numeric, availability text,
               checked_at timestamptz, alert text, recommendation text, margin_if_matched numeric, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH cfg AS (
    SELECT coalesce((SELECT s.competitor_gap_pct FROM public.analytics_settings s), 3) AS gap,
           coalesce((SELECT s.competitor_change_pct FROM public.analytics_settings s), 5) AS chg,
           coalesce((SELECT s.competitor_stale_days FROM public.analytics_settings s), 7) AS stale_days
  ), bundles AS (
    SELECT DISTINCT bc.antecedent_product_id AS pid FROM public.bundle_candidates(p_as_of) bc
  ), t AS (
    SELECT ct.*, p.sku AS psku, p.name AS pname, p.sale_price, p.cost_price AS pcost,
           round(100 * (p.sale_price - ct.current_price) / nullif(p.sale_price, 0), 2) AS gap,
           round(100 * (ct.current_price - ct.last_price) / nullif(ct.last_price, 0), 2) AS chg
    FROM public.competitor_tracking ct
    JOIN public.products p ON p.seller_id = ct.seller_id AND p.id = ct.product_id
    WHERE ct.status IN ('active', 'error') AND ct.current_price IS NOT NULL
  ), a AS (
    SELECT t.*, cfg.gap AS gap_t, cfg.chg AS chg_t, cfg.stale_days,
           CASE WHEN t.checked_at < app.day_start(p_as_of) - make_interval(days => cfg.stale_days) THEN 'stale'
                WHEN t.gap >= cfg.gap AND t.availability <> 'out_of_stock' THEN 'competitor_lower'
                WHEN abs(coalesce(t.chg, 0)) >= cfg.chg THEN 'significant_change'
                ELSE 'none' END AS alert
    FROM t CROSS JOIN cfg
  )
  SELECT a.id, a.product_id, a.psku, a.pname, a.competitor_name, a.source, a.sale_price, a.pcost, a.current_price, a.last_price, a.gap, a.chg,
         a.availability, a.checked_at, a.alert,
         CASE WHEN a.alert = 'stale' THEN 'refresh_price'
              WHEN a.alert = 'none' OR a.availability = 'out_of_stock' OR a.gap < a.gap_t THEN 'no_action'
              WHEN a.current_price - a.pcost <= 0 THEN 'service_perk'
              WHEN EXISTS (SELECT 1 FROM bundles b WHERE b.pid = a.product_id) THEN 'bundle'
              ELSE 'price_review' END,
         a.current_price - a.pcost,
         jsonb_build_object(
           'gap_pct', 'our price − competitor price, as % of our price (positive = competitor cheaper)',
           'thresholds', jsonb_build_object('gap_pct', a.gap_t, 'change_pct', a.chg_t, 'stale_days', a.stale_days),
           'margin_if_matched', 'competitor price − our cost: at or below 0 a price match loses money on every unit',
           'rule', 'no_action | refresh_price | service_perk | bundle | price_review; the price is never changed automatically (PDF §17)',
           'observed', jsonb_build_object('current', a.current_price, 'previous', a.last_price, 'checked_at', a.checked_at, 'availability', a.availability))
  FROM a
  ORDER BY CASE a.alert WHEN 'competitor_lower' THEN 0 WHEN 'significant_change' THEN 1 WHEN 'stale' THEN 2 ELSE 3 END, a.gap DESC NULLS LAST
$$;

REVOKE ALL ON FUNCTION public.track_competitor_product(uuid, text, text, text, text), public.record_competitor_price(uuid, numeric, text, timestamptz, text, text),
  public.set_competitor_tracking_status(uuid, text), public.set_competitor_connector(text, boolean, text, integer), public.disable_competitor_crawler(),
  public.request_competitor_check(uuid, text), public.claim_competitor_checks(integer), public.complete_competitor_check(uuid, boolean, numeric, text, text),
  app.record_competitor_price_internal(uuid, uuid, numeric, text, timestamptz, text, uuid, text), public.competitor_alerts(date) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.track_competitor_product(uuid, text, text, text, text) OWNER TO app_definer;
ALTER FUNCTION public.record_competitor_price(uuid, numeric, text, timestamptz, text, text) OWNER TO app_definer;
ALTER FUNCTION public.set_competitor_tracking_status(uuid, text) OWNER TO app_definer;
ALTER FUNCTION public.set_competitor_connector(text, boolean, text, integer) OWNER TO app_definer;
ALTER FUNCTION public.disable_competitor_crawler() OWNER TO app_definer;
ALTER FUNCTION public.request_competitor_check(uuid, text) OWNER TO app_definer;
ALTER FUNCTION public.claim_competitor_checks(integer) OWNER TO app_definer;
ALTER FUNCTION public.complete_competitor_check(uuid, boolean, numeric, text, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION app.record_competitor_price_internal(uuid, uuid, numeric, text, timestamptz, text, uuid, text) TO app_definer;
GRANT EXECUTE ON FUNCTION public.track_competitor_product(uuid, text, text, text, text), public.record_competitor_price(uuid, numeric, text, timestamptz, text, text),
  public.set_competitor_tracking_status(uuid, text), public.set_competitor_connector(text, boolean, text, integer), public.disable_competitor_crawler(),
  public.request_competitor_check(uuid, text), public.competitor_alerts(date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_competitor_checks(integer), public.complete_competitor_check(uuid, boolean, numeric, text, text) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.competitor_tracking) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0038: tracked competitor products exist (use --allow-data-loss after exporting)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.competitor_alerts(date);
DROP FUNCTION IF EXISTS public.complete_competitor_check(uuid, boolean, numeric, text, text);
DROP FUNCTION IF EXISTS public.claim_competitor_checks(integer);
DROP FUNCTION IF EXISTS public.request_competitor_check(uuid, text);
DROP FUNCTION IF EXISTS public.disable_competitor_crawler();
DROP FUNCTION IF EXISTS public.set_competitor_connector(text, boolean, text, integer);
DROP FUNCTION IF EXISTS public.set_competitor_tracking_status(uuid, text);
DROP FUNCTION IF EXISTS public.record_competitor_price(uuid, numeric, text, timestamptz, text, text);
DROP FUNCTION IF EXISTS app.record_competitor_price_internal(uuid, uuid, numeric, text, timestamptz, text, uuid, text);
DROP FUNCTION IF EXISTS public.track_competitor_product(uuid, text, text, text, text);
DROP TABLE IF EXISTS public.competitor_checks;
DROP TABLE IF EXISTS public.competitor_connectors;
DROP TABLE IF EXISTS public.competitor_price_observations;
DROP TABLE IF EXISTS public.competitor_tracking;
ALTER TABLE public.analytics_settings DROP COLUMN IF EXISTS competitor_stale_days, DROP COLUMN IF EXISTS competitor_change_pct, DROP COLUMN IF EXISTS competitor_gap_pct;
