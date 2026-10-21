-- =============================================================================
-- 20261005000056_shop_events_hardening (security review of 0055)
-- 1. Out-of-order or replayed deliveries can no longer roll an order back
--    (e.g. refunded -> completed): shop_order_versions keeps, per connection and
--    order, the newest source time imported; accept_shop_order_versions accepts
--    only strictly newer versions, in the same transaction as the import.
-- 2. Personal data is not kept forever: the payload of an event that failed for
--    the last time (3 attempts) is removed too, also for rows already there.
-- 3. An event left in 'processing' by a crashed worker is claimed again after
--    30 minutes (claimed_at).
-- Reversible (guarded when order versions exist).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.shop_events ADD COLUMN claimed_at timestamptz;

CREATE TABLE public.shop_order_versions (
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  integration_id uuid NOT NULL,
  order_key      text NOT NULL CHECK (length(order_key) BETWEEN 1 AND 100),
  modified_at    timestamptz NOT NULL,
  updated_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, integration_id, order_key),
  FOREIGN KEY (seller_id, integration_id) REFERENCES public.shop_integrations (seller_id, id)
);
CREATE INDEX idx_shop_order_versions_seller_updated ON public.shop_order_versions (seller_id, updated_at);
ALTER TABLE public.shop_order_versions ENABLE ROW LEVEL SECURITY;
CREATE POLICY shop_order_versions_owner_select ON public.shop_order_versions FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY shop_order_versions_definer_tenant ON public.shop_order_versions FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER shop_order_versions_enforce_seller_id BEFORE INSERT OR UPDATE ON public.shop_order_versions FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.shop_order_versions FROM anon, authenticated;
GRANT SELECT ON public.shop_order_versions TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.shop_order_versions TO app_definer;

-- p_versions: [{"order_key": "...", "modified_at": "ISO"}]; returns the keys that are newer than
-- anything imported before (and records them). A key without a valid time is never accepted.
CREATE FUNCTION public.accept_shop_order_versions(p_integration uuid, p_versions jsonb)
RETURNS text[] LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v jsonb; v_at timestamptz; v_key text; v_ok text[] := '{}'; v_n integer;
BEGIN
  FOR v IN SELECT value FROM jsonb_array_elements(coalesce(p_versions, '[]'::jsonb)) LOOP
    v_key := left(nullif(btrim(v ->> 'order_key'), ''), 100);
    BEGIN v_at := (v ->> 'modified_at')::timestamptz; EXCEPTION WHEN OTHERS THEN v_at := NULL; END;
    CONTINUE WHEN v_key IS NULL OR v_at IS NULL OR v_at > now() + interval '1 day';
    INSERT INTO public.shop_order_versions AS o (seller_id, integration_id, order_key, modified_at)
    VALUES (v_seller, p_integration, v_key, v_at)
    ON CONFLICT (seller_id, integration_id, order_key) DO UPDATE SET modified_at = excluded.modified_at, updated_at = now()
      WHERE o.modified_at < excluded.modified_at;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n > 0 THEN v_ok := array_append(v_ok, v_key); END IF;
  END LOOP;
  RETURN v_ok;
END $$;

DROP FUNCTION public.claim_shop_events(integer);
CREATE FUNCTION public.claim_shop_events(p_limit integer DEFAULT 50)
RETURNS TABLE (event_id uuid, integration_id uuid, kind text, payload jsonb, delivery_id text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE v_seller uuid := app.require_seller();
BEGIN
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.shop_events e
    WHERE e.seller_id = v_seller
      AND (e.status = 'queued' OR (e.status = 'failed' AND e.attempts < 3)
           OR (e.status = 'processing' AND e.attempts < 3 AND e.claimed_at < now() - interval '30 minutes'))
    ORDER BY e.received_at, e.id LIMIT greatest(1, least(p_limit, 200))
    FOR UPDATE SKIP LOCKED
  ), upd AS (
    UPDATE public.shop_events e SET status = 'processing', attempts = e.attempts + 1, claimed_at = now() FROM due WHERE e.id = due.id
    RETURNING e.id, e.integration_id, e.payload, e.delivery_id
  )
  SELECT upd.id, upd.integration_id, i.kind, upd.payload, upd.delivery_id
    FROM upd JOIN public.shop_integrations i ON i.seller_id = v_seller AND i.id = upd.integration_id;
