-- =============================================================================
-- 20261005000046_send_time_optimization
-- Send-time optimization: when messaging_settings.send_time_optimization is on,
-- dispatch_campaign_at schedules each queued message for the customer's
-- preferred hour (campaign_logs.next_attempt_at; the outbox already waits for
-- it). app.preferred_send_at: the most common local hour of the customer's
-- valid completed purchases of the last 365 days (at least 3 purchases; ties ->
-- the earlier hour), never inside the quiet hours, at most 24 hours ahead;
-- otherwise NULL = send now. Treatment and control are untouched (intent to
-- treat), so measurement stays honest; a message may go out up to 24 hours
-- after the campaign starts. Off by default.
-- Down restores dispatch_campaign_at exactly and drops the rest.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.messaging_settings ADD COLUMN send_time_optimization boolean NOT NULL DEFAULT false;

/** The next time at the customer's usual purchase hour (local), or NULL to send now. */
CREATE FUNCTION app.preferred_send_at(p_seller uuid, p_customer uuid, p_now timestamptz)
RETURNS timestamptz
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH s AS (
    SELECT m.timezone AS tz, m.quiet_hours_start AS qs, m.quiet_hours_end AS qe FROM public.messaging_settings m WHERE m.seller_id = p_seller
  ), h AS (
    SELECT extract(hour FROM i.purchased_at AT TIME ZONE s.tz)::integer AS hr, count(*) AS n
    FROM public.v_valid_invoices i CROSS JOIN s
    WHERE i.seller_id = p_seller AND i.customer_id = p_customer AND i.status = 'completed'
      AND i.purchased_at < p_now AND i.purchased_at >= p_now - interval '365 days'
    GROUP BY 1
  ), best AS (
    SELECT hr FROM h WHERE (SELECT sum(n) FROM h) >= 3 ORDER BY n DESC, hr LIMIT 1
  ), cand AS (
    SELECT s.*, best.hr, (p_now AT TIME ZONE s.tz) AS loc FROM s CROSS JOIN best
  ), at AS (
    SELECT cand.*, CASE WHEN date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer) >= loc
                        THEN date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer)
                        ELSE date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer + 24) END AS t
    FROM cand
  )
  SELECT CASE
           WHEN (CASE WHEN qs > qe THEN t::time >= qs OR t::time < qe ELSE t::time >= qs AND t::time < qe END) THEN NULL
           WHEN t <= loc THEN NULL
           ELSE t AT TIME ZONE tz END
  FROM at
