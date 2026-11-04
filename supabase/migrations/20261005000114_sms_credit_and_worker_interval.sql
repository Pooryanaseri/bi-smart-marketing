-- =============================================================================
-- 20261005000114_sms_credit_and_worker_interval
-- Two things an owner should never need support for: knowing that the SMS
-- panel is about to run dry (while a warning can still be sent), and a worker
-- started by an outside timer every few minutes (managed hosting) not looking
-- like a stopped worker.
-- - public.sms_credit_checks: the SMS panel's credit as read by the hourly
--   health check (platform data: one panel for the whole platform; server
--   roles only, like scheduler_runs). Kept 60 days.
-- - public.record_sms_credit(provider, credit_toman, error): worker only.
-- - app.sms_credit_state(now): the last reading, the daily spend (the credit's
--   drops between readings in the last 7 days; a top-up is not spend) and the
--   days it lasts; level: critical under 3 days or no credit, warn under 10
--   days or when the credit could not be read, ok otherwise; without enough
--   history to know the spend, warn under 20,000 toman.
-- - ops_health: + check 'sms_credit' (for stores that send messages or the
--   owner's SMS), so the owner's alert (0071) and the ops webhook fire early.
-- - The worker records its interval in its heartbeat ('tick:N' minutes);
--   app.worker_stale_after() = max(15, 3·N + 5) minutes is when a silent
--   worker counts as stopped (ops_health, system_status, scheduler_heartbeat).
-- - system_status: + sms_credit and worker_stale_after for the owner's page.
-- Down: the previous functions; the checks table and helpers dropped.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA app TO app_definer;

CREATE TABLE public.sms_credit_checks (
  id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  provider     text NOT NULL CHECK (provider ~ '^[a-z][a-z0-9_-]{1,30}$'),
  credit_toman numeric CHECK (credit_toman IS NULL OR credit_toman >= 0),
  error        text CHECK (char_length(error) <= 300),
  checked_at   timestamptz NOT NULL DEFAULT now(),
  CHECK ((credit_toman IS NULL) <> (error IS NULL))
);
COMMENT ON TABLE public.sms_credit_checks IS 'the platform SMS panel credit, read hourly by the health check (0114); server roles only';
CREATE INDEX idx_sms_credit_checks_at ON public.sms_credit_checks (checked_at);
ALTER TABLE public.sms_credit_checks ENABLE ROW LEVEL SECURITY;
-- the worker writes, functions running as app_definer read; nobody else (no seller data in it)
CREATE POLICY sms_credit_checks_server ON public.sms_credit_checks FOR ALL
  USING (app.is_trusted_server_role() OR current_user = 'app_definer')
  WITH CHECK (app.is_trusted_server_role());
REVOKE ALL ON public.sms_credit_checks FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.sms_credit_checks TO app_worker;
GRANT SELECT ON public.sms_credit_checks TO app_definer;

CREATE OR REPLACE FUNCTION public.record_sms_credit(p_provider text, p_credit_toman numeric, p_error text DEFAULT NULL)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_trusted_server_role() THEN RAISE EXCEPTION 'the SMS credit is recorded by the worker' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.sms_credit_checks (provider, credit_toman, error)
  VALUES (p_provider, CASE WHEN p_error IS NULL THEN greatest(p_credit_toman, 0) END, left(p_error, 300));
  DELETE FROM public.sms_credit_checks WHERE checked_at < now() - interval '60 days';
END
$function$;
REVOKE ALL ON FUNCTION public.record_sms_credit(text, numeric, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_sms_credit(text, numeric, text) TO app_worker;

CREATE OR REPLACE FUNCTION app.sms_credit_state(p_now timestamptz DEFAULT now())
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH last AS (
    SELECT * FROM public.sms_credit_checks c WHERE c.checked_at <= p_now ORDER BY c.checked_at DESC LIMIT 1
  ), lastok AS (
    SELECT * FROM public.sms_credit_checks c WHERE c.checked_at <= p_now AND c.error IS NULL ORDER BY c.checked_at DESC LIMIT 1
  ), seq AS (
    -- consecutive readings of the last 7 days: a drop is spend, a rise is a top-up (not counted)
    SELECT c.checked_at, c.credit_toman - lag(c.credit_toman) OVER (ORDER BY c.checked_at) AS change
    FROM public.sms_credit_checks c
    WHERE c.error IS NULL AND c.checked_at <= p_now AND c.checked_at > p_now - interval '7 days'
  ), spend AS (
    SELECT sum(greatest(-s.change, 0)) AS spent,
           extract(epoch FROM max(s.checked_at) - min(s.checked_at)) / 86400 AS days
    FROM seq s
  ), calc AS (
    SELECT l.provider, l.error, l.checked_at, o.credit_toman AS credit,
           CASE WHEN sp.days >= 1 THEN sp.spent / sp.days END AS daily
    FROM (SELECT 1) one LEFT JOIN last l ON true LEFT JOIN lastok o ON true CROSS JOIN spend sp
  )
  SELECT jsonb_build_object(
    'provider', c.provider, 'checked_at', c.checked_at, 'error', c.error,
    'credit_toman', round(c.credit, 0), 'daily_spend_toman', round(c.daily, 0),
    'days_left', CASE WHEN c.daily > 0 THEN round(c.credit / c.daily, 1) END,
    'level', CASE WHEN c.checked_at IS NULL THEN 'unknown'
                  WHEN c.error IS NOT NULL THEN 'warn'
                  WHEN c.credit <= 0 THEN 'critical'
                  WHEN c.daily > 0 AND c.credit / c.daily < 3 THEN 'critical'
                  WHEN c.daily > 0 AND c.credit / c.daily < 10 THEN 'warn'
                  WHEN coalesce(c.daily, 0) = 0 AND c.credit < 20000 THEN 'warn'
                  ELSE 'ok' END,
    'rule', 'critical: under 3 days of the last 7 days'' spend, or no credit; warn: under 10 days, unreadable, or under 20,000 toman without a known spend')
  FROM calc c
$function$;
ALTER FUNCTION app.sms_credit_state(timestamptz) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.sms_credit_state(timestamptz) FROM PUBLIC;

-- minutes of silence after which the worker counts as stopped: 15, or 3 of its own intervals (+5) when it is started
-- by an outside timer every few minutes (its heartbeat note says 'tick:N')
CREATE OR REPLACE FUNCTION app.worker_stale_after()
 RETURNS integer
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- (least() ignores a NULL: without a note the interval must stay unknown, not become the cap)
  SELECT greatest(15, coalesce((SELECT 3 * least(t.n, 120) + 5
                                FROM (SELECT substring(r.note FROM '^tick:(\d{1,3})$')::integer AS n
                                      FROM public.scheduler_runs r WHERE r.job = '_worker' AND r.slot = 'heartbeat') t
                                WHERE t.n IS NOT NULL), 0))
$function$;
ALTER FUNCTION app.worker_stale_after() OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.worker_stale_after() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.worker_stale_after() TO app_worker;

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
  -- 0114: a worker started by an outside timer every N minutes is stopped only after 3 of its intervals
  v_checks := v_checks || jsonb_build_object('check', 'minutes_since_scheduler', 'value', round(v, 1), 'threshold', app.worker_stale_after(),
    'status', CASE WHEN v > app.worker_stale_after() THEN 'critical' ELSE 'ok' END);
  SELECT count(*) INTO v FROM public.scheduler_runs
   WHERE status = 'failed' AND job <> '_worker' AND finished_at > p_now - interval '24 hours' AND finished_at <= p_now;
  v_checks := v_checks || jsonb_build_object('check', 'scheduled_job_failures_24h', 'value', v, 'threshold', 0,
    'status', CASE WHEN v > 0 THEN 'warn' ELSE 'ok' END);

  -- 0114: the platform SMS panel's credit, for a store that sends messages or the owner's SMS
  v_checks := v_checks || (SELECT jsonb_build_object('check', 'sms_credit', 'value', c -> 'days_left', 'credit_toman', c -> 'credit_toman', 'threshold', 10,
      'status', CASE WHEN NOT (coalesce(s.messaging_enabled, false) OR coalesce(s.owner_notify_enabled, false)) THEN 'ok'
                     WHEN c ->> 'level' IN ('warn', 'critical') THEN c ->> 'level' ELSE 'ok' END)
    FROM app.sms_credit_state(p_now) c);

  RETURN jsonb_build_object('at', p_now,
    'status', CASE WHEN v_checks @> '[{"status": "critical"}]' THEN 'critical' WHEN v_checks @> '[{"status": "warn"}]' THEN 'warn' ELSE 'ok' END,
    'checks', v_checks);
END
$function$;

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

CREATE OR REPLACE FUNCTION public.scheduler_heartbeat()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'stale_after', app.worker_stale_after(),
    'minutes_since', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'failing', coalesce((SELECT jsonb_agg(DISTINCT job ORDER BY job) FROM public.scheduler_runs
                          WHERE status = 'failed' AND job <> '_worker' AND finished_at > now() - interval '24 hours'), '[]'::jsonb));
$function$;

REVOKE CREATE ON SCHEMA app FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.scheduler_heartbeat()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'minutes_since', (SELECT round((extract(epoch FROM now() - max(finished_at)) / 60)::numeric, 1) FROM public.scheduler_runs WHERE job = '_worker'),
    'failing', coalesce((SELECT jsonb_agg(DISTINCT job ORDER BY job) FROM public.scheduler_runs
                          WHERE status = 'failed' AND job <> '_worker' AND finished_at > now() - interval '24 hours'), '[]'::jsonb));
$function$;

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

DROP FUNCTION IF EXISTS app.worker_stale_after();
DROP FUNCTION IF EXISTS app.sms_credit_state(timestamptz);
DROP FUNCTION IF EXISTS public.record_sms_credit(text, numeric, text);
DROP TABLE IF EXISTS public.sms_credit_checks;
