-- =============================================================================
-- 20261005000059_owner_calendar_and_digest_retry
-- Two decisions of the owner after the 0058 review:
-- 1. The events calendar is the owner's: insert, update and delete need the
--    owner role in the database too (the page and server action already did;
--    staff could still write through the database API). Reading is unchanged.
-- 2. The owner's daily digest is retried: a failed send, or one stuck in
--    "sending" for 30 minutes after a crash, is claimed again on the same day,
--    at most 3 attempts, with the same idempotency key. A sent digest is never
--    sent twice. Run job:notify-owner a few times in the morning.
-- Reversible: Down restores the previous policies and definitions exactly.
-- =============================================================================

-- +migrate Up

DROP POLICY events_calendar_tenant_insert ON public.events_calendar;
DROP POLICY events_calendar_tenant_update ON public.events_calendar;
DROP POLICY events_calendar_tenant_delete ON public.events_calendar;
CREATE POLICY events_calendar_owner_insert ON public.events_calendar FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY events_calendar_owner_update ON public.events_calendar FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY events_calendar_owner_delete ON public.events_calendar FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');

ALTER TABLE public.owner_notifications ADD COLUMN attempts smallint NOT NULL DEFAULT 1 CHECK (attempts BETWEEN 1 AND 3);
ALTER TABLE public.owner_notifications ADD COLUMN claimed_at timestamptz;
UPDATE public.owner_notifications SET claimed_at = created_at WHERE claimed_at IS NULL;
ALTER TABLE public.owner_notifications ALTER COLUMN claimed_at SET DEFAULT now();

CREATE OR REPLACE FUNCTION public.claim_owner_digest(p_day date)
 RETURNS TABLE(notification_id uuid, phone text, summary jsonb, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_sum    jsonb := public.pending_decisions_summary();
  v_total  integer;
  v_key    text := 'owner-digest:' || p_day;
  v_id     uuid;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.owner_notify_enabled OR s.owner_notify_phone IS NULL THEN RETURN; END IF;
  SELECT sum(value::integer) INTO v_total FROM jsonb_each_text(v_sum);
  IF coalesce(v_total, 0) = 0 THEN RETURN; END IF;
  INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
  VALUES (v_seller, p_day, 'daily_digest', v_sum, '', 'sending', v_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- already claimed today: sent = never twice; failed, or stuck after a crash for 30 minutes = try again,
    -- at most 3 attempts a day, with the same idempotency key (a panel that got it does not send it twice) (0059)
    UPDATE public.owner_notifications n
       SET status = 'sending', attempts = n.attempts + 1, claimed_at = now(), summary = v_sum, error = NULL
     WHERE n.seller_id = v_seller AND n.idempotency_key = v_key AND n.attempts < 3
       AND (n.status = 'failed' OR (n.status = 'sending' AND n.claimed_at < now() - interval '30 minutes'))
    RETURNING n.id INTO v_id;
    IF v_id IS NULL THEN RETURN; END IF;
  END IF;
  RETURN QUERY SELECT v_id, s.owner_notify_phone, v_sum, v_key;
END
$function$;

CREATE OR REPLACE FUNCTION public.record_owner_notification(p_id uuid, p_text text, p_ok boolean, p_provider text, p_provider_id text, p_error text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  UPDATE public.owner_notifications
     SET text = p_text, status = CASE WHEN p_ok THEN 'sent' ELSE 'failed' END, provider = p_provider,
         provider_message_id = p_provider_id, error = left(p_error, 300)
   WHERE seller_id = (SELECT app.require_seller()) AND id = p_id AND status = 'sending'
$function$;

-- +migrate Down

DROP POLICY IF EXISTS events_calendar_owner_insert ON public.events_calendar;
DROP POLICY IF EXISTS events_calendar_owner_update ON public.events_calendar;
DROP POLICY IF EXISTS events_calendar_owner_delete ON public.events_calendar;
CREATE POLICY events_calendar_tenant_insert ON public.events_calendar FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY events_calendar_tenant_update ON public.events_calendar FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY events_calendar_tenant_delete ON public.events_calendar FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));

CREATE OR REPLACE FUNCTION public.claim_owner_digest(p_day date)
 RETURNS TABLE(notification_id uuid, phone text, summary jsonb, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_sum    jsonb := public.pending_decisions_summary();
  v_total  integer;
  v_key    text := 'owner-digest:' || p_day;
  v_id     uuid;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.owner_notify_enabled OR s.owner_notify_phone IS NULL THEN RETURN; END IF;
  SELECT sum(value::integer) INTO v_total FROM jsonb_each_text(v_sum);
  IF coalesce(v_total, 0) = 0 THEN RETURN; END IF;
  INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
  VALUES (v_seller, p_day, 'daily_digest', v_sum, '', 'sending', v_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN RETURN; END IF;     -- already claimed today: never twice
  RETURN QUERY SELECT v_id, s.owner_notify_phone, v_sum, v_key;
END
$function$;

CREATE OR REPLACE FUNCTION public.record_owner_notification(p_id uuid, p_text text, p_ok boolean, p_provider text, p_provider_id text, p_error text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  UPDATE public.owner_notifications
     SET text = p_text, status = CASE WHEN p_ok THEN 'sent' ELSE 'failed' END, provider = p_provider,
         provider_message_id = p_provider_id, error = left(p_error, 300)
   WHERE seller_id = app.require_seller() AND id = p_id AND status = 'sending'
$function$;

ALTER TABLE public.owner_notifications DROP COLUMN IF EXISTS claimed_at;
ALTER TABLE public.owner_notifications DROP COLUMN IF EXISTS attempts;
