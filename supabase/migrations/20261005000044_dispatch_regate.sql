-- =============================================================================
-- 20261005000044_dispatch_regate
-- Re-gate at dispatch: a discount or wallet-credit campaign approved days ago
-- may no longer be profitable with today's data (e.g. the next-purchase model
-- raised the organic purchase probability). Before the FIRST send,
-- dispatch_campaign_at re-estimates the GR-06 expected incremental net profit
-- with app.incentive_estimate (the submit formula, copied verbatim) at the
-- dispatch date. If it is not positive, nothing is sent and the evidence is
-- stored in risk.regate (decision_note regate_non_incremental_profit); the
-- campaign stays approved and is re-checked on each run. Running campaigns are
-- not re-gated (their customers were already told).
-- Also: customers in a global holdout started after the audience snapshot are
-- suppressed at dispatch (reason global_holdout).
-- Down restores dispatch_campaign_at exactly and drops the estimate function.
-- =============================================================================

-- +migrate Up

/**
 * GR-06 estimate of an incentive campaign at a date: the same formula and evidence as submit_campaign_at
 * (statements copied verbatim from it), over the campaign's treatment group. Used to re-check at dispatch.
 */
CREATE FUNCTION app.incentive_estimate(p_seller uuid, p_campaign_id uuid, p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = ''
AS $fn$
DECLARE
  v_seller uuid := p_seller;
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_t      integer;
  v_cost   numeric;
  v_d      numeric;  v_u numeric;
  v_upl    jsonb;
  v_est    jsonb;
  v_delta  numeric;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = p_seller;
  IF NOT FOUND OR c.incentive_type NOT IN ('discount', 'wallet_credit') THEN RETURN NULL; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN
    s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0; s.unproven_uplift_cap_pp := 10;
  END IF;
  SELECT count(*) INTO v_t FROM public.campaign_assignments
   WHERE seller_id = p_seller AND campaign_id = c.id AND group_name = 'treatment';
  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
  ELSE
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'wallet_credit', c.incentive_wallet_amount,
             'valid_days', c.incentive_valid_days,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_credit_spent', round(sum(p1 * c.incentive_wallet_amount), 0),
             'expected_profit_with_offer', round(sum(p1 * aov * margin), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·m − p1·credit − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * margin) - sum(p1 * c.incentive_wallet_amount) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
  END IF;
  RETURN v_est || jsonb_build_object('expected_delta_net_profit', v_delta, 'as_of', p_as_of);
END
$fn$;
REVOKE ALL ON FUNCTION app.incentive_estimate(uuid, uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.incentive_estimate(uuid, uuid, date) TO app_definer;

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

DROP FUNCTION IF EXISTS app.incentive_estimate(uuid, uuid, date);
