-- =============================================================================
-- 20261005000055_shop_integrations
-- Orders from the online shop arrive by themselves (WooCommerce order webhooks,
-- or a generic JSON of import rows), through the same validated import path as
-- CSV files (import_batch: GR-08 statuses, per-row errors, idempotent).
-- - shop_integrations: one per source, OFF until the owner turns it on; no
--   secret is stored: the webhook signing key is derived on the server from
--   SHOP_WEBHOOK_MASTER_KEY, the integration id and secret_version (rotation =
--   version + 1). Global switch SHOP_WEBHOOKS_ENABLED=true is also required.
-- - shop_events: the inbox (one row per delivery id, never twice).
-- - receive_shop_event / shop_integration_for_webhook: the webhook route
--   (role app_public_actions, after checking the signature) only queues the
--   event; like record_delivery_status it runs as the migration owner because
--   the route has no seller session. It accepts only an enabled integration.
-- - claim_shop_events / complete_shop_event: the worker
--   (scripts/jobs/process-shop-events.mjs) maps and imports with seller claims.
-- - create / enable / rotate: owner only. The raw payload is dropped once processed.
-- Reversible (guarded when events exist).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.shop_integrations (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id        uuid NOT NULL REFERENCES public.sellers (id),
  kind             text NOT NULL CHECK (kind IN ('woocommerce', 'generic')),
  name             text NOT NULL CHECK (length(btrim(name)) BETWEEN 2 AND 60),
  enabled          boolean NOT NULL DEFAULT false,
  secret_version   integer NOT NULL DEFAULT 1 CHECK (secret_version >= 1),
  events_received  integer NOT NULL DEFAULT 0,
  last_event_at    timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, id),
  UNIQUE (seller_id, name)
);
CREATE INDEX idx_shop_integrations_seller_created ON public.shop_integrations (seller_id, created_at DESC);

CREATE TABLE public.shop_events (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  integration_id uuid NOT NULL,
  delivery_id    text NOT NULL CHECK (length(delivery_id) BETWEEN 1 AND 200),
  payload        jsonb NOT NULL,
  status         text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'processing', 'processed', 'skipped', 'failed')),
  attempts       integer NOT NULL DEFAULT 0,
  result         jsonb,
  error          text,
  received_at    timestamptz NOT NULL DEFAULT now(),
  processed_at   timestamptz,
  UNIQUE (seller_id, integration_id, delivery_id),
  FOREIGN KEY (seller_id, integration_id) REFERENCES public.shop_integrations (seller_id, id)
);
CREATE INDEX idx_shop_events_seller_status ON public.shop_events (seller_id, status, received_at);
CREATE INDEX idx_shop_events_integration ON public.shop_events (seller_id, integration_id);

ALTER TABLE public.shop_integrations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shop_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY shop_integrations_tenant_select ON public.shop_integrations FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY shop_events_owner_select ON public.shop_events FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY shop_integrations_definer_tenant ON public.shop_integrations FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY shop_events_definer_tenant ON public.shop_events FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER shop_integrations_enforce_seller_id BEFORE INSERT OR UPDATE ON public.shop_integrations FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER shop_events_enforce_seller_id BEFORE INSERT OR UPDATE ON public.shop_events FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.shop_integrations, public.shop_events FROM anon, authenticated;
GRANT SELECT ON public.shop_integrations, public.shop_events TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.shop_integrations, public.shop_events TO app_definer;

-- ---- owner -------------------------------------------------------------------
CREATE FUNCTION public.create_shop_integration(p_kind text, p_name text)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_id uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner connects a shop' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.shop_integrations (seller_id, kind, name) VALUES (v_seller, p_kind, btrim(p_name)) RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION public.set_shop_integration(p_id uuid, p_enabled boolean, p_rotate boolean DEFAULT false)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); r public.shop_integrations%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner changes a shop connection' USING ERRCODE = '42501'; END IF;
  UPDATE public.shop_integrations SET enabled = p_enabled, secret_version = secret_version + CASE WHEN p_rotate THEN 1 ELSE 0 END
   WHERE seller_id = v_seller AND id = p_id RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'shop connection not found' USING ERRCODE = 'P0002'; END IF;
  RETURN jsonb_build_object('id', r.id, 'enabled', r.enabled, 'secret_version', r.secret_version);
