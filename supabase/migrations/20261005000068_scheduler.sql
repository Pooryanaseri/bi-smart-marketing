-- =============================================================================
-- 20261005000068_scheduler
-- The background jobs ran only when someone (or an outside cron) started each
-- one. The built-in scheduler (scripts/worker.mjs, `npm run worker`) runs every
-- job on its own timetable; this table is its memory:
-- - scheduler_runs: one row per (job, slot): a slot is the minute / day / week
--   the run belongs to, so a run is never done twice (GR-04), a slot missed
--   while the worker was down is caught up once, and two workers cannot run
--   the same job at the same time (claim = one INSERT .. ON CONFLICT).
--   Global operations data (no seller_id, no customer data): only the worker
--   (app_worker) and definer functions read it.
-- - scheduler_claim / scheduler_finish / scheduler_purge: the worker's calls.
-- - scheduler_heartbeat(): minutes since the worker last beat + the jobs that
--   failed in 24 h (names only); /api/health shows it to an uptime monitor, so
--   a dead worker is noticed even though it can no longer alert by itself.
-- - ops_health: + minutes_since_scheduler (critical > 15 once the worker has
--   run) and scheduled_job_failures_24h (warn).
-- Down: restores ops_health; drops the functions and the table (run log only).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.scheduler_runs (
  job         text NOT NULL CHECK (job ~ '^[a-z_][a-z0-9_-]{0,59}$'),
  slot        text NOT NULL CHECK (length(slot) BETWEEN 1 AND 40),
  status      text NOT NULL CHECK (status IN ('running', 'succeeded', 'failed')),
  attempts    integer NOT NULL DEFAULT 1 CHECK (attempts > 0),
  started_at  timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  exit_code   integer,
  note        text CHECK (length(note) <= 300),
  PRIMARY KEY (job, slot)
);
CREATE INDEX idx_scheduler_runs_finished ON public.scheduler_runs (finished_at);
CREATE INDEX idx_scheduler_runs_running ON public.scheduler_runs (job) WHERE status = 'running';
ALTER TABLE public.scheduler_runs ENABLE ROW LEVEL SECURITY;
-- the worker, and functions running as app_definer (heartbeat, ops_health); nobody else
CREATE POLICY scheduler_runs_server ON public.scheduler_runs FOR ALL
  USING (app.is_trusted_server_role() OR current_user = 'app_definer')
  WITH CHECK (app.is_trusted_server_role());
REVOKE ALL ON public.scheduler_runs FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.scheduler_runs TO app_worker;
GRANT SELECT ON public.scheduler_runs TO app_definer;

/**
 * Claim (job, slot) for a run: the attempt number, or NULL when it is not this caller's to run
 * (done, already running, out of attempts, waiting for its backoff, or the same job still runs another slot).
 * A run that has been 'running' longer than p_timeout is taken as crashed and may be claimed again.
 */
CREATE FUNCTION public.scheduler_claim(p_job text, p_slot text, p_max_attempts integer, p_timeout interval, p_backoff interval)
RETURNS integer LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v integer;
BEGIN
  IF NOT app.is_trusted_server_role() THEN RAISE EXCEPTION 'the scheduler runs as app_worker' USING ERRCODE = '42501'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext('scheduler:' || p_job));
  IF EXISTS (SELECT 1 FROM public.scheduler_runs WHERE job = p_job AND slot <> p_slot AND status = 'running' AND started_at > now() - p_timeout) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.scheduler_runs AS r (job, slot, status) VALUES (p_job, p_slot, 'running')
  ON CONFLICT (job, slot) DO UPDATE SET status = 'running', attempts = r.attempts + 1, started_at = now(), finished_at = NULL, exit_code = NULL, note = NULL
   WHERE r.attempts < p_max_attempts
     AND ((r.status = 'failed' AND r.finished_at < now() - p_backoff * r.attempts)
          OR (r.status = 'running' AND r.started_at < now() - p_timeout))
  RETURNING attempts INTO v;
  RETURN v;
END $$;

