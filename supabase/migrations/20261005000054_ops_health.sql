-- =============================================================================
-- 20261005000054_ops_health
-- Production monitoring (PDF §10 operational KPIs): ops_health(now) checks one
-- seller's pipeline and returns each check with ok / warn / critical, its value
-- and threshold (evidence, GR-09). The worker job scripts/jobs/health-check.mjs
-- reports them, can post them to an ops webhook and exits non-zero on any
-- critical one. Counts and times only - no customer data.
-- Checks: failed jobs (24 h); hours since the nightly analytics; messages stuck
-- in 'sending'; queued messages the outbox has not picked up; send failure
-- rate (24 h); delivery rate drop (7 d vs the 28 d before); open competitor
-- circuit breakers; model drift; failed owner notifications (24 h).
-- Every window ends at p_now, so a check run for a past moment ignores later rows.
-- Reversible.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION public.ops_health(p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.ops_health(timestamptz) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.ops_health(timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.ops_health(timestamptz) TO app_worker, authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.ops_health(timestamptz);
