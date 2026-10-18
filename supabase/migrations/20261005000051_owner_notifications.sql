-- =============================================================================
-- 20261005000051_owner_notifications
-- Decisions should not wait for the owner to open the dashboard: a daily SMS
-- digest tells the owner how many decisions wait (link to /today).
-- - messaging_settings.owner_notify_enabled (default off) and
--   owner_notify_phone (the owner's own number; not a customer's).
-- - pending_decisions_summary(): counts of what waits for the owner (campaigns
--   and incentive suggestions to approve, bundles, self-corrections, referral
--   reviews, approved campaigns held back by the dispatch re-gate).
-- - owner_notifications: one digest per seller per day (idempotency key), with
--   the provider result - auditable, never sent twice.
-- - claim_owner_digest(day) / record_owner_notification(...): worker only.
-- The job (scripts/jobs/notify-owner.mjs) also needs the global switch
-- OWNER_NOTIFICATIONS_ENABLED=true. Reversible.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.messaging_settings
  ADD COLUMN owner_notify_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN owner_notify_phone text CHECK (owner_notify_phone IS NULL OR owner_notify_phone ~ '^\+?[0-9]{10,15}$'),
  ADD CONSTRAINT messaging_settings_owner_notify_needs_phone CHECK (NOT owner_notify_enabled OR owner_notify_phone IS NOT NULL);

CREATE TABLE public.owner_notifications (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id           uuid NOT NULL REFERENCES public.sellers (id),
  day                 date NOT NULL,
  kind                text NOT NULL CHECK (kind IN ('daily_digest')),
  summary             jsonb NOT NULL,
  text                text NOT NULL,
  status              text NOT NULL CHECK (status IN ('sending', 'sent', 'failed')),
  provider            text,
  provider_message_id text,
  error               text,
  idempotency_key     text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  created_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, idempotency_key)
);
CREATE INDEX idx_owner_notifications_seller_created ON public.owner_notifications (seller_id, created_at DESC);
ALTER TABLE public.owner_notifications ENABLE ROW LEVEL SECURITY;
CREATE POLICY owner_notifications_tenant_select ON public.owner_notifications FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY owner_notifications_definer_tenant ON public.owner_notifications FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER owner_notifications_enforce_seller_id BEFORE INSERT OR UPDATE ON public.owner_notifications FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.owner_notifications FROM anon, authenticated;
GRANT SELECT ON public.owner_notifications TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.owner_notifications TO app_definer;

/** What waits for the owner right now. */
CREATE FUNCTION public.pending_decisions_summary()
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'campaigns', (SELECT count(*) FROM public.campaigns WHERE seller_id = app.require_seller() AND status = 'pending_approval'),
    'suggestions', (SELECT count(*) FROM public.smart_suggestions WHERE seller_id = app.require_seller() AND status = 'pending_approval' AND expires_at > now()),
    'bundles', (SELECT count(*) FROM public.bundle_offers WHERE seller_id = app.require_seller() AND status = 'proposed'),
    'corrections', (SELECT count(*) FROM public.uplift_corrections WHERE seller_id = app.require_seller() AND status = 'proposed'),
    'referrals', (SELECT count(*) FROM public.referral_logs WHERE seller_id = app.require_seller() AND status = 'review'),
    'held_back', (SELECT count(*) FROM public.campaigns WHERE seller_id = app.require_seller() AND status = 'approved' AND decision_note = 'regate_non_incremental_profit'))
$$;

/** Worker: today's digest for this seller, or nothing (off, no phone, nothing waiting, already sent). */
CREATE FUNCTION public.claim_owner_digest(p_day date)
RETURNS TABLE (notification_id uuid, phone text, summary jsonb, idempotency_key text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

/** Worker: the provider's answer for a claimed digest. */
CREATE FUNCTION public.record_owner_notification(p_id uuid, p_text text, p_ok boolean, p_provider text, p_provider_id text, p_error text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.owner_notifications
     SET text = p_text, status = CASE WHEN p_ok THEN 'sent' ELSE 'failed' END, provider = p_provider,
         provider_message_id = p_provider_id, error = left(p_error, 300)
   WHERE seller_id = app.require_seller() AND id = p_id AND status = 'sending'
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.pending_decisions_summary() OWNER TO app_definer;
ALTER FUNCTION public.claim_owner_digest(date) OWNER TO app_definer;
ALTER FUNCTION public.record_owner_notification(uuid, text, boolean, text, text, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.pending_decisions_summary() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_owner_digest(date) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.record_owner_notification(uuid, text, boolean, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pending_decisions_summary() TO authenticated, app_worker;
GRANT EXECUTE ON FUNCTION public.claim_owner_digest(date), public.record_owner_notification(uuid, text, boolean, text, text, text) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.owner_notifications) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0051: owner notifications were recorded (use --allow-data-loss after exporting)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.record_owner_notification(uuid, text, boolean, text, text, text);
DROP FUNCTION IF EXISTS public.claim_owner_digest(date);
DROP FUNCTION IF EXISTS public.pending_decisions_summary();
DROP TABLE IF EXISTS public.owner_notifications;
ALTER TABLE public.messaging_settings DROP CONSTRAINT IF EXISTS messaging_settings_owner_notify_needs_phone,
  DROP COLUMN IF EXISTS owner_notify_phone, DROP COLUMN IF EXISTS owner_notify_enabled;
