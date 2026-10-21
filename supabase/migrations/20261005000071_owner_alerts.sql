-- =============================================================================
-- 20261005000071_owner_alerts
-- When the system status turns red, the owner hears about it by SMS - no need
-- to keep opening /status:
-- - owner_notifications.kind: + 'alert' (one row per store, day and problem).
-- - claim_owner_alert(p_now) (worker only, called by the hourly health-check):
--   works out this store's critical ops_health checks itself (the caller cannot
--   choose them), keeps the ones not yet alerted today (or whose SMS failed:
--   at most 3 attempts), and returns them with the owner's phone. Nothing in
--   the store's quiet hours (the next hourly check after them sends it if the
--   problem is still there), nothing when the owner switched notifications
--   off or has no phone.
-- Down: refused while alerts exist (unless --allow-data-loss); restores the
--   kind check and drops the function.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.owner_notifications DROP CONSTRAINT owner_notifications_kind_check;
ALTER TABLE public.owner_notifications ADD CONSTRAINT owner_notifications_kind_check CHECK (kind IN ('daily_digest', 'alert'));

CREATE FUNCTION public.claim_owner_alert(p_now timestamptz DEFAULT now())
RETURNS TABLE (notification_ids uuid[], phone text, checks text[], idempotency_key text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_day    date;
  v_quiet  boolean;
  c        jsonb;
  v_id     uuid;
  v_ids    uuid[] := '{}';
  v_checks text[] := '{}';
BEGIN
  IF coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'only the scheduled worker sends alerts' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.owner_notify_enabled OR s.owner_notify_phone IS NULL THEN RETURN; END IF;
  v_local := p_now AT TIME ZONE coalesce(s.timezone, app.business_tz());
  v_day := v_local::date;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN RETURN; END IF;

  FOR c IN SELECT value FROM jsonb_array_elements(public.ops_health(p_now) -> 'checks') WHERE value ->> 'status' = 'critical' ORDER BY value ->> 'check' LOOP
    v_id := NULL;
    INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
    VALUES (v_seller, v_day, 'alert', c, '', 'sending', 'owner-alert:' || v_day || ':' || (c ->> 'check'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING id INTO v_id;
    IF v_id IS NULL THEN
      -- already alerted today: only a failed SMS (or one stuck for 30 minutes) is tried again, at most 3 times
      UPDATE public.owner_notifications n
         SET status = 'sending', attempts = n.attempts + 1, claimed_at = now(), summary = c, error = NULL
       WHERE n.seller_id = v_seller AND n.idempotency_key = 'owner-alert:' || v_day || ':' || (c ->> 'check') AND n.attempts < 3
         AND (n.status = 'failed' OR (n.status = 'sending' AND n.claimed_at < now() - interval '30 minutes'))
      RETURNING n.id INTO v_id;
    END IF;
    IF v_id IS NOT NULL THEN
      v_ids := v_ids || v_id;
      v_checks := v_checks || (c ->> 'check');
    END IF;
  END LOOP;
  IF cardinality(v_ids) = 0 THEN RETURN; END IF;
  RETURN QUERY SELECT v_ids, s.owner_notify_phone, v_checks, 'owner-alert:' || v_day || ':' || array_to_string(v_checks, '+');
END $$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.claim_owner_alert(timestamptz) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.claim_owner_alert(timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_owner_alert(timestamptz) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.owner_notifications WHERE kind = 'alert') AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0071: owner alerts exist (use --allow-data-loss)';
  END IF;
END $$;
DELETE FROM public.owner_notifications WHERE kind = 'alert';
DROP FUNCTION IF EXISTS public.claim_owner_alert(timestamptz);
ALTER TABLE public.owner_notifications DROP CONSTRAINT owner_notifications_kind_check;
ALTER TABLE public.owner_notifications ADD CONSTRAINT owner_notifications_kind_check CHECK (kind = 'daily_digest');