CREATE FUNCTION public.scheduler_finish(p_job text, p_slot text, p_ok boolean, p_exit_code integer, p_note text)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NOT app.is_trusted_server_role() THEN RAISE EXCEPTION 'the scheduler runs as app_worker' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.scheduler_runs AS r (job, slot, status, finished_at, exit_code, note)
  VALUES (p_job, p_slot, CASE WHEN p_ok THEN 'succeeded' ELSE 'failed' END, now(), p_exit_code, left(p_note, 300))
  ON CONFLICT (job, slot) DO UPDATE SET status = excluded.status, finished_at = now(), exit_code = excluded.exit_code, note = excluded.note;
END $$;

/** The run log is kept for p_keep (default two weeks); returns the rows removed. */
CREATE FUNCTION public.scheduler_purge(p_keep interval DEFAULT interval '14 days')
RETURNS integer LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE n integer;
BEGIN
  IF NOT app.is_trusted_server_role() THEN RAISE EXCEPTION 'the scheduler runs as app_worker' USING ERRCODE = '42501'; END IF;
  DELETE FROM public.scheduler_runs WHERE job <> '_worker' AND coalesce(finished_at, started_at) < now() - p_keep;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END $$;

/** For the uptime monitor: minutes since the worker's last beat (NULL = the worker never ran) and the jobs failing in 24 h. */
CREATE FUNCTION public.scheduler_heartbeat() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'minutes_since', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'failing', coalesce((SELECT jsonb_agg(DISTINCT job ORDER BY job) FROM public.scheduler_runs
                          WHERE status = 'failed' AND job <> '_worker' AND finished_at > now() - interval '24 hours'), '[]'::jsonb));
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.scheduler_heartbeat() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.scheduler_claim(text, text, integer, interval, interval), public.scheduler_finish(text, text, boolean, integer, text),
  public.scheduler_purge(interval), public.scheduler_heartbeat() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.scheduler_claim(text, text, integer, interval, interval), public.scheduler_finish(text, text, boolean, integer, text),
  public.scheduler_purge(interval) TO app_worker;
GRANT EXECUTE ON FUNCTION public.scheduler_heartbeat() TO app_runtime, app_worker, authenticated;

