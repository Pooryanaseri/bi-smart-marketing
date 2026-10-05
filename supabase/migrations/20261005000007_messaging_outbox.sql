-- =============================================================================
-- 20261005000007_messaging_outbox
-- Real sending behind kill switches (CLAUDE.md §9, checklist step 10).
--
-- campaign_logs becomes a transactional outbox:
--   queued -> sending -> sent -> delivered
--                     \-> queued (retry, exponential backoff) -> ... -> failed (dead letter)
--   queued/sending -> suppressed (consent withdrawn / opted out at send time)
--
-- claim_outbox_batch   : tenant job claims due messages with a lease
--                        (crash-safe: an expired lease is claimable again);
--                        re-checks per-seller kill switch, quiet hours,
--                        consent and that the campaign is still running
-- report_send_result   : records provider result; retries 3 times
--                        (1, 2, 4 min) then dead-letters as 'failed'
-- record_delivery_status / opt_out_by_log : called by public endpoints
--                        (provider webhook, unsubscribe link) ONLY through the
--                        role app_public_actions, which the server assumes
--                        after verifying the webhook secret / HMAC token.
--                        Neither anon nor authenticated may call them.
-- Opt-out applies immediately everywhere: consent off + every pending
-- message of that customer at that seller is suppressed (§9).
-- =============================================================================

-- +migrate Up

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_public_actions') THEN
    CREATE ROLE app_public_actions NOLOGIN NOINHERIT;
  END IF;
  EXECUTE format('GRANT app_public_actions TO %I', current_user);
END $$;
GRANT USAGE ON SCHEMA public TO app_public_actions;

ALTER TABLE public.campaign_logs DROP CONSTRAINT campaign_logs_status_check;
ALTER TABLE public.campaign_logs ADD CONSTRAINT campaign_logs_status_check CHECK (status IN
  ('queued', 'sending', 'sent', 'delivered', 'opened', 'clicked', 'converted', 'failed', 'suppressed'));
ALTER TABLE public.campaign_logs
  ADD COLUMN attempts            integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  ADD COLUMN next_attempt_at     timestamptz,
  ADD COLUMN last_error          text,
  ADD COLUMN provider            text,
  ADD COLUMN provider_message_id text,
  ADD COLUMN failed_at           timestamptz;
CREATE UNIQUE INDEX campaign_logs_provider_message_key
  ON public.campaign_logs (provider, provider_message_id) WHERE provider_message_id IS NOT NULL;
CREATE INDEX idx_campaign_logs_seller_due
  ON public.campaign_logs (seller_id, status, next_attempt_at);

-- ---------------------------------------------------------------------------
-- claim_outbox_batch
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(),
                                          p_lease_seconds integer DEFAULT 300)
