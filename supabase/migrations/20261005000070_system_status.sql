-- =============================================================================
-- 20261005000070_system_status
-- The owner's "is everything running?" page (/status) without asking anyone:
-- public.system_status() (owner only) returns in one call
-- - the built-in scheduler: minutes since its last beat and, per job, the last
--   run (slot, status, attempts, times) and the last success. The run log is
--   platform-wide and worker-only (0068); only names, states and times leave
--   it here - never the note, which may name other stores.
-- - this store's ops_health checks, the decisions waiting for the owner, what
--   the books need (cheques due, failed bookings), the last recorded sale, and
--   whether messaging and the morning SMS are switched on.
-- Down: drops the function.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION public.system_status() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sees the system status' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  RETURN jsonb_build_object(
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
END $$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.system_status() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.system_status() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.system_status() TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.system_status();
