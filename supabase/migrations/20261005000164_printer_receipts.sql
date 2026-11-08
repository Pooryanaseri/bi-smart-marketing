-- =============================================================================
-- 20261005000164_printer_receipts
-- «چاپگر مجازی»: the shop's own sales software prints its receipt to a small
-- agent on the shop's computer (public/kimia-printer-agent.mjs), which passes
-- it on to the real printer and sends the receipt's text here. A person then
-- turns each receipt into a sale with one tap (or sets it aside): nothing is
-- recorded unseen (the draft is read against the store's products in the app).
-- - printer_agents: one per computer; a name, the SHA-256 of its token (the
--   token is shown once and never stored), revoked_at. RLS: the owner only.
-- - printed_receipts: what an agent sent (text, or «picture only»), unique per
--   store and content hash (a resend is the same receipt); status pending ->
--   recorded (with its invoice) or ignored, by a member, never back. RLS: the
--   store's members read; they may only decide a pending one.
-- - receive_printed_receipt(agent, token hash, ...): the agent's door, before
--   any claim (app_public_actions only): a live agent of an active store, its
--   token's hash, at most 3000 receipts a day per agent.
-- Down: drops the two tables and the function (guarded while receipts exist,
--   unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.printer_agents (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id    uuid NOT NULL REFERENCES public.sellers (id),
  name         text NOT NULL CONSTRAINT printer_agents_name_check CHECK (char_length(btrim(name)) BETWEEN 1 AND 60),
  token_hash   text NOT NULL CONSTRAINT printer_agents_token_hash_check CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  created_by   uuid NOT NULL DEFAULT app.current_user_id(),
  created_at   timestamptz NOT NULL DEFAULT now(),
  last_seen_at timestamptz,
  revoked_at   timestamptz,
  CONSTRAINT printer_agents_seller_id_id_key UNIQUE (seller_id, id)
);
CREATE UNIQUE INDEX uq_printer_agents_token_hash ON public.printer_agents (token_hash);
CREATE INDEX idx_printer_agents_seller_created ON public.printer_agents (seller_id, created_at);
ALTER TABLE public.printer_agents ENABLE ROW LEVEL SECURITY;
CREATE POLICY printer_agents_owner_select ON public.printer_agents FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY printer_agents_owner_insert ON public.printer_agents FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY printer_agents_owner_update ON public.printer_agents FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
REVOKE ALL ON public.printer_agents FROM anon, authenticated;
GRANT SELECT, INSERT ON public.printer_agents TO authenticated;
GRANT UPDATE (name, revoked_at) ON public.printer_agents TO authenticated;
CREATE TRIGGER printer_agents_enforce_seller_id BEFORE INSERT OR UPDATE ON public.printer_agents
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER printer_agents_audit AFTER INSERT OR DELETE OR UPDATE ON public.printer_agents
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('printer_agent', 'seller_id', 'name,revoked_at');
COMMENT ON TABLE public.printer_agents IS 'a shop computer that sends printed receipts (0164); the token is kept only as its SHA-256';

CREATE TABLE public.printed_receipts (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id    uuid NOT NULL REFERENCES public.sellers (id),
  agent_id     uuid NOT NULL,
  content_hash text NOT NULL CONSTRAINT printed_receipts_hash_check CHECK (content_hash ~ '^[0-9a-f]{64}$'),
  body         text NOT NULL CONSTRAINT printed_receipts_body_check CHECK (char_length(body) <= 20000),
  image_only   boolean NOT NULL DEFAULT false,
  printed_at   timestamptz NOT NULL,
  received_at  timestamptz NOT NULL DEFAULT now(),
  status       text NOT NULL DEFAULT 'pending' CONSTRAINT printed_receipts_status_check CHECK (status IN ('pending', 'recorded', 'ignored')),
  invoice_id   uuid,
  decided_by   uuid,
  decided_at   timestamptz,
  CONSTRAINT printed_receipts_agent_fk FOREIGN KEY (seller_id, agent_id) REFERENCES public.printer_agents (seller_id, id),
  CONSTRAINT printed_receipts_recorded_has_invoice CHECK (status <> 'recorded' OR invoice_id IS NOT NULL)
);
CREATE UNIQUE INDEX uq_printed_receipts_seller_hash ON public.printed_receipts (seller_id, content_hash);
CREATE INDEX idx_printed_receipts_seller_status_received ON public.printed_receipts (seller_id, status, received_at);
CREATE INDEX idx_printed_receipts_agent_received ON public.printed_receipts (agent_id, received_at);
ALTER TABLE public.printed_receipts ENABLE ROW LEVEL SECURITY;
CREATE POLICY printed_receipts_tenant_select ON public.printed_receipts FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
-- a member decides a pending receipt once: recorded (with its invoice) or set aside
CREATE POLICY printed_receipts_decide ON public.printed_receipts FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND status = 'pending')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND status IN ('recorded', 'ignored')
              AND decided_by = (SELECT app.current_user_id()));
REVOKE ALL ON public.printed_receipts FROM anon, authenticated;
GRANT SELECT ON public.printed_receipts TO authenticated;
GRANT UPDATE (status, invoice_id, decided_by, decided_at) ON public.printed_receipts TO authenticated;
COMMENT ON TABLE public.printed_receipts IS 'receipts printed by the shop''s own software, waiting for a person to record them (0164)';

-- the agent's door (no claim yet): a live agent of an active store and its token; one row per receipt
CREATE OR REPLACE FUNCTION public.receive_printed_receipt(p_agent uuid, p_token_hash text, p_body text, p_image_only boolean,
                                                          p_printed_at timestamptz, p_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE a record; v_id uuid;
BEGIN
  IF p_agent IS NULL OR p_token_hash IS NULL OR p_token_hash !~ '^[0-9a-f]{64}$' OR p_hash IS NULL OR p_hash !~ '^[0-9a-f]{64}$'
     OR p_body IS NULL OR char_length(p_body) > 20000 OR p_printed_at IS NULL THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  SELECT pa.id, pa.seller_id INTO a FROM public.printer_agents pa JOIN public.sellers s ON s.id = pa.seller_id AND s.status = 'active'
   WHERE pa.id = p_agent AND pa.token_hash = p_token_hash AND pa.revoked_at IS NULL;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'refused'); END IF;
  UPDATE public.printer_agents SET last_seen_at = now() WHERE id = a.id;
  IF (SELECT count(*) FROM public.printed_receipts r WHERE r.agent_id = a.id AND r.received_at > now() - interval '1 day') >= 3000 THEN
    RETURN jsonb_build_object('status', 'limit');
  END IF;
  INSERT INTO public.printed_receipts (seller_id, agent_id, content_hash, body, image_only, printed_at)
  VALUES (a.seller_id, a.id, p_hash, p_body, coalesce(p_image_only, false), least(p_printed_at, now() + interval '5 minutes'))
  ON CONFLICT (seller_id, content_hash) DO NOTHING RETURNING id INTO v_id;
  RETURN jsonb_build_object('status', CASE WHEN v_id IS NULL THEN 'duplicate' ELSE 'stored' END, 'id', v_id);
END
$function$;
REVOKE ALL ON FUNCTION public.receive_printed_receipt(uuid, text, text, boolean, timestamp with time zone, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.receive_printed_receipt(uuid, text, text, boolean, timestamp with time zone, text) TO app_public_actions;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.printed_receipts) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'printed receipts exist; revert with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.receive_printed_receipt(uuid, text, text, boolean, timestamp with time zone, text);
DROP TABLE IF EXISTS public.printed_receipts;
DROP TABLE IF EXISTS public.printer_agents;
