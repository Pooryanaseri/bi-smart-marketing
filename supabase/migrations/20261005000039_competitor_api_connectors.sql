-- =============================================================================
-- 20261005000039_competitor_api_connectors
-- Phase 5 (part 2): ready for an official competitor-price API (PDF §17:
-- official API first, ToS and rate limits, no authentication bypass, only the
-- needed fields, kill switch). When an API is obtained it is connected by
-- configuration only: no new code, no secret in the database.
--
-- competitor_connectors.adapter   'fixture' (local file, tests) or 'http_json'
--   (one generic HTTPS JSON adapter in scripts/jobs/competitor-checks.mjs)
-- competitor_connectors.config    validated by app.connector_config_error:
--   url_template  https://<host>/... with {identifier} or {url}; the worker
--                 calls only that host and never follows a redirect
--   auth          {type: none|header|query|bearer, name, secret_env}; the key
--                 itself lives in the worker's environment (secret_env must be
--                 COMPETITOR_*), never in the database or the logs
--   price_path, availability_path, in_stock_values, out_of_stock_values,
--   currency (IRT | IRR -> toman), timeout_ms, max_response_kb
--   unknown keys are refused, so a key cannot be pasted into the config
-- competitor_connectors.refresh_hours  how often each tracked offer is checked
-- public.set_competitor_connector_config (owner, audited); an http_json
--   connector cannot be enabled before it is configured (CHECK, and
--   set_competitor_connector says so first).
-- public.claim_competitor_checks also returns the adapter and its config.
-- public.enqueue_due_competitor_checks (worker): the scheduled check (PDF §20
--   jobs: "competitor price check, when enabled") queues every tracked offer of
--   an enabled connector whose last check is older than refresh_hours.
-- Down: restores the 0038 claim function and drops the new columns.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.competitor_connectors
  ADD COLUMN adapter text NOT NULL DEFAULT 'http_json' CHECK (adapter IN ('fixture', 'http_json')),
  ADD COLUMN config jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN refresh_hours integer NOT NULL DEFAULT 24 CHECK (refresh_hours BETWEEN 1 AND 168),
  ADD COLUMN config_updated_by uuid,
  ADD COLUMN config_updated_at timestamptz;
UPDATE public.competitor_connectors SET adapter = 'fixture' WHERE source = 'fixture';
ALTER TABLE public.competitor_connectors
  ADD CONSTRAINT competitor_connectors_configured CHECK (NOT enabled OR adapter = 'fixture' OR config ? 'url_template');
GRANT UPDATE (adapter, config, refresh_hours, config_updated_by, config_updated_at) ON public.competitor_connectors TO app_definer;
CREATE TRIGGER competitor_connectors_config_audit AFTER UPDATE OF adapter, config, refresh_hours ON public.competitor_connectors
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('competitor_connector', 'seller_id', 'source,adapter,config,refresh_hours');

/** NULL when the connector config is valid, else the reason. Only known keys; no secret value can be stored. */
CREATE FUNCTION app.connector_config_error(p_adapter text, p_config jsonb)
RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_key  text;
  v_auth jsonb := p_config -> 'auth';
  v_url  text := p_config ->> 'url_template';
