-- =============================================================================
-- 20261005000172_owner_alerts_bale
-- A red system status (the nightly analysis not done, the scheduler stopped,
-- messages stuck…) reached the owner by SMS only, and only with a phone number:
-- an owner who linked only Bale (allowed since 0136) got no alert at all.
-- - claim_owner_alert: also for an owner with only a linked Bale chat, and it
--   returns that chat; the health-check job sends to Bale first when linked
--   and Bale is on, else (or when Bale fails) by SMS, like the morning digest.
-- - system_status: the owner's status page counts an owner with only Bale as
--   notified (it said «off»).
-- - public.worker_stopped_minutes(): for the owner's frame on every page — the
--   minutes since the scheduler's last tick once a scheduler that was running
--   has stopped (beyond app.worker_stale_after), else NULL; the health check
--   cannot alert then, since it runs on that scheduler.
-- Down: the 0071 claim (phone required, no chat), the 0114 system_status, the
--   new function dropped.
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;
DROP FUNCTION public.claim_owner_alert(timestamptz);
CREATE FUNCTION public.claim_owner_alert(p_now timestamptz DEFAULT now())
RETURNS TABLE (notification_ids uuid[], phone text, checks text[], idempotency_key text, bale_chat_id text)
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
  -- 0172: SMS to the owner's number, or Bale to the owner's linked chat (the owner may have only Bale, 0136)
  IF NOT FOUND OR NOT s.owner_notify_enabled OR (s.owner_notify_phone IS NULL AND s.owner_bale_chat_id IS NULL) THEN RETURN; END IF;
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
  RETURN QUERY SELECT v_ids, s.owner_notify_phone, v_checks, 'owner-alert:' || v_day || ':' || array_to_string(v_checks, '+'), s.owner_bale_chat_id;
END $$;
ALTER FUNCTION public.claim_owner_alert(timestamptz) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_owner_alert(timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_owner_alert(timestamptz) TO app_worker;

-- the owner's status page: notifications are on with a phone or a linked Bale chat
CREATE OR REPLACE FUNCTION public.system_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sees the system status' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  RETURN jsonb_build_object(
    'worker_stale_after', app.worker_stale_after(),
    'sms_credit', app.sms_credit_state(now()),
    'worker_minutes', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'jobs', coalesce((
      SELECT jsonb_agg(jsonb_build_object('job', l.job, 'slot', l.slot, 'status', l.status, 'attempts', l.attempts,
               'started_at', l.started_at, 'finished_at', l.finished_at,
               'last_success_at', (SELECT max(x.finished_at) FROM public.scheduler_runs x WHERE x.job = l.job AND x.status = 'succeeded')) ORDER BY l.job)
        FROM (SELECT DISTINCT ON (r.job) r.job, r.slot, r.status, r.attempts, r.started_at, r.finished_at
                FROM public.scheduler_runs r WHERE r.job <> '_worker' ORDER BY r.job, r.started_at DESC) l), '[]'::jsonb),
    'health', public.ops_health(now()),
    'pending', public.pending_decisions_summary(),
    'books', app.acc_digest_items(v_seller, (now() AT TIME ZONE app.business_tz())::date),
    'last_sale_at', (SELECT max(i.created_at) FROM public.invoices i WHERE i.seller_id = v_seller),
    'messaging_enabled', coalesce(s.messaging_enabled, false),
    -- 0172: an owner with only a linked Bale chat is notified too (0136)
    'owner_notify_enabled', coalesce(s.owner_notify_enabled AND (s.owner_notify_phone IS NOT NULL OR s.owner_bale_chat_id IS NOT NULL), false));
END $function$;

-- every page (the owner's frame): minutes since the scheduler's last tick, only once a scheduler that was running has
-- stopped (beyond app.worker_stale_after); NULL otherwise, and for anyone but the owner. One index probe, no checks run.
CREATE FUNCTION public.worker_stopped_minutes()
 RETURNS numeric
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT m FROM (SELECT round((extract(epoch FROM now() - max(r.finished_at)) / 60)::numeric) AS m
                   FROM public.scheduler_runs r WHERE r.job = '_worker') x
   WHERE coalesce(app.current_seller_role(), '') = 'owner' AND x.m > app.worker_stale_after()
$function$;
ALTER FUNCTION public.worker_stopped_minutes() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.worker_stopped_minutes() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.worker_stopped_minutes() TO authenticated;
REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

GRANT CREATE ON SCHEMA public TO app_definer;
DROP FUNCTION public.claim_owner_alert(timestamptz);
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
ALTER FUNCTION public.claim_owner_alert(timestamptz) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_owner_alert(timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_owner_alert(timestamptz) TO app_worker;
DROP FUNCTION IF EXISTS public.worker_stopped_minutes();
CREATE OR REPLACE FUNCTION public.system_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sees the system status' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  RETURN jsonb_build_object(
    'worker_stale_after', app.worker_stale_after(),
    'sms_credit', app.sms_credit_state(now()),
    'worker_minutes', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'jobs', coalesce((
      SELECT jsonb_agg(jsonb_build_object('job', l.job, 'slot', l.slot, 'status', l.status, 'attempts', l.attempts,
               'started_at', l.started_at, 'finished_at', l.finished_at,
               'last_success_at', (SELECT max(x.finished_at) FROM public.scheduler_runs x WHERE x.job = l.job AND x.status = 'succeeded')) ORDER BY l.job)
        FROM (SELECT DISTINCT ON (r.job) r.job, r.slot, r.status, r.attempts, r.started_at, r.finished_at
                FROM public.scheduler_runs r WHERE r.job <> '_worker' ORDER BY r.job, r.started_at DESC) l), '[]'::jsonb),
    'health', public.ops_health(now()),
    'pending', public.pending_decisions_summary(),
    'books', app.acc_digest_items(v_seller, (now() AT TIME ZONE app.business_tz())::date),
    'last_sale_at', (SELECT max(i.created_at) FROM public.invoices i WHERE i.seller_id = v_seller),
    'messaging_enabled', coalesce(s.messaging_enabled, false),
    'owner_notify_enabled', coalesce(s.owner_notify_enabled AND s.owner_notify_phone IS NOT NULL, false));
END $function$;
REVOKE CREATE ON SCHEMA public FROM app_definer;