RETURNS TABLE (log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text,
               message text, attempt integer, idempotency_key text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND l.status IN ('queued', 'sending')
     AND (NOT cu.marketing_consent OR cu.archived_for_marketing);

  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email, c.message, cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$$;

-- ---------------------------------------------------------------------------
-- report_send_result
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.report_send_result(p_log_id uuid, p_ok boolean, p_provider text,
                                          p_provider_message_id text DEFAULT NULL, p_error text DEFAULT NULL,
                                          p_now timestamptz DEFAULT now())
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller     uuid := app.require_seller();
  l            public.campaign_logs%ROWTYPE;
  max_attempts constant integer := 3;
BEGIN
  SELECT * INTO l FROM public.campaign_logs WHERE id = p_log_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'outbox message not found' USING ERRCODE = 'P0002';
  END IF;
  IF l.status <> 'sending' THEN
    RETURN l.status;                         -- duplicate report: no-op (GR-04)
  END IF;

  IF p_ok THEN
    UPDATE public.campaign_logs
       SET status = 'sent', sent_at = p_now, provider = p_provider, provider_message_id = p_provider_message_id,
           next_attempt_at = NULL, last_error = NULL
     WHERE id = l.id;
    RETURN 'sent';
  ELSIF l.attempts >= max_attempts THEN
    UPDATE public.campaign_logs
       SET status = 'failed', failed_at = p_now, provider = p_provider, last_error = left(p_error, 500),
           next_attempt_at = NULL
     WHERE id = l.id;
    RETURN 'failed';
  ELSE
    UPDATE public.campaign_logs
       SET status = 'queued', provider = p_provider, last_error = left(p_error, 500),
           next_attempt_at = p_now + make_interval(mins => power(2, l.attempts - 1)::integer)
     WHERE id = l.id;
    RETURN 'queued';
  END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- record_delivery_status  (provider webhook, via app_public_actions)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.record_delivery_status(p_provider text, p_provider_message_id text, p_delivered boolean,
                                              p_at timestamptz DEFAULT now())
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  l public.campaign_logs%ROWTYPE;
BEGIN
  SELECT * INTO l FROM public.campaign_logs
   WHERE provider = p_provider AND provider_message_id = p_provider_message_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN 'unknown';
  END IF;
  IF l.status <> 'sent' THEN
    RETURN l.status;                         -- late or duplicate callback: no-op
  END IF;
  IF p_delivered THEN
    UPDATE public.campaign_logs SET status = 'delivered', delivered_at = p_at WHERE id = l.id;
    RETURN 'delivered';
  END IF;
  UPDATE public.campaign_logs SET status = 'failed', failed_at = p_at, last_error = 'provider reported undelivered'
   WHERE id = l.id;
  RETURN 'failed';
END
$$;

-- ---------------------------------------------------------------------------
-- opt_out_by_log  (unsubscribe link, via app_public_actions)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.opt_out_by_log(p_log_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  l          public.campaign_logs%ROWTYPE;
  v_seller   text;
  v_pending  integer;
BEGIN
  SELECT * INTO l FROM public.campaign_logs WHERE id = p_log_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002';
  END IF;

  UPDATE public.customers SET marketing_consent = false
   WHERE seller_id = l.seller_id AND id = l.customer_id;

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = l.seller_id AND customer_id = l.customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_pending = ROW_COUNT;

  SELECT name INTO v_seller FROM public.sellers WHERE id = l.seller_id;
  RETURN jsonb_build_object('seller', v_seller, 'pending_suppressed', v_pending);
END
$$;

REVOKE ALL ON FUNCTION public.claim_outbox_batch(integer, timestamptz, integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.report_send_result(uuid, boolean, text, text, text, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_delivery_status(text, text, boolean, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.opt_out_by_log(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_outbox_batch(integer, timestamptz, integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.report_send_result(uuid, boolean, text, text, text, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_delivery_status(text, text, boolean, timestamptz) TO app_public_actions;
GRANT EXECUTE ON FUNCTION public.opt_out_by_log(uuid) TO app_public_actions;

-- +migrate Down

-- Rolling back would forget which messages were already handed to the
-- provider (provider ids, attempts) and could re-send them after the next Up.
-- Refuse while such state exists, unless the operator explicitly accepts the
-- loss: node scripts/migrate.mjs down --allow-data-loss
-- Rollback plan: stop the outbox worker (MESSAGING_ENABLED=false), let
-- in-flight leases expire, archive campaign_logs, then run Down.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.campaign_logs
              WHERE status IN ('sending', 'sent', 'delivered', 'failed') OR provider_message_id IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0007: campaign_logs holds provider send state (use --allow-data-loss after archiving)';
  END IF;
END $$;

DROP FUNCTION IF EXISTS public.opt_out_by_log(uuid);
DROP FUNCTION IF EXISTS public.record_delivery_status(text, text, boolean, timestamptz);
DROP FUNCTION IF EXISTS public.report_send_result(uuid, boolean, text, text, text, timestamptz);
DROP FUNCTION IF EXISTS public.claim_outbox_batch(integer, timestamptz, integer);
DROP INDEX IF EXISTS public.idx_campaign_logs_seller_due;
DROP INDEX IF EXISTS public.campaign_logs_provider_message_key;
-- 'sending' is unknown to the previous version; such a message may already have
-- reached the provider, so it is failed (never re-queued) to avoid a duplicate.
UPDATE public.campaign_logs SET status = 'failed' WHERE status = 'sending';
ALTER TABLE public.campaign_logs
  DROP COLUMN IF EXISTS failed_at,
  DROP COLUMN IF EXISTS provider_message_id,
  DROP COLUMN IF EXISTS provider,
  DROP COLUMN IF EXISTS last_error,
  DROP COLUMN IF EXISTS next_attempt_at,
  DROP COLUMN IF EXISTS attempts;
ALTER TABLE public.campaign_logs DROP CONSTRAINT campaign_logs_status_check;
ALTER TABLE public.campaign_logs ADD CONSTRAINT campaign_logs_status_check CHECK (status IN
  ('queued', 'sent', 'delivered', 'opened', 'clicked', 'converted', 'failed', 'suppressed'));
REVOKE USAGE ON SCHEMA public FROM app_public_actions;
-- The cluster-wide role app_public_actions is left in place (it owns nothing).