BEGIN
  IF p_adapter = 'fixture' THEN
    RETURN CASE WHEN p_config = '{}'::jsonb THEN NULL ELSE 'the fixture adapter takes no config' END;
  END IF;
  IF p_adapter <> 'http_json' THEN RETURN 'adapter is fixture or http_json'; END IF;
  IF jsonb_typeof(p_config) <> 'object' THEN RETURN 'config must be an object'; END IF;
  FOR v_key IN SELECT jsonb_object_keys(p_config) LOOP
    IF v_key NOT IN ('url_template', 'auth', 'price_path', 'availability_path', 'in_stock_values', 'out_of_stock_values',
                     'currency', 'timeout_ms', 'max_response_kb', 'note') THEN
      RETURN format('unknown config key "%s" (secrets belong in the worker environment, referenced by auth.secret_env)', v_key);
    END IF;
  END LOOP;
  IF v_url IS NULL OR v_url !~ '^https://[a-z0-9.-]+(:[0-9]{2,5})?/[^\s@]*$' OR length(v_url) > 300 THEN
    RETURN 'url_template must be https://<host>/... without credentials';
  END IF;
  IF position('{identifier}' IN v_url) = 0 AND position('{url}' IN v_url) = 0 THEN
    RETURN 'url_template needs {identifier} or {url}';
  END IF;
  IF coalesce(p_config ->> 'price_path', '') !~ '^[A-Za-z0-9_]+(\[[0-9]+\])?(\.[A-Za-z0-9_]+(\[[0-9]+\])?){0,9}$' THEN
    RETURN 'price_path is a dot path such as data.offers[0].price';
  END IF;
  IF p_config ? 'availability_path' AND (p_config ->> 'availability_path') !~ '^[A-Za-z0-9_]+(\[[0-9]+\])?(\.[A-Za-z0-9_]+(\[[0-9]+\])?){0,9}$' THEN
    RETURN 'availability_path is a dot path';
  END IF;
  FOR v_key IN SELECT unnest(ARRAY['in_stock_values', 'out_of_stock_values']) LOOP
    IF p_config ? v_key AND (jsonb_typeof(p_config -> v_key) <> 'array' OR jsonb_array_length(p_config -> v_key) > 20) THEN
      RETURN v_key || ' must be an array of at most 20 values';
    END IF;
  END LOOP;
  IF coalesce(p_config ->> 'currency', 'IRT') NOT IN ('IRT', 'IRR') THEN RETURN 'currency is IRT or IRR'; END IF;
  IF p_config ? 'timeout_ms' AND NOT ((p_config ->> 'timeout_ms') ~ '^[0-9]+$' AND (p_config ->> 'timeout_ms')::integer BETWEEN 1000 AND 15000) THEN
    RETURN 'timeout_ms is 1000..15000';
  END IF;
  IF p_config ? 'max_response_kb' AND NOT ((p_config ->> 'max_response_kb') ~ '^[0-9]+$' AND (p_config ->> 'max_response_kb')::integer BETWEEN 1 AND 1024) THEN
    RETURN 'max_response_kb is 1..1024';
  END IF;
  IF v_auth IS NULL OR jsonb_typeof(v_auth) <> 'object' OR coalesce(v_auth ->> 'type', '') NOT IN ('none', 'header', 'query', 'bearer') THEN
    RETURN 'auth.type is none, header, query or bearer';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_object_keys(v_auth) k WHERE k NOT IN ('type', 'name', 'secret_env')) THEN
    RETURN 'auth takes only type, name and secret_env (never the key itself)';
  END IF;
  IF v_auth ->> 'type' <> 'none' AND coalesce(v_auth ->> 'secret_env', '') !~ '^COMPETITOR_[A-Z0-9_]{2,60}$' THEN
    RETURN 'auth.secret_env names a worker environment variable COMPETITOR_*';
  END IF;
  IF v_auth ->> 'type' IN ('header', 'query') AND coalesce(v_auth ->> 'name', '') !~ '^[A-Za-z0-9_-]{1,64}$' THEN
    RETURN 'auth.name is the header or query parameter name';
  END IF;
  RETURN NULL;
END
$$;