END $$;

-- ---- webhook route (no seller session; queues only) ---------------------------
CREATE FUNCTION public.shop_integration_for_webhook(p_id uuid)
RETURNS TABLE (kind text, secret_version integer)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT i.kind, i.secret_version FROM public.shop_integrations i WHERE i.id = p_id AND i.enabled
$$;

CREATE FUNCTION public.receive_shop_event(p_id uuid, p_delivery_id text, p_payload jsonb)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE i public.shop_integrations%ROWTYPE; v_new uuid;
BEGIN
  SELECT * INTO i FROM public.shop_integrations WHERE id = p_id AND enabled FOR UPDATE;
  IF NOT FOUND THEN RETURN 'disabled'; END IF;
  IF octet_length(p_payload::text) > 1048576 THEN RETURN 'too_large'; END IF;
  INSERT INTO public.shop_events (seller_id, integration_id, delivery_id, payload)
  VALUES (i.seller_id, i.id, left(p_delivery_id, 200), p_payload)
  ON CONFLICT (seller_id, integration_id, delivery_id) DO NOTHING RETURNING id INTO v_new;
  IF v_new IS NULL THEN RETURN 'duplicate'; END IF;
  UPDATE public.shop_integrations SET events_received = events_received + 1, last_event_at = now() WHERE id = i.id;
  RETURN 'queued';
END $$;

-- ---- worker --------------------------------------------------------------------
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

CREATE FUNCTION public.complete_shop_event(p_id uuid, p_status text, p_result jsonb, p_error text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  -- once imported (or skipped) the raw payload (names, phones) is not kept: the import has what it needs
  UPDATE public.shop_events SET status = p_status, result = p_result, error = left(p_error, 300), processed_at = now(),
         payload = CASE WHEN p_status = 'failed' THEN payload ELSE '{"removed_after_processing": true}'::jsonb END
   WHERE seller_id = (SELECT app.require_seller()) AND id = p_id AND status = 'processing' AND p_status IN ('processed', 'skipped', 'failed')
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.create_shop_integration(text, text) OWNER TO app_definer;
ALTER FUNCTION public.set_shop_integration(uuid, boolean, boolean) OWNER TO app_definer;
ALTER FUNCTION public.claim_shop_events(integer) OWNER TO app_definer;
ALTER FUNCTION public.complete_shop_event(uuid, text, jsonb, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.create_shop_integration(text, text), public.set_shop_integration(uuid, boolean, boolean),
  public.shop_integration_for_webhook(uuid), public.receive_shop_event(uuid, text, jsonb),
  public.claim_shop_events(integer), public.complete_shop_event(uuid, text, jsonb, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.create_shop_integration(text, text), public.set_shop_integration(uuid, boolean, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.shop_integration_for_webhook(uuid), public.receive_shop_event(uuid, text, jsonb) TO app_public_actions;
GRANT EXECUTE ON FUNCTION public.claim_shop_events(integer), public.complete_shop_event(uuid, text, jsonb, text) TO app_worker;
-- owner changes are audited (counters updated by the webhook are not audited fields)
CREATE TRIGGER shop_integrations_audit AFTER INSERT OR UPDATE OR DELETE ON public.shop_integrations
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('shop_integration', 'seller_id', 'kind,name,enabled,secret_version');

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.shop_events) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0055: shop events were received (use --allow-data-loss after exporting)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.complete_shop_event(uuid, text, jsonb, text);
DROP FUNCTION IF EXISTS public.claim_shop_events(integer);
DROP FUNCTION IF EXISTS public.receive_shop_event(uuid, text, jsonb);
DROP FUNCTION IF EXISTS public.shop_integration_for_webhook(uuid);
DROP FUNCTION IF EXISTS public.set_shop_integration(uuid, boolean, boolean);
DROP FUNCTION IF EXISTS public.create_shop_integration(text, text);
DROP TABLE IF EXISTS public.shop_events;
DROP TABLE IF EXISTS public.shop_integrations;
