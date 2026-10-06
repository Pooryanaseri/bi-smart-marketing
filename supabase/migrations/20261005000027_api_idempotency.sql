-- =============================================================================
-- 20261005000027_api_idempotency
-- PDF §20 REST API + GR-04: every mutating API call carries an Idempotency-Key.
-- The first call stores its response; a retry with the same key and the same
-- request gets that response again without running anything; the same key
-- with a different request is refused. Keys are per seller (RLS) and kept for
-- 30 days (public.purge_api_idempotency, nightly).
-- Down: drops the table (refused while it holds rows, unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.api_idempotency_keys (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  method          text NOT NULL CHECK (method IN ('POST', 'PUT', 'PATCH', 'DELETE')),
  path            text NOT NULL,
  request_hash    text NOT NULL,
  status          integer CHECK (status BETWEEN 100 AND 599),
  response        jsonb,
  actor           uuid,
  created_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT api_idempotency_keys_unique UNIQUE (seller_id, idempotency_key)
);
CREATE INDEX idx_api_idempotency_keys_seller_created ON public.api_idempotency_keys (seller_id, created_at);

ALTER TABLE public.api_idempotency_keys ENABLE ROW LEVEL SECURITY;
CREATE POLICY api_idempotency_keys_tenant_select ON public.api_idempotency_keys FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY api_idempotency_keys_tenant_insert ON public.api_idempotency_keys FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND actor = app.current_user_id());
-- only the caller's own unanswered record can receive its response, once
CREATE POLICY api_idempotency_keys_tenant_update ON public.api_idempotency_keys FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND actor = app.current_user_id() AND response IS NULL)
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND actor = app.current_user_id());
CREATE POLICY api_idempotency_keys_definer_tenant ON public.api_idempotency_keys FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER api_idempotency_keys_enforce_seller_id BEFORE INSERT OR UPDATE ON public.api_idempotency_keys
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.api_idempotency_keys FROM anon, authenticated;
GRANT SELECT, INSERT ON public.api_idempotency_keys TO authenticated;
GRANT UPDATE (status, response) ON public.api_idempotency_keys TO authenticated;
GRANT SELECT, DELETE ON public.api_idempotency_keys TO app_definer;

/** Nightly: forget keys older than 30 days for the claimed seller. Worker only. */
CREATE FUNCTION public.purge_api_idempotency(p_now timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_n      integer;
BEGIN
  DELETE FROM public.api_idempotency_keys WHERE seller_id = v_seller AND created_at < p_now - interval '30 days';
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END
$$;
REVOKE ALL ON FUNCTION public.purge_api_idempotency(timestamptz) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.purge_api_idempotency(timestamptz) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.purge_api_idempotency(timestamptz) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.api_idempotency_keys)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0027: API idempotency records exist (retries would run twice; use --allow-data-loss)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.purge_api_idempotency(timestamptz);
DROP TABLE IF EXISTS public.api_idempotency_keys;