/** Owner: the adapter, its config and the refresh interval of one source. Never turns it on (that needs the legal attestation). */
CREATE FUNCTION public.set_competitor_connector_config(p_source text, p_adapter text, p_config jsonb, p_refresh_hours integer DEFAULT 24)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  v_err    text := app.connector_config_error(p_adapter, coalesce(p_config, '{}'::jsonb));
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR v_user IS NULL THEN
    RAISE EXCEPTION 'only the owner configures connectors' USING ERRCODE = '42501';
  END IF;
  IF v_err IS NOT NULL THEN RAISE EXCEPTION 'invalid connector config: %', v_err USING ERRCODE = '22023'; END IF;
  INSERT INTO public.competitor_connectors (seller_id, source, adapter, config, refresh_hours, config_updated_by, config_updated_at)
  VALUES (v_seller, p_source, p_adapter, coalesce(p_config, '{}'::jsonb), coalesce(p_refresh_hours, 24), v_user, now())
  ON CONFLICT (seller_id, source) DO UPDATE
    SET adapter = EXCLUDED.adapter, config = EXCLUDED.config, refresh_hours = EXCLUDED.refresh_hours,
        config_updated_by = v_user, config_updated_at = now(), updated_at = now(),
        -- a changed endpoint is a new legal question: the connector goes off until the owner attests again
        enabled = CASE WHEN public.competitor_connectors.config IS DISTINCT FROM EXCLUDED.config
                         OR public.competitor_connectors.adapter IS DISTINCT FROM EXCLUDED.adapter
                       THEN false ELSE public.competitor_connectors.enabled END;
  RETURN jsonb_build_object('source', p_source, 'adapter', p_adapter, 'refresh_hours', coalesce(p_refresh_hours, 24));
END
$$;

/** Worker: queue a check for every tracked offer of an enabled connector whose last check is older than its refresh interval. */
CREATE FUNCTION public.enqueue_due_competitor_checks()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_n      integer;
BEGIN
  INSERT INTO public.competitor_checks (seller_id, tracking_id, idempotency_key)
  SELECT v_seller, t.id, format('auto:%s:%s', t.id, to_char(now(), 'YYYYMMDDHH24'))
  FROM public.competitor_tracking t
  JOIN public.competitor_connectors c ON c.seller_id = t.seller_id AND c.source = t.source AND c.enabled
  WHERE t.seller_id = v_seller AND t.status IN ('active', 'error')
    AND (t.checked_at IS NULL OR t.checked_at < now() - make_interval(hours => c.refresh_hours))
    AND NOT EXISTS (SELECT 1 FROM public.competitor_checks k WHERE k.seller_id = v_seller AND k.tracking_id = t.id AND k.status IN ('queued', 'running'))
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN jsonb_build_object('queued', v_n);
END
$$;

/**
 * Owner: turns a connector on (only configured, and only with a written legal attestation: ToS / official API checked,
 * no authentication bypass, rate limit) or off. Turning off is always allowed and immediate. (0039: update or insert,
 * so a CHECK on the proposed insert row never fires for an existing configured connector.)
 */