END $$;

CREATE OR REPLACE FUNCTION public.complete_shop_event(p_id uuid, p_status text, p_result jsonb, p_error text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  -- the raw payload (names, phones) is kept only while a retry is still possible
  UPDATE public.shop_events SET status = p_status, result = p_result, error = left(p_error, 300), processed_at = now(),
         payload = CASE WHEN p_status = 'failed' AND attempts < 3 THEN payload ELSE '{"removed_after_processing": true}'::jsonb END
   WHERE seller_id = (SELECT app.require_seller()) AND id = p_id AND status = 'processing' AND p_status IN ('processed', 'skipped', 'failed')
$$;

UPDATE public.shop_events SET payload = '{"removed_after_processing": true}'::jsonb
 WHERE status = 'failed' AND attempts >= 3 AND NOT payload ? 'removed_after_processing';

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.accept_shop_order_versions(uuid, jsonb) OWNER TO app_definer;
ALTER FUNCTION public.claim_shop_events(integer) OWNER TO app_definer;
ALTER FUNCTION public.complete_shop_event(uuid, text, jsonb, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.accept_shop_order_versions(uuid, jsonb), public.claim_shop_events(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.accept_shop_order_versions(uuid, jsonb), public.claim_shop_events(integer) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_order_versions) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0056: order versions exist (use --allow-data-loss after exporting)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.accept_shop_order_versions(uuid, jsonb);
DROP TABLE IF EXISTS public.shop_order_versions;
DROP FUNCTION public.claim_shop_events(integer);
CREATE FUNCTION public.claim_shop_events(p_limit integer DEFAULT 50)
RETURNS TABLE (event_id uuid, kind text, payload jsonb, delivery_id text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE v_seller uuid := app.require_seller();
BEGIN
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.shop_events e
    WHERE e.seller_id = v_seller AND (e.status = 'queued' OR (e.status = 'failed' AND e.attempts < 3))
    ORDER BY e.received_at, e.id LIMIT greatest(1, least(p_limit, 200))
    FOR UPDATE SKIP LOCKED
  ), upd AS (
    UPDATE public.shop_events e SET status = 'processing', attempts = e.attempts + 1 FROM due WHERE e.id = due.id
    RETURNING e.id, e.integration_id, e.payload, e.delivery_id
  )
  SELECT upd.id, i.kind, upd.payload, upd.delivery_id FROM upd JOIN public.shop_integrations i ON i.seller_id = v_seller AND i.id = upd.integration_id;
END $$;

CREATE OR REPLACE FUNCTION public.complete_shop_event(p_id uuid, p_status text, p_result jsonb, p_error text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  -- once imported (or skipped) the raw payload (names, phones) is not kept: the import has what it needs
  UPDATE public.shop_events SET status = p_status, result = p_result, error = left(p_error, 300), processed_at = now(),
         payload = CASE WHEN p_status = 'failed' THEN payload ELSE '{"removed_after_processing": true}'::jsonb END
   WHERE seller_id = (SELECT app.require_seller()) AND id = p_id AND status = 'processing' AND p_status IN ('processed', 'skipped', 'failed')
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.claim_shop_events(integer) OWNER TO app_definer;
ALTER FUNCTION public.complete_shop_event(uuid, text, jsonb, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.claim_shop_events(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_shop_events(integer) TO app_worker;
ALTER TABLE public.shop_events DROP COLUMN IF EXISTS claimed_at;