$$;
REVOKE ALL ON FUNCTION app.preferred_send_at(uuid, uuid, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.preferred_send_at(uuid, uuid, timestamptz) TO app_definer;

CREATE OR REPLACE FUNCTION app.dispatch_campaign_at(p_campaign_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_new    integer;
  v_credited integer := 0;
  wc       record;   -- not 't': the queue query above aliases targets as t
  v_regate jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status IN ('completed', 'measured') THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'campaign_finished', 'status', c.status);
  END IF;
  IF c.status NOT IN ('approved', 'running') THEN
    RAISE EXCEPTION 'campaign cannot be dispatched in status % (needs approval first)', c.status USING ERRCODE = '55000';
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'kill_switch');
  END IF;

  v_local := p_now AT TIME ZONE s.timezone;

  -- Re-gate (migration 0044): an incentive approved earlier is estimated again with today's data before the
  -- first send. If the expected incremental net profit is no longer positive, nothing is sent (GR-06); the
  -- campaign stays approved and is checked again on every run, so it goes out if the evidence improves.
  IF c.status = 'approved' AND c.incentive_type IN ('discount', 'wallet_credit') THEN
    v_regate := app.incentive_estimate(v_seller, c.id, v_local::date);
    UPDATE public.campaigns SET risk = coalesce(risk, '{}'::jsonb) || jsonb_build_object('regate', v_regate),
           decision_note = CASE WHEN coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0
                                THEN 'regate_non_incremental_profit' ELSE decision_note END
     WHERE id = c.id;
    IF coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0 THEN
      RETURN jsonb_build_object('dispatched', false, 'reason', 'regate_non_incremental_profit', 'estimate', v_regate);
    END IF;
  END IF;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'quiet_hours', 'local_time', v_local);
  END IF;

  WITH targets AS (
    SELECT a.customer_id,
           CASE
             WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'consent_withdrawn'
             -- a global holdout started after the audience snapshot (0043/0044)
             WHEN app.in_global_holdout(v_seller, a.customer_id) THEN 'global_holdout'
             WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
             WHEN (SELECT count(*) FROM public.campaign_logs l
                    WHERE l.seller_id = v_seller AND l.customer_id = a.customer_id
                      AND l.status NOT IN ('suppressed', 'failed')
                      AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap
               THEN 'daily_cap'
           END AS suppress
    FROM public.campaign_assignments a
    JOIN public.customers cu ON cu.seller_id = a.seller_id AND cu.id = a.customer_id
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment'
  )
  INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, suppression_reason, queued_at, idempotency_key, next_attempt_at)
  SELECT v_seller, c.id, t.customer_id,
         CASE WHEN t.suppress IS NULL THEN 'queued' ELSE 'suppressed' END,
         t.suppress, p_now,
         'campaign:' || c.id || ':' || t.customer_id || ':initial',
         -- send-time optimization (0046): the outbox sends a queued message from next_attempt_at on
         CASE WHEN t.suppress IS NULL AND s.send_time_optimization
              THEN app.preferred_send_at(v_seller, t.customer_id, p_now) END
  FROM targets t
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS v_new = ROW_COUNT;

  -- wallet credit (migration 0024): only the treatment group, only customers whose message
  -- was queued, once per (campaign, customer); the credit lasts incentive_valid_days
  IF c.incentive_type = 'wallet_credit' THEN
    FOR wc IN SELECT l.customer_id FROM public.campaign_logs l
              WHERE l.seller_id = v_seller AND l.campaign_id = c.id AND l.status <> 'suppressed'
                AND NOT EXISTS (SELECT 1 FROM public.wallet_transactions w
                                 WHERE w.seller_id = v_seller AND w.idempotency_key = 'campaign:' || c.id || ':' || l.customer_id) LOOP
      PERFORM app.wallet_credit_at(v_seller, wc.customer_id, c.incentive_wallet_amount, 'کمپین: ' || c.name, 'campaign', c.id,
                                   p_now + make_interval(days => c.incentive_valid_days),
                                   'campaign:' || c.id || ':' || wc.customer_id, p_now);
      v_credited := v_credited + 1;
    END LOOP;
  END IF;

  IF c.status = 'approved' THEN
    UPDATE public.campaigns SET status = 'running', starts_at = coalesce(starts_at, p_now) WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('dispatched', true, 'new_logs', v_new, 'wallet_credited', v_credited) || (
    SELECT jsonb_build_object(
             'queued', count(*) FILTER (WHERE status = 'queued'),
             'scheduled_for_preferred_hour', count(*) FILTER (WHERE status = 'queued' AND next_attempt_at > p_now),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.dispatch_campaign_at(p_campaign_id uuid, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_new    integer;
  v_credited integer := 0;
  wc       record;   -- not 't': the queue query above aliases targets as t
  v_regate jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status IN ('completed', 'measured') THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'campaign_finished', 'status', c.status);
  END IF;
  IF c.status NOT IN ('approved', 'running') THEN
    RAISE EXCEPTION 'campaign cannot be dispatched in status % (needs approval first)', c.status USING ERRCODE = '55000';
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'kill_switch');
  END IF;

  v_local := p_now AT TIME ZONE s.timezone;

  -- Re-gate (migration 0044): an incentive approved earlier is estimated again with today's data before the
  -- first send. If the expected incremental net profit is no longer positive, nothing is sent (GR-06); the
  -- campaign stays approved and is checked again on every run, so it goes out if the evidence improves.
  IF c.status = 'approved' AND c.incentive_type IN ('discount', 'wallet_credit') THEN
    v_regate := app.incentive_estimate(v_seller, c.id, v_local::date);
    UPDATE public.campaigns SET risk = coalesce(risk, '{}'::jsonb) || jsonb_build_object('regate', v_regate),
           decision_note = CASE WHEN coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0
                                THEN 'regate_non_incremental_profit' ELSE decision_note END
     WHERE id = c.id;
    IF coalesce((v_regate ->> 'expected_delta_net_profit')::numeric, 0) <= 0 THEN
      RETURN jsonb_build_object('dispatched', false, 'reason', 'regate_non_incremental_profit', 'estimate', v_regate);
    END IF;
  END IF;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN jsonb_build_object('dispatched', false, 'reason', 'quiet_hours', 'local_time', v_local);
  END IF;

  WITH targets AS (
    SELECT a.customer_id,
           CASE
             WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'consent_withdrawn'
             -- a global holdout started after the audience snapshot (0043/0044)
             WHEN app.in_global_holdout(v_seller, a.customer_id) THEN 'global_holdout'
             WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
             WHEN (SELECT count(*) FROM public.campaign_logs l
                    WHERE l.seller_id = v_seller AND l.customer_id = a.customer_id
                      AND l.status NOT IN ('suppressed', 'failed')
                      AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap
               THEN 'daily_cap'
           END AS suppress
    FROM public.campaign_assignments a
    JOIN public.customers cu ON cu.seller_id = a.seller_id AND cu.id = a.customer_id
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment'
  )
  INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, suppression_reason, queued_at, idempotency_key)
  SELECT v_seller, c.id, t.customer_id,
         CASE WHEN t.suppress IS NULL THEN 'queued' ELSE 'suppressed' END,
         t.suppress, p_now,
         'campaign:' || c.id || ':' || t.customer_id || ':initial'
  FROM targets t
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS v_new = ROW_COUNT;

  -- wallet credit (migration 0024): only the treatment group, only customers whose message
  -- was queued, once per (campaign, customer); the credit lasts incentive_valid_days
  IF c.incentive_type = 'wallet_credit' THEN
    FOR wc IN SELECT l.customer_id FROM public.campaign_logs l
              WHERE l.seller_id = v_seller AND l.campaign_id = c.id AND l.status <> 'suppressed'
                AND NOT EXISTS (SELECT 1 FROM public.wallet_transactions w
                                 WHERE w.seller_id = v_seller AND w.idempotency_key = 'campaign:' || c.id || ':' || l.customer_id) LOOP
      PERFORM app.wallet_credit_at(v_seller, wc.customer_id, c.incentive_wallet_amount, 'کمپین: ' || c.name, 'campaign', c.id,
                                   p_now + make_interval(days => c.incentive_valid_days),
                                   'campaign:' || c.id || ':' || wc.customer_id, p_now);
      v_credited := v_credited + 1;
    END LOOP;
  END IF;

  IF c.status = 'approved' THEN
    UPDATE public.campaigns SET status = 'running', starts_at = coalesce(starts_at, p_now) WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('dispatched', true, 'new_logs', v_new, 'wallet_credited', v_credited) || (
    SELECT jsonb_build_object(
             'queued', count(*) FILTER (WHERE status = 'queued'),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;

DROP FUNCTION IF EXISTS app.preferred_send_at(uuid, uuid, timestamptz);
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS send_time_optimization;