CREATE OR REPLACE FUNCTION public.set_competitor_connector(p_source text, p_enabled boolean, p_legal_attestation text DEFAULT NULL,
                                                           p_rate_limit_per_minute integer DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  c        public.competitor_connectors%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR v_user IS NULL THEN
    RAISE EXCEPTION 'only the owner switches connectors' USING ERRCODE = '42501';
  END IF;
  IF p_enabled AND length(btrim(coalesce(p_legal_attestation, ''))) < 20 THEN
    RAISE EXCEPTION 'enabling an external connector needs a written legal attestation (ToS / official API, no auth bypass, rate limit)' USING ERRCODE = '23514';
  END IF;
  SELECT * INTO c FROM public.competitor_connectors WHERE seller_id = v_seller AND source = p_source FOR UPDATE;
  IF p_enabled AND (NOT FOUND OR (c.adapter <> 'fixture' AND NOT c.config ? 'url_template')) THEN
    RAISE EXCEPTION 'configure the connector first (set_competitor_connector_config)' USING ERRCODE = '23514';
  END IF;
  IF FOUND THEN
    UPDATE public.competitor_connectors
       SET enabled = p_enabled,
           legal_attestation = CASE WHEN p_enabled THEN btrim(p_legal_attestation) ELSE legal_attestation END,
           legal_attested_by = CASE WHEN p_enabled THEN v_user ELSE legal_attested_by END,
           legal_attested_at = CASE WHEN p_enabled THEN now() ELSE legal_attested_at END,
           rate_limit_per_minute = coalesce(p_rate_limit_per_minute, rate_limit_per_minute),
           updated_at = now()
     WHERE id = c.id;
  ELSE
    INSERT INTO public.competitor_connectors (seller_id, source, enabled, rate_limit_per_minute)
    VALUES (v_seller, p_source, false, coalesce(p_rate_limit_per_minute, 6));
  END IF;
  RETURN jsonb_build_object('source', p_source, 'enabled', p_enabled);
END
$$;

DROP FUNCTION public.claim_competitor_checks(integer);
CREATE FUNCTION public.claim_competitor_checks(p_limit integer DEFAULT 10)
RETURNS TABLE (check_id uuid, tracking_id uuid, source text, source_url text, competitor_product_identifier text, attempts integer,
               adapter text, config jsonb)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  RETURN QUERY
  WITH conn AS (
    SELECT cc.source, cc.adapter AS ad, cc.config AS cfg, cc.rate_limit_per_minute -
           (SELECT count(*) FROM public.competitor_checks k JOIN public.competitor_tracking tt ON tt.seller_id = k.seller_id AND tt.id = k.tracking_id
             WHERE k.seller_id = v_seller AND tt.source = cc.source AND k.started_at > now() - interval '1 minute')::integer AS room
    FROM public.competitor_connectors cc
    WHERE cc.seller_id = v_seller AND cc.enabled AND (cc.circuit_open_until IS NULL OR cc.circuit_open_until <= now())
  ), due AS (
    SELECT k.id, t.id AS tid, t.source AS src, t.source_url AS url, t.competitor_product_identifier AS ident, k.attempts AS att,
           row_number() OVER (PARTITION BY t.source ORDER BY k.next_attempt_at, k.created_at) AS rn, conn.room, conn.ad, conn.cfg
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
  SELECT picked.id, picked.tid, picked.src, picked.url, picked.ident, picked.att + 1, picked.ad, picked.cfg FROM picked JOIN upd ON upd.id = picked.id;
END
$$;

REVOKE ALL ON FUNCTION app.connector_config_error(text, jsonb), public.set_competitor_connector_config(text, text, jsonb, integer),
  public.enqueue_due_competitor_checks(), public.claim_competitor_checks(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.connector_config_error(text, jsonb) TO app_definer, authenticated;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.set_competitor_connector_config(text, text, jsonb, integer) OWNER TO app_definer;
ALTER FUNCTION public.enqueue_due_competitor_checks() OWNER TO app_definer;
ALTER FUNCTION public.claim_competitor_checks(integer) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.set_competitor_connector_config(text, text, jsonb, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.enqueue_due_competitor_checks(), public.claim_competitor_checks(integer) TO app_worker;

-- +migrate Down

DROP FUNCTION IF EXISTS public.claim_competitor_checks(integer);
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
REVOKE ALL ON FUNCTION public.claim_competitor_checks(integer) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.claim_competitor_checks(integer) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.claim_competitor_checks(integer) TO app_worker;
DROP FUNCTION IF EXISTS public.enqueue_due_competitor_checks();
CREATE OR REPLACE FUNCTION public.set_competitor_connector(p_source text, p_enabled boolean, p_legal_attestation text DEFAULT NULL,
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
DROP FUNCTION IF EXISTS public.set_competitor_connector_config(text, text, jsonb, integer);
DROP FUNCTION IF EXISTS app.connector_config_error(text, jsonb);
DROP TRIGGER IF EXISTS competitor_connectors_config_audit ON public.competitor_connectors;
REVOKE UPDATE (adapter, config, refresh_hours, config_updated_by, config_updated_at) ON public.competitor_connectors FROM app_definer;
ALTER TABLE public.competitor_connectors DROP CONSTRAINT IF EXISTS competitor_connectors_configured;
ALTER TABLE public.competitor_connectors DROP COLUMN IF EXISTS config_updated_at, DROP COLUMN IF EXISTS config_updated_by,
  DROP COLUMN IF EXISTS refresh_hours, DROP COLUMN IF EXISTS config, DROP COLUMN IF EXISTS adapter;
