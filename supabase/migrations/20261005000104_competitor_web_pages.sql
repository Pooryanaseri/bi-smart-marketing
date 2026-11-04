-- =============================================================================
-- 20261005000104_competitor_web_pages
-- Automatic competitor checks needed a competitor with an official JSON API,
-- which almost no Iranian shop has; the owner asked to check prices on the
-- sites they name.
-- - A new connector adapter 'web_page': config {host, currency: auto|IRT|IRR}.
--   The worker fetches only https product pages on that host (the tracked
--   offer's link), with the same protections as before (public addresses only,
--   checked at connect time; no redirects; timeout; size cap; rate limit and
--   circuit breaker in SQL) and reads the price from the page's structured
--   data (schema.org Product/Offer JSON-LD, or product:price meta tags). A
--   rial price is divided by 10. Nothing is logged in, no anti-bot measure is
--   bypassed; a page without structured data is reported, not guessed.
-- - public.add_competitor_site(name, address, attestation): the owner names a
--   site and records why they may read it (its terms); the connector is
--   created and turned on in one step. The global kill switch
--   (COMPETITOR_CRAWLER_ENABLED) and the per-store switch still apply.
-- - A tracked offer whose link is on a named site is checked automatically
--   (the app picks that site's connector); other links stay manual.
-- Down: web_page connectors are turned off and deleted with their queue
-- (--allow-data-loss), observations kept as manual history; the previous
-- definitions.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.competitor_connectors DROP CONSTRAINT competitor_connectors_adapter_check;
ALTER TABLE public.competitor_connectors ADD CONSTRAINT competitor_connectors_adapter_check CHECK (adapter = ANY (ARRAY['fixture'::text, 'http_json'::text, 'web_page'::text]));
ALTER TABLE public.competitor_connectors DROP CONSTRAINT competitor_connectors_configured;
ALTER TABLE public.competitor_connectors ADD CONSTRAINT competitor_connectors_configured CHECK ((NOT enabled) OR (adapter = 'fixture'::text) OR (config ? 'url_template'::text) OR (adapter = 'web_page'::text AND config ? 'host'::text));

CREATE OR REPLACE FUNCTION app.connector_config_error(p_adapter text, p_config jsonb)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_key  text;
  v_auth jsonb := p_config -> 'auth';
  v_url  text := p_config ->> 'url_template';
BEGIN
  IF p_adapter = 'fixture' THEN
    RETURN CASE WHEN p_config = '{}'::jsonb THEN NULL ELSE 'the fixture adapter takes no config' END;
  END IF;
  IF jsonb_typeof(p_config) <> 'object' THEN RETURN 'config must be an object'; END IF;
  -- 0104: a competitor's public product pages on one site the owner named; the price is read from the page's
  -- structured data (schema.org JSON-LD or product meta tags)
  IF p_adapter = 'web_page' THEN
    FOR v_key IN SELECT jsonb_object_keys(p_config) LOOP
      IF v_key NOT IN ('host', 'currency', 'timeout_ms', 'max_response_kb', 'note') THEN
        RETURN format('unknown config key "%s"', v_key);
      END IF;
    END LOOP;
    IF coalesce(p_config ->> 'host', '') !~ '^([a-z0-9-]+\.)+[a-z]{2,}$' OR length(p_config ->> 'host') > 120
       OR (p_config ->> 'host') ~ '(^|\.)(localhost|local|internal|intranet|lan|home\.arpa|corp)$' THEN
      RETURN 'host must be a public DNS name such as shop.example.ir';
    END IF;
    IF coalesce(p_config ->> 'currency', 'auto') NOT IN ('auto', 'IRT', 'IRR') THEN RETURN 'currency is auto, IRT or IRR'; END IF;
    IF p_config ? 'timeout_ms' AND NOT ((p_config ->> 'timeout_ms') ~ '^[0-9]+$' AND (p_config ->> 'timeout_ms')::integer BETWEEN 1000 AND 15000) THEN
      RETURN 'timeout_ms is 1000..15000';
    END IF;
    IF p_config ? 'max_response_kb' AND NOT ((p_config ->> 'max_response_kb') ~ '^[0-9]+$' AND (p_config ->> 'max_response_kb')::integer BETWEEN 64 AND 3072) THEN
      RETURN 'max_response_kb is 64..3072';
    END IF;
    RETURN NULL;
  END IF;
  IF p_adapter <> 'http_json' THEN RETURN 'adapter is fixture, http_json or web_page'; END IF;
  FOR v_key IN SELECT jsonb_object_keys(p_config) LOOP
    IF v_key NOT IN ('url_template', 'auth', 'price_path', 'availability_path', 'in_stock_values', 'out_of_stock_values',
                     'currency', 'timeout_ms', 'max_response_kb', 'note') THEN
      RETURN format('unknown config key "%s" (secrets belong in the worker environment, referenced by auth.secret_env)', v_key);
    END IF;
  END LOOP;
  IF v_url IS NULL OR v_url !~ '^https://[a-z0-9.-]+(:[0-9]{2,5})?/[^\s@]*$' OR length(v_url) > 300 THEN
    RETURN 'url_template must be https://<host>/... without credentials';
  END IF;
  -- review I-1: no IP literals, localhost or internal names (the worker also checks every DNS answer)
  IF substring(v_url FROM '^https://([a-z0-9.-]+)') ~ '^[0-9.]+$'
     OR substring(v_url FROM '^https://([a-z0-9.-]+)') !~ '^([a-z0-9-]+\.)+[a-z]{2,}$'
     OR substring(v_url FROM '^https://([a-z0-9.-]+)') ~ '(^|\.)(localhost|local|internal|intranet|lan|home\.arpa|corp)$' THEN
    RETURN 'url_template host must be a public DNS name (no IP address, localhost or internal name)';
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
$function$;

CREATE OR REPLACE FUNCTION public.set_competitor_connector(p_source text, p_enabled boolean, p_legal_attestation text DEFAULT NULL::text, p_rate_limit_per_minute integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  IF p_enabled AND (NOT FOUND OR (c.adapter = 'http_json' AND NOT c.config ? 'url_template') OR (c.adapter = 'web_page' AND NOT c.config ? 'host')) THEN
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
$function$;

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
ALTER FUNCTION public.add_competitor_site(text, text, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.add_competitor_site(text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_competitor_site(text, text, text) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.competitor_connectors WHERE adapter = 'web_page') THEN
    IF coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
      RAISE EXCEPTION 'competitor web-page connectors exist; rerun with --allow-data-loss to remove them (observations stay)';
    END IF;
    DELETE FROM public.competitor_checks k USING public.competitor_tracking t, public.competitor_connectors c
     WHERE t.seller_id = k.seller_id AND t.id = k.tracking_id AND c.seller_id = t.seller_id AND c.source = t.source AND c.adapter = 'web_page';
    UPDATE public.competitor_tracking t SET source = 'manual'
      FROM public.competitor_connectors c WHERE c.seller_id = t.seller_id AND c.source = t.source AND c.adapter = 'web_page';
    DELETE FROM public.competitor_connectors WHERE adapter = 'web_page';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.add_competitor_site(text, text, text);

CREATE OR REPLACE FUNCTION app.connector_config_error(p_adapter text, p_config jsonb)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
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
  -- review I-1: no IP literals, localhost or internal names (the worker also checks every DNS answer)
  IF substring(v_url FROM '^https://([a-z0-9.-]+)') ~ '^[0-9.]+$'
     OR substring(v_url FROM '^https://([a-z0-9.-]+)') !~ '^([a-z0-9-]+\.)+[a-z]{2,}$'
     OR substring(v_url FROM '^https://([a-z0-9.-]+)') ~ '(^|\.)(localhost|local|internal|intranet|lan|home\.arpa|corp)$' THEN
    RETURN 'url_template host must be a public DNS name (no IP address, localhost or internal name)';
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
$function$;

CREATE OR REPLACE FUNCTION public.set_competitor_connector(p_source text, p_enabled boolean, p_legal_attestation text DEFAULT NULL::text, p_rate_limit_per_minute integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
$function$;

ALTER TABLE public.competitor_connectors DROP CONSTRAINT competitor_connectors_configured;
ALTER TABLE public.competitor_connectors ADD CONSTRAINT competitor_connectors_configured CHECK (((NOT enabled) OR (adapter = 'fixture'::text) OR (config ? 'url_template'::text)));
ALTER TABLE public.competitor_connectors DROP CONSTRAINT competitor_connectors_adapter_check;
ALTER TABLE public.competitor_connectors ADD CONSTRAINT competitor_connectors_adapter_check CHECK ((adapter = ANY (ARRAY['fixture'::text, 'http_json'::text])));