CREATE OR REPLACE FUNCTION public.ops_health(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_checks jsonb := '[]'::jsonb;
  v        numeric;  v2 numeric;  n1 numeric;  n2 numeric;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;

  SELECT count(*) INTO v FROM public.job_runs WHERE seller_id = v_seller AND status = 'failed' AND started_at > p_now - interval '24 hours' AND started_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'job_failures_24h', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 THEN 'critical' ELSE 'ok' END);

  SELECT extract(epoch FROM p_now - max(finished_at)) / 3600 INTO v FROM public.job_runs
   WHERE seller_id = v_seller AND job_type = 'analytics_snapshot' AND status = 'succeeded' AND finished_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'hours_since_nightly_analytics', 'value', round(v, 1), 'threshold', 30,
    'status', CASE WHEN v IS NULL OR v > 54 THEN 'critical' WHEN v > 30 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.campaign_logs WHERE seller_id = v_seller AND status = 'sending' AND next_attempt_at < p_now - interval '1 hour';
  v_checks := v_checks || jsonb_build_object('check', 'messages_stuck_sending', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 THEN 'critical' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.campaign_logs l JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
   WHERE l.seller_id = v_seller AND l.status = 'queued' AND c.status = 'running' AND coalesce(l.next_attempt_at, l.queued_at) < p_now - interval '2 hours';
  v_checks := v_checks || jsonb_build_object('check', 'queued_not_picked_up', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 AND coalesce(s.messaging_enabled, false) THEN 'warn' ELSE 'ok' END,
    'note', CASE WHEN v > 0 AND NOT coalesce(s.messaging_enabled, false) THEN 'sending is switched off for this seller' END);

  SELECT count(*) FILTER (WHERE failed_at > p_now - interval '24 hours' AND failed_at <= p_now),
         count(*) FILTER (WHERE (sent_at > p_now - interval '24 hours' AND sent_at <= p_now) OR (failed_at > p_now - interval '24 hours' AND failed_at <= p_now))
    INTO v, n1 FROM public.campaign_logs WHERE seller_id = v_seller;
  v_checks := v_checks || jsonb_build_object('check', 'send_failure_rate_24h', 'value', CASE WHEN n1 > 0 THEN round(v / n1, 4) END, 'sample', n1, 'threshold', 0.1,
    'status', CASE WHEN n1 < 20 THEN 'ok' WHEN v / n1 > 0.3 THEN 'critical' WHEN v / n1 > 0.1 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) FILTER (WHERE delivered_at IS NOT NULL)::numeric, count(*)::numeric INTO v, n1 FROM public.campaign_logs
   WHERE seller_id = v_seller AND sent_at > p_now - interval '7 days' AND sent_at <= p_now;
  SELECT count(*) FILTER (WHERE delivered_at IS NOT NULL)::numeric, count(*)::numeric INTO v2, n2 FROM public.campaign_logs
   WHERE seller_id = v_seller AND sent_at > p_now - interval '35 days' AND sent_at <= p_now - interval '7 days';
  v_checks := v_checks || jsonb_build_object('check', 'delivery_rate_drop', 'value', CASE WHEN n1 > 0 THEN round(v / n1, 4) END,
    'previous', CASE WHEN n2 > 0 THEN round(v2 / n2, 4) END, 'sample', n1, 'threshold', 0.2,
    'status', CASE WHEN n1 >= 30 AND n2 >= 30 AND v2 / n2 - v / n1 > 0.2 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.competitor_connectors WHERE seller_id = v_seller AND enabled AND circuit_open_until > p_now;
  v_checks := v_checks || jsonb_build_object('check', 'competitor_circuit_open', 'value', v, 'threshold', 0, 'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  SELECT count(DISTINCT r.model_key) INTO v FROM public.ml_runs r
   WHERE r.seller_id = v_seller AND r.run_type = 'score' AND r.drift_flag
     AND r.created_at = (SELECT max(x.created_at) FROM public.ml_runs x WHERE x.seller_id = v_seller AND x.model_key = r.model_key AND x.run_type = 'score' AND x.created_at <= p_now);
  v_checks := v_checks || jsonb_build_object('check', 'model_drift', 'value', v, 'threshold', 0, 'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.owner_notifications WHERE seller_id = v_seller AND status = 'failed' AND created_at > p_now - interval '24 hours' AND created_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'owner_notification_failed_24h', 'value', v, 'threshold', 0, 'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  -- 0068: the built-in scheduler (npm run worker) beats every minute; once it has run, a silent worker is critical
  SELECT extract(epoch FROM p_now - max(finished_at)) / 60 INTO v FROM public.scheduler_runs
   WHERE job = '_worker' AND finished_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'minutes_since_scheduler', 'value', round(v, 1), 'threshold', 15,
    'status', CASE WHEN v > 15 THEN 'critical' ELSE 'ok' END);
  SELECT count(*) INTO v FROM public.scheduler_runs
   WHERE status = 'failed' AND job <> '_worker' AND finished_at > p_now - interval '24 hours' AND finished_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'scheduled_job_failures_24h', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  RETURN jsonb_build_object('at', p_now,
    'status', CASE WHEN v_checks @> '[{"status": "critical"}]' THEN 'critical' WHEN v_checks @> '[{"status": "warn"}]' THEN 'warn' ELSE 'ok' END,
    'checks', v_checks);
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.ops_health(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_checks jsonb := '[]'::jsonb;
  v        numeric;  v2 numeric;  n1 numeric;  n2 numeric;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;

  SELECT count(*) INTO v FROM public.job_runs WHERE seller_id = v_seller AND status = 'failed' AND started_at > p_now - interval '24 hours' AND started_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'job_failures_24h', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 THEN 'critical' ELSE 'ok' END);

  SELECT extract(epoch FROM p_now - max(finished_at)) / 3600 INTO v FROM public.job_runs
   WHERE seller_id = v_seller AND job_type = 'analytics_snapshot' AND status = 'succeeded' AND finished_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'hours_since_nightly_analytics', 'value', round(v, 1), 'threshold', 30,
    'status', CASE WHEN v IS NULL OR v > 54 THEN 'critical' WHEN v > 30 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.campaign_logs WHERE seller_id = v_seller AND status = 'sending' AND next_attempt_at < p_now - interval '1 hour';
  v_checks := v_checks || jsonb_build_object('check', 'messages_stuck_sending', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 THEN 'critical' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.campaign_logs l JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
   WHERE l.seller_id = v_seller AND l.status = 'queued' AND c.status = 'running' AND coalesce(l.next_attempt_at, l.queued_at) < p_now - interval '2 hours';
  v_checks := v_checks || jsonb_build_object('check', 'queued_not_picked_up', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 AND coalesce(s.messaging_enabled, false) THEN 'warn' ELSE 'ok' END,
    'note', CASE WHEN v > 0 AND NOT coalesce(s.messaging_enabled, false) THEN 'sending is switched off for this seller' END);

  SELECT count(*) FILTER (WHERE failed_at > p_now - interval '24 hours' AND failed_at <= p_now),
         count(*) FILTER (WHERE (sent_at > p_now - interval '24 hours' AND sent_at <= p_now) OR (failed_at > p_now - interval '24 hours' AND failed_at <= p_now))
    INTO v, n1 FROM public.campaign_logs WHERE seller_id = v_seller;
  v_checks := v_checks || jsonb_build_object('check', 'send_failure_rate_24h', 'value', CASE WHEN n1 > 0 THEN round(v / n1, 4) END, 'sample', n1, 'threshold', 0.1,
    'status', CASE WHEN n1 < 20 THEN 'ok' WHEN v / n1 > 0.3 THEN 'critical' WHEN v / n1 > 0.1 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) FILTER (WHERE delivered_at IS NOT NULL)::numeric, count(*)::numeric INTO v, n1 FROM public.campaign_logs
   WHERE seller_id = v_seller AND sent_at > p_now - interval '7 days' AND sent_at <= p_now;
  SELECT count(*) FILTER (WHERE delivered_at IS NOT NULL)::numeric, count(*)::numeric INTO v2, n2 FROM public.campaign_logs
   WHERE seller_id = v_seller AND sent_at > p_now - interval '35 days' AND sent_at <= p_now - interval '7 days';
  v_checks := v_checks || jsonb_build_object('check', 'delivery_rate_drop', 'value', CASE WHEN n1 > 0 THEN round(v / n1, 4) END,
    'previous', CASE WHEN n2 > 0 THEN round(v2 / n2, 4) END, 'sample', n1, 'threshold', 0.2,
    'status', CASE WHEN n1 >= 30 AND n2 >= 30 AND v2 / n2 - v / n1 > 0.2 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.competitor_connectors WHERE seller_id = v_seller AND enabled AND circuit_open_until > p_now;
  v_checks := v_checks || jsonb_build_object('check', 'competitor_circuit_open', 'value', v, 'threshold', 0, 'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  SELECT count(DISTINCT r.model_key) INTO v FROM public.ml_runs r
   WHERE r.seller_id = v_seller AND r.run_type = 'score' AND r.drift_flag
     AND r.created_at = (SELECT max(x.created_at) FROM public.ml_runs x WHERE x.seller_id = v_seller AND x.model_key = r.model_key AND x.run_type = 'score' AND x.created_at <= p_now);
  v_checks := v_checks || jsonb_build_object('check', 'model_drift', 'value', v, 'threshold', 0, 'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  SELECT count(*) INTO v FROM public.owner_notifications WHERE seller_id = v_seller AND status = 'failed' AND created_at > p_now - interval '24 hours' AND created_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'owner_notification_failed_24h', 'value', v, 'threshold', 0, 'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  RETURN jsonb_build_object('at', p_now,
    'status', CASE WHEN v_checks @> '[{"status": "critical"}]' THEN 'critical' WHEN v_checks @> '[{"status": "warn"}]' THEN 'warn' ELSE 'ok' END,
    'checks', v_checks);
END
$function$;
DROP FUNCTION IF EXISTS public.scheduler_heartbeat();
DROP FUNCTION IF EXISTS public.scheduler_purge(interval);
DROP FUNCTION IF EXISTS public.scheduler_finish(text, text, boolean, integer, text);
DROP FUNCTION IF EXISTS public.scheduler_claim(text, text, integer, interval, interval);
DROP TABLE IF EXISTS public.scheduler_runs;
