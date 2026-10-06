-- =============================================================================
-- 20261005000022_channel_consent
-- Phase 2c of the project prompt: separate consent per channel (PDF §3
-- Customers.consent_for_sms / consent_for_email, PDF §19).
--
-- customers.consent_sms / consent_email are the source of truth. The old
-- marketing_consent stays as "consent on any channel" and is kept in sync by
-- a trigger, so older writers keep working safely:
--   * a channel change            -> marketing_consent = sms OR email
--   * marketing_consent := false  -> both channels off (erasure, general opt-out)
--   * marketing_consent := true   -> both channels on (only the owner-evidence
--                                    path can re-grant; an import never can)
-- Every send path checks the campaign's own channel (app.channel_consent):
-- audience build, dispatch, and the outbox re-check before sending. Smart
-- suggestions are SMS, so they need SMS consent.
-- The opt-out link withdraws consent for the channel the message came on and
-- suppresses that channel's queued messages; the other channel is untouched.
-- public.set_channel_consent(customer, channel, granted, evidence): any member
-- can withdraw; granting needs the owner and a written evidence reference.
-- Hardening: re-granting is only accepted from the definer function, not from
-- a session that merely sets app.consent_source.
-- consent_events records both channels.
-- Down: refused when a customer or consent event has different consent per
-- channel (that information would be lost), unless --allow-data-loss; with
-- it, such customers are narrowed to no consent before the columns go
-- (never widened to every channel).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.customers
  ADD COLUMN consent_sms   boolean NOT NULL DEFAULT false,
  ADD COLUMN consent_email boolean NOT NULL DEFAULT false;

-- backfill: general consent meant every channel; updated_at stays as it was
ALTER TABLE public.customers DISABLE TRIGGER customers_touch_updated_at;
UPDATE public.customers SET consent_sms = true, consent_email = true WHERE marketing_consent;
ALTER TABLE public.customers ENABLE TRIGGER customers_touch_updated_at;

ALTER TABLE public.consent_events ADD COLUMN consent_sms boolean, ADD COLUMN consent_email boolean;
UPDATE public.consent_events SET consent_sms = marketing_consent, consent_email = marketing_consent;
ALTER TABLE public.consent_events ALTER COLUMN consent_sms SET NOT NULL, ALTER COLUMN consent_email SET NOT NULL;

GRANT SELECT, INSERT, UPDATE (consent_sms, consent_email) ON public.customers TO authenticated, app_definer;

CREATE FUNCTION app.channel_consent(p_sms boolean, p_email boolean, p_channel text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_channel WHEN 'sms' THEN coalesce(p_sms, false)
                        WHEN 'email' THEN coalesce(p_email, false)
                        ELSE false END          -- a channel without its own consent is never contactable
$$;
REVOKE ALL ON FUNCTION app.channel_consent(boolean, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.channel_consent(boolean, boolean, text) TO app_definer;

CREATE FUNCTION app.sync_channel_consent() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.consent_sms OR NEW.consent_email THEN
      NEW.marketing_consent := true;
    ELSIF NEW.marketing_consent THEN            -- older writers: general consent = every channel
      NEW.consent_sms := true;  NEW.consent_email := true;
    END IF;
  ELSIF NEW.consent_sms IS DISTINCT FROM OLD.consent_sms OR NEW.consent_email IS DISTINCT FROM OLD.consent_email THEN
    NEW.marketing_consent := NEW.consent_sms OR NEW.consent_email;
  ELSIF NEW.marketing_consent IS DISTINCT FROM OLD.marketing_consent THEN
    NEW.consent_sms := NEW.marketing_consent;  NEW.consent_email := NEW.marketing_consent;
  END IF;
  RETURN NEW;
END
$$;
-- name sorts before customers_guard_*: the guard sees the synced values
CREATE TRIGGER customers_consent_sync BEFORE INSERT OR UPDATE OF marketing_consent, consent_sms, consent_email
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.sync_channel_consent();

DROP TRIGGER customers_guard_consent ON public.customers;
CREATE TRIGGER customers_guard_consent BEFORE UPDATE OF marketing_consent, consent_sms, consent_email, archived_for_marketing
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.guard_customer_consent();
DROP TRIGGER customers_log_consent ON public.customers;
CREATE TRIGGER customers_log_consent AFTER INSERT OR UPDATE OF marketing_consent, consent_sms, consent_email, archived_for_marketing
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.log_consent_event();

CREATE OR REPLACE FUNCTION app.guard_customer_consent()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF OLD.archived_for_marketing AND NOT NEW.archived_for_marketing THEN
    RAISE EXCEPTION 'archived_for_marketing is one-way' USING ERRCODE = '42501';
  END IF;
  IF ((NOT OLD.marketing_consent AND NEW.marketing_consent)
      OR (NOT OLD.consent_sms AND NEW.consent_sms)
      OR (NOT OLD.consent_email AND NEW.consent_email))
     -- only the owner-evidence definer function may re-grant; a session setting the GUC is not enough
     AND NOT (coalesce(current_setting('app.consent_source', true), '') = 'owner_evidence' AND current_user = 'app_definer') THEN
    RAISE EXCEPTION 'consent can only be re-granted with evidence via record_consent_opt_in()'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION app.log_consent_event()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_source text := nullif(current_setting('app.consent_source', true), '');
BEGIN
  IF TG_OP = 'UPDATE'
     AND NEW.marketing_consent IS NOT DISTINCT FROM OLD.marketing_consent
     AND NEW.consent_sms IS NOT DISTINCT FROM OLD.consent_sms
     AND NEW.consent_email IS NOT DISTINCT FROM OLD.consent_email
     AND NEW.archived_for_marketing IS NOT DISTINCT FROM OLD.archived_for_marketing THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.consent_events (seller_id, customer_id, marketing_consent, consent_sms, consent_email, archived, source, evidence, actor)
  VALUES (NEW.seller_id, NEW.id, NEW.marketing_consent, NEW.consent_sms, NEW.consent_email, NEW.archived_for_marketing,
          coalesce(v_source, CASE WHEN TG_OP = 'INSERT' THEN 'import' WHEN app.current_user_id() IS NULL THEN 'system' ELSE 'staff' END),
          nullif(current_setting('app.consent_evidence', true), ''),
          app.current_user_id());
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION public.opt_out_by_log(p_log_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  l          public.campaign_logs%ROWTYPE;
  v_seller   text;
  v_pending  integer;
  v_channel  text;
BEGIN
  SELECT * INTO l FROM public.campaign_logs WHERE id = p_log_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002';
  END IF;

  -- the link withdraws consent for the channel the message came on (an SMS link: SMS only)
  SELECT channel INTO v_channel FROM public.campaigns WHERE seller_id = l.seller_id AND id = l.campaign_id;

  PERFORM set_config('app.consent_source', 'opt_out_link', true);
  PERFORM set_config('app.consent_evidence', 'unsubscribe link of message ' || l.id, true);
  UPDATE public.customers
     SET consent_sms   = CASE WHEN v_channel = 'email' THEN consent_sms ELSE false END,
         consent_email = CASE WHEN v_channel = 'sms' THEN consent_email ELSE false END
   WHERE seller_id = l.seller_id AND id = l.customer_id;

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = l.seller_id AND customer_id = l.customer_id AND status IN ('queued', 'sending')
     AND campaign_id IN (SELECT id FROM public.campaigns WHERE seller_id = l.seller_id
                          AND (channel = v_channel OR v_channel NOT IN ('sms', 'email')));
  GET DIAGNOSTICS v_pending = ROW_COUNT;

  SELECT name INTO v_seller FROM public.sellers WHERE id = l.seller_id;
  RETURN jsonb_build_object('seller', v_seller, 'pending_suppressed', v_pending, 'channel', v_channel);
END
$function$;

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

  IF c.status = 'approved' THEN
    UPDATE public.campaigns SET status = 'running', starts_at = coalesce(starts_at, p_now) WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('dispatched', true, 'new_logs', v_new) || (
    SELECT jsonb_build_object(
             'queued', count(*) FILTER (WHERE status = 'queued'),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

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
$function$;

CREATE OR REPLACE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_upl      jsonb;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
  v_claims   text[];
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'draft' THEN
    RETURN jsonb_build_object('accepted', false, 'reason', 'not_draft', 'status', c.status);
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.daily_message_cap := 3; s.cost_per_message_sms := 100; s.cost_per_message_email := 20;
    s.cost_per_message_push := 0; s.high_risk_threshold := 70; s.max_discount_pct := 30;
    s.large_discount_pct := 15; s.bulk_audience_threshold := 100; s.min_group_size := 10;
    s.unproven_uplift_cap_pp := 10;
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
  v_claims := app.message_claims(c.message);
  IF v_reason IS NULL AND c.incentive_discount_pct > s.max_discount_pct THEN
    v_reason := 'discount_above_max';
  END IF;
  IF v_reason IS NOT NULL THEN
    UPDATE public.campaigns SET decision_note = v_reason WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', v_reason);
  END IF;

  -- Audience snapshot (rebuilt on every submit while in draft; groups are a pure
  -- function of campaign and customer, so they never change between rebuilds).
  DELETE FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN LATERAL (
    SELECT CASE
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- frequency protection across campaigns (exclusion_rules.recently_messaged_days)
      WHEN (c.exclusion_rules ->> 'recently_messaged_days') IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.campaign_logs l
         WHERE l.seller_id = v_seller AND l.customer_id = r.customer_id AND l.campaign_id <> c.id
           AND l.status NOT IN ('suppressed', 'failed')
           AND l.queued_at > app.day_start(p_as_of) - make_interval(days => (c.exclusion_rules ->> 'recently_messaged_days')::integer))
        THEN 'recently_messaged'
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    -- inclusion (PDF §13): segments (empty = any), explicit customers, recency range, minimum orders, cities
    AND (jsonb_array_length(c.audience -> 'segments') = 0
         OR r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments')))
    AND (c.inclusion_rules -> 'customer_ids' IS NULL
         OR r.customer_id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids')))
    AND (c.inclusion_rules ->> 'min_recency_days' IS NULL OR r.recency_days >= (c.inclusion_rules ->> 'min_recency_days')::integer)
    AND (c.inclusion_rules ->> 'max_recency_days' IS NULL OR r.recency_days <= (c.inclusion_rules ->> 'max_recency_days')::integer)
    AND (c.inclusion_rules ->> 'min_orders' IS NULL OR r.lifetime_orders >= (c.inclusion_rules ->> 'min_orders')::integer)
    AND (c.inclusion_rules -> 'cities' IS NULL OR cu.city IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'cities')))
    -- exclusion: segments and explicit customers
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))))
    AND NOT (r.customer_id::text IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'customer_ids', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- Budget: the expected message cost must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost > c.budget THEN
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget);
  END IF;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- The uplift is not taken on trust (review M-04): app.discount_uplift_evidence
  -- returns the uplift this seller's own measured discount campaigns support
  -- (lower 95% bound), or, with no history, the asserted value capped by
  -- unproven_uplift_cap_pp. The asserted value can only lower it.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT least(1, c.attribution_window_days / nullif(r.ipi_days, 0)) AS p0,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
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
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- Risk (kit formula) + hard triggers (CLAUDE.md GR-07)
  v_risk := round(
      0.35 * least(c.incentive_discount_pct / nullif(s.max_discount_pct, 0), 1) * 100
    + 0.35 * least(v_t::numeric / s.bulk_audience_threshold, 1) * 100
    + 0.30 * CASE WHEN c.is_sensitive THEN 100 ELSE 0 END, 1);
  IF v_risk >= s.high_risk_threshold THEN v_triggers := array_append(v_triggers, 'risk_score'); END IF;
  IF c.incentive_type <> 'none' THEN v_triggers := array_append(v_triggers, 'incentive'); END IF;
  IF v_upl ->> 'source' = 'asserted_unproven' THEN v_triggers := array_append(v_triggers, 'unproven_uplift'); END IF;
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
  -- A deadline backed by a real calendar event still needs a human to confirm it (GR-05/GR-07).
  IF 'deadline' = ANY (v_claims) THEN v_triggers := array_append(v_triggers, 'deadline_claim'); END IF;
  v_needs := cardinality(v_triggers) > 0;

  v_result := jsonb_build_object(
    'risk_score', v_risk,
    'approval_triggers', to_jsonb(v_triggers),
    'audience', jsonb_build_object('treatment', v_t, 'control', v_c, 'excluded', v_x),
    'expected_message_cost', v_cost,
    'thresholds', jsonb_build_object('high_risk', s.high_risk_threshold, 'large_discount_pct', s.large_discount_pct,
                                     'bulk_audience', s.bulk_audience_threshold, 'max_discount_pct', s.max_discount_pct,
                                     'min_group_size', s.min_group_size),
    'measurable', v_t >= s.min_group_size AND v_c >= s.min_group_size,
    'incentive_estimate', v_est,
    'as_of', p_as_of);

  UPDATE public.campaigns
     SET risk = v_result, requires_approval = v_needs, audience_as_of = p_as_of,
         submitted_at = now(), decision_note = NULL, approved_by = NULL, approved_at = NULL,
         status = CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END
   WHERE id = c.id;

  RETURN jsonb_build_object('accepted', true,
                            'status', CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END) || v_result;
END
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM valued v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 'شارژ کیف پول کوچک به‌جای تخفیف (نیاز به تأیید).', 'تخفیف هدفمند؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.'])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE v_cost END, coalesce(sh.e_np, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH rules AS (
    SELECT ar.* FROM public.product_affinity_rules ar
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;

CREATE OR REPLACE FUNCTION public.record_suggestion_outcomes(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of);
  c        record;
  v_rows   integer;  v_measured integer := 0;
BEGIN
  WITH due AS (
    SELECT s.*, cp.starts_at AS w_from, cp.starts_at + make_interval(days => cp.attribution_window_days) AS w_to,
           s.result_metadata_json ->> 'group' AS grp
    FROM public.smart_suggestions s
    JOIN public.campaigns cp ON cp.seller_id = s.seller_id AND cp.id = s.campaign_id
    WHERE s.seller_id = v_seller AND s.status = 'executed' AND s.result_type IS NULL
      AND cp.starts_at + make_interval(days => cp.attribution_window_days) <= v_cut
  ),
  obs AS (
    SELECT d.id, d.grp, d.w_from, d.w_to, d.customer_id, d.product_id, d.suggestion_type, d.recommended_incentive,
           d.expected_net_profit, d.ladder_step, d.reason_metadata_json -> 'uplift' AS uplift,
           (SELECT count(*) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS orders,
           (SELECT coalesce(sum(i.total_amount), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS revenue,
           (SELECT coalesce(sum(i.net_profit), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS net_profit,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'returned' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS returned,
           EXISTS (SELECT 1 FROM public.consent_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND NOT app.channel_consent(e.consent_sms, e.consent_email, d.recommended_channel) AND e.created_at >= d.w_from AND e.created_at < d.w_to) AS unsubscribed,
           EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND e.event_type = 'complained' AND e.occurred_at >= d.w_from AND e.occurred_at < d.w_to) AS complained,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
              WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id AND i.status = 'completed'
                AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to AND it.product_id = d.product_id) AS bought_suggested
    FROM due d
  ),
  res AS (
    SELECT o.*,
      CASE WHEN o.grp = 'control' THEN 'held_out_control' WHEN o.orders > 0 THEN 'purchase' ELSE 'no_purchase' END AS rtype,
      CASE WHEN o.grp = 'control' THEN 'held_out' WHEN o.orders > 0 THEN 'positive' ELSE 'not_positive' END AS outcome,
      CASE
        WHEN o.grp = 'control' THEN 'none'
        WHEN o.unsubscribed OR o.complained THEN 'stop_messaging'
        WHEN o.orders > 0 THEN 'continue_lifecycle'
        WHEN o.suggestion_type IN ('winback', 'reactivation') AND coalesce(o.ladder_step, 0) < 3
          THEN 'escalate:' || (ARRAY['feedback_request', 'wallet_credit', 'targeted_discount'])[coalesce(o.ladder_step, 0) + 1]
        WHEN o.suggestion_type IN ('winback', 'reactivation') THEN 'stop_messaging'
        ELSE 'review' END AS next_action
    FROM obs o
  ),
  upd AS (
    UPDATE public.smart_suggestions s
       SET result_type = r.rtype,
           result_metadata_json = coalesce(s.result_metadata_json, '{}'::jsonb) || jsonb_build_object(
             'window', jsonb_build_object('from', r.w_from, 'to', r.w_to), 'orders', r.orders, 'revenue', r.revenue,
             'net_profit', r.net_profit, 'bought_suggested_product', r.bought_suggested, 'next_action', r.next_action)
      FROM res r
     WHERE s.seller_id = v_seller AND s.id = r.id
    RETURNING s.id
  )
  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence,
    suggestion_id, customer_id, incentive_type, expected_outcome, observation_window_start, observation_window_end,
    actual_purchase, actual_revenue, actual_net_profit, wallet_used, complaint_flag, unsubscribe_flag, return_flag,
    outcome_status, next_action)
  SELECT v_seller, r.id, 'suggestion', r.outcome, now(),
         jsonb_build_object('group', r.grp, 'orders', r.orders, 'bought_suggested_product', r.bought_suggested,
                            'method', 'purchase of a valid completed invoice inside the attribution window'),
         r.id, r.customer_id, r.recommended_incentive,
         jsonb_build_object('expected_net_profit', r.expected_net_profit, 'uplift', r.uplift),
         r.w_from, r.w_to, r.orders > 0, r.revenue, r.net_profit, 0, r.complained, r.unsubscribed, r.returned,
         r.rtype, r.next_action
  FROM res r
  ON CONFLICT (seller_id, action_type, action_id) DO NOTHING;
  GET DIAGNOSTICS v_rows = ROW_COUNT;

  -- measure the suggestion campaigns themselves: the measured uplift feeds the next suggestions
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND inclusion_rules ->> 'source' = 'smart_suggestions' AND status IN ('running', 'completed')
              AND starts_at + make_interval(days => attribution_window_days) <= v_cut LOOP
    PERFORM app.measure_campaign_at(c.id, p_as_of);
    v_measured := v_measured + 1;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'outcomes_recorded', v_rows, 'campaigns_measured', v_measured);
END
$function$;

CREATE OR REPLACE FUNCTION app.import_customer_row(p_seller uuid, r jsonb, p_seen text[], OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_phone text;  v_email text;  v_birth date;  v_consent boolean;  v_sms boolean;  v_mail boolean;
  cur public.customers%ROWTYPE;
  v_exists boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := app.normalize_code(r ->> 'code');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_code', 'code', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'code', key); fatal := true; outcome := 'error'; RETURN;
  END IF;

  IF nullif(btrim(r ->> 'phone'), '') IS NOT NULL THEN
    v_phone := app.normalize_phone(r ->> 'phone');
    IF v_phone IS NULL THEN issues := issues || app.issue('warning', 'invalid_phone', 'phone', app.mask_value(r ->> 'phone')); END IF;
  END IF;
  IF nullif(btrim(r ->> 'email'), '') IS NOT NULL THEN
    v_email := lower(btrim(r ->> 'email'));
    IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
      issues := issues || app.issue('warning', 'invalid_email', 'email', app.mask_value(v_email)); v_email := NULL;
    END IF;
  END IF;
  IF nullif(btrim(r ->> 'birth_date'), '') IS NOT NULL THEN
    BEGIN
      v_birth := app.normalize_digits(btrim(r ->> 'birth_date'))::date;
      IF v_birth > current_date OR v_birth < date '1900-01-01' THEN RAISE EXCEPTION 'out of range'; END IF;
    EXCEPTION WHEN OTHERS THEN
      v_birth := NULL; issues := issues || app.issue('warning', 'invalid_birth_date', 'birth_date', NULL);
    END;
  END IF;
  v_consent := app.parse_bool(r ->> 'marketing_consent');
  -- per-channel columns are optional; a general "no" always wins
  v_sms  := CASE WHEN v_consent IS FALSE THEN false ELSE coalesce(app.parse_bool(r ->> 'consent_sms'), v_consent) END;
  v_mail := CASE WHEN v_consent IS FALSE THEN false ELSE coalesce(app.parse_bool(r ->> 'consent_email'), v_consent) END;


  SELECT * INTO cur FROM public.customers WHERE seller_id = p_seller AND code = key FOR UPDATE;
  v_exists := FOUND;                                  -- PERFORM below resets FOUND
  IF v_exists AND cur.erased_at IS NOT NULL THEN
    issues := issues || app.issue('warning', 'erased_customer_skipped', 'code', NULL); outcome := 'skipped'; RETURN;
  END IF;

  PERFORM set_config('app.consent_source', 'import', true);
  IF NOT v_exists THEN
    INSERT INTO public.customers (seller_id, code, first_name, last_name, phone, email, birth_date, city, region, marketing_consent, consent_sms, consent_email)
    VALUES (p_seller, key, nullif(btrim(r ->> 'first_name'), ''), nullif(btrim(r ->> 'last_name'), ''), v_phone, v_email,
            v_birth, nullif(btrim(r ->> 'city'), ''), nullif(btrim(r ->> 'region'), ''), coalesce(v_sms, false) OR coalesce(v_mail, false),
            coalesce(v_sms, false), coalesce(v_mail, false));
    outcome := 'inserted';
  ELSE
    -- an import never grants consent; it may record an opt-out
    IF (v_sms IS TRUE AND NOT cur.consent_sms) OR (v_mail IS TRUE AND NOT cur.consent_email) THEN
      issues := issues || app.issue('warning', 'consent_not_granted_by_import', 'marketing_consent', NULL);
    END IF;
    UPDATE public.customers SET
      first_name = coalesce(nullif(btrim(r ->> 'first_name'), ''), first_name),
      last_name  = coalesce(nullif(btrim(r ->> 'last_name'), ''), last_name),
      phone      = coalesce(v_phone, phone),
      email      = coalesce(v_email, email),
      birth_date = coalesce(v_birth, birth_date),
      city       = coalesce(nullif(btrim(r ->> 'city'), ''), city),
      region     = coalesce(nullif(btrim(r ->> 'region'), ''), region),
      consent_sms   = CASE WHEN v_sms IS FALSE THEN false ELSE consent_sms END,
      consent_email = CASE WHEN v_mail IS FALSE THEN false ELSE consent_email END
    WHERE seller_id = p_seller AND id = cur.id;
    outcome := 'updated';
  END IF;
  PERFORM set_config('app.consent_source', '', true);
END
$function$;


CREATE FUNCTION public.set_channel_consent(p_customer_id uuid, p_channel text, p_granted boolean, p_evidence text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_rows   integer;
  r        record;
BEGIN
  IF p_channel IS NULL OR p_channel NOT IN ('sms', 'email') THEN
    RAISE EXCEPTION 'unknown channel %', p_channel USING ERRCODE = '22023';
  END IF;
  IF p_granted IS NULL THEN
    RAISE EXCEPTION 'granted must be true or false' USING ERRCODE = '22023';
  END IF;
  IF p_granted THEN
    IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
      RAISE EXCEPTION 'only the owner can record a consent' USING ERRCODE = '42501';
    END IF;
    IF length(btrim(coalesce(p_evidence, ''))) < 5 THEN
      RAISE EXCEPTION 'a written evidence reference is required' USING ERRCODE = '22023';
    END IF;
    PERFORM set_config('app.consent_source', 'owner_evidence', true);
  ELSE
    PERFORM set_config('app.consent_source', 'staff', true);
  END IF;
  PERFORM set_config('app.consent_evidence', coalesce(p_evidence, ''), true);

  UPDATE public.customers
     SET consent_sms   = CASE WHEN p_channel = 'sms' THEN p_granted ELSE consent_sms END,
         consent_email = CASE WHEN p_channel = 'email' THEN p_granted ELSE consent_email END
   WHERE seller_id = v_seller AND id = p_customer_id AND (NOT p_granted OR NOT archived_for_marketing)
  RETURNING consent_sms, consent_email, marketing_consent INTO r;
  GET DIAGNOSTICS v_rows = ROW_COUNT;      -- before PERFORM, which resets FOUND
  PERFORM set_config('app.consent_source', '', true);
  PERFORM set_config('app.consent_evidence', '', true);
  IF v_rows = 0 THEN
    RAISE EXCEPTION 'customer not found or archived' USING ERRCODE = 'P0002';
  END IF;
  RETURN jsonb_build_object('consent_sms', r.consent_sms, 'consent_email', r.consent_email,
                            'marketing_consent', r.marketing_consent);
END
$$;
REVOKE ALL ON FUNCTION public.set_channel_consent(uuid, text, boolean, text) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.set_channel_consent(uuid, text, boolean, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.set_channel_consent(uuid, text, boolean, text) TO authenticated;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.customers WHERE consent_sms <> consent_email)
      OR EXISTS (SELECT 1 FROM public.consent_events WHERE consent_sms <> consent_email))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0022: some customers have different consent per channel (use --allow-data-loss after exporting; they lose consent)';
  END IF;
END $$;

-- never widen: a customer with one channel only ends with no consent
SELECT set_config('app.consent_source', 'system', true), set_config('app.consent_evidence', 'rollback of migration 0022', true);
UPDATE public.customers SET marketing_consent = false WHERE marketing_consent AND NOT (consent_sms AND consent_email);
SELECT set_config('app.consent_source', '', true), set_config('app.consent_evidence', '', true);

DROP FUNCTION IF EXISTS public.set_channel_consent(uuid, text, boolean, text);

CREATE OR REPLACE FUNCTION app.guard_customer_consent()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF OLD.archived_for_marketing AND NOT NEW.archived_for_marketing THEN
    RAISE EXCEPTION 'archived_for_marketing is one-way' USING ERRCODE = '42501';
  END IF;
  IF NOT OLD.marketing_consent AND NEW.marketing_consent
     AND coalesce(current_setting('app.consent_source', true), '') <> 'owner_evidence' THEN
    RAISE EXCEPTION 'consent can only be re-granted with evidence via record_consent_opt_in()'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION app.log_consent_event()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_source text := nullif(current_setting('app.consent_source', true), '');
BEGIN
  IF TG_OP = 'UPDATE'
     AND NEW.marketing_consent IS NOT DISTINCT FROM OLD.marketing_consent
     AND NEW.archived_for_marketing IS NOT DISTINCT FROM OLD.archived_for_marketing THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.consent_events (seller_id, customer_id, marketing_consent, archived, source, evidence, actor)
  VALUES (NEW.seller_id, NEW.id, NEW.marketing_consent, NEW.archived_for_marketing,
          coalesce(v_source, CASE WHEN TG_OP = 'INSERT' THEN 'import' WHEN app.current_user_id() IS NULL THEN 'system' ELSE 'staff' END),
          nullif(current_setting('app.consent_evidence', true), ''),
          app.current_user_id());
  RETURN NEW;
END
$function$;

CREATE OR REPLACE FUNCTION public.opt_out_by_log(p_log_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  l          public.campaign_logs%ROWTYPE;
  v_seller   text;
  v_pending  integer;
BEGIN
  SELECT * INTO l FROM public.campaign_logs WHERE id = p_log_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002';
  END IF;

  PERFORM set_config('app.consent_source', 'opt_out_link', true);
  PERFORM set_config('app.consent_evidence', 'unsubscribe link of message ' || l.id, true);
  UPDATE public.customers SET marketing_consent = false
   WHERE seller_id = l.seller_id AND id = l.customer_id;

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = l.seller_id AND customer_id = l.customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_pending = ROW_COUNT;

  SELECT name INTO v_seller FROM public.sellers WHERE id = l.seller_id;
  RETURN jsonb_build_object('seller', v_seller, 'pending_suppressed', v_pending);
END
$function$;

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
             WHEN NOT cu.marketing_consent THEN 'consent_withdrawn'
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

  IF c.status = 'approved' THEN
    UPDATE public.campaigns SET status = 'running', starts_at = coalesce(starts_at, p_now) WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('dispatched', true, 'new_logs', v_new) || (
    SELECT jsonb_build_object(
             'queued', count(*) FILTER (WHERE status = 'queued'),
             'suppressed', count(*) FILTER (WHERE status = 'suppressed'))
    FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id);
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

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
$function$;

CREATE OR REPLACE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_upl      jsonb;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
  v_claims   text[];
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'draft' THEN
    RETURN jsonb_build_object('accepted', false, 'reason', 'not_draft', 'status', c.status);
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.daily_message_cap := 3; s.cost_per_message_sms := 100; s.cost_per_message_email := 20;
    s.cost_per_message_push := 0; s.high_risk_threshold := 70; s.max_discount_pct := 30;
    s.large_discount_pct := 15; s.bulk_audience_threshold := 100; s.min_group_size := 10;
    s.unproven_uplift_cap_pp := 10;
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
  v_claims := app.message_claims(c.message);
  IF v_reason IS NULL AND c.incentive_discount_pct > s.max_discount_pct THEN
    v_reason := 'discount_above_max';
  END IF;
  IF v_reason IS NOT NULL THEN
    UPDATE public.campaigns SET decision_note = v_reason WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', v_reason);
  END IF;

  -- Audience snapshot (rebuilt on every submit while in draft; groups are a pure
  -- function of campaign and customer, so they never change between rebuilds).
  DELETE FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN LATERAL (
    SELECT CASE
      WHEN NOT cu.marketing_consent THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- frequency protection across campaigns (exclusion_rules.recently_messaged_days)
      WHEN (c.exclusion_rules ->> 'recently_messaged_days') IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.campaign_logs l
         WHERE l.seller_id = v_seller AND l.customer_id = r.customer_id AND l.campaign_id <> c.id
           AND l.status NOT IN ('suppressed', 'failed')
           AND l.queued_at > app.day_start(p_as_of) - make_interval(days => (c.exclusion_rules ->> 'recently_messaged_days')::integer))
        THEN 'recently_messaged'
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    -- inclusion (PDF §13): segments (empty = any), explicit customers, recency range, minimum orders, cities
    AND (jsonb_array_length(c.audience -> 'segments') = 0
         OR r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments')))
    AND (c.inclusion_rules -> 'customer_ids' IS NULL
         OR r.customer_id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids')))
    AND (c.inclusion_rules ->> 'min_recency_days' IS NULL OR r.recency_days >= (c.inclusion_rules ->> 'min_recency_days')::integer)
    AND (c.inclusion_rules ->> 'max_recency_days' IS NULL OR r.recency_days <= (c.inclusion_rules ->> 'max_recency_days')::integer)
    AND (c.inclusion_rules ->> 'min_orders' IS NULL OR r.lifetime_orders >= (c.inclusion_rules ->> 'min_orders')::integer)
    AND (c.inclusion_rules -> 'cities' IS NULL OR cu.city IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'cities')))
    -- exclusion: segments and explicit customers
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))))
    AND NOT (r.customer_id::text IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'customer_ids', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- Budget: the expected message cost must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost > c.budget THEN
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget);
  END IF;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- The uplift is not taken on trust (review M-04): app.discount_uplift_evidence
  -- returns the uplift this seller's own measured discount campaigns support
  -- (lower 95% bound), or, with no history, the asserted value capped by
  -- unproven_uplift_cap_pp. The asserted value can only lower it.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT least(1, c.attribution_window_days / nullif(r.ipi_days, 0)) AS p0,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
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
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- Risk (kit formula) + hard triggers (CLAUDE.md GR-07)
  v_risk := round(
      0.35 * least(c.incentive_discount_pct / nullif(s.max_discount_pct, 0), 1) * 100
    + 0.35 * least(v_t::numeric / s.bulk_audience_threshold, 1) * 100
    + 0.30 * CASE WHEN c.is_sensitive THEN 100 ELSE 0 END, 1);
  IF v_risk >= s.high_risk_threshold THEN v_triggers := array_append(v_triggers, 'risk_score'); END IF;
  IF c.incentive_type <> 'none' THEN v_triggers := array_append(v_triggers, 'incentive'); END IF;
  IF v_upl ->> 'source' = 'asserted_unproven' THEN v_triggers := array_append(v_triggers, 'unproven_uplift'); END IF;
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
  -- A deadline backed by a real calendar event still needs a human to confirm it (GR-05/GR-07).
  IF 'deadline' = ANY (v_claims) THEN v_triggers := array_append(v_triggers, 'deadline_claim'); END IF;
  v_needs := cardinality(v_triggers) > 0;

  v_result := jsonb_build_object(
    'risk_score', v_risk,
    'approval_triggers', to_jsonb(v_triggers),
    'audience', jsonb_build_object('treatment', v_t, 'control', v_c, 'excluded', v_x),
    'expected_message_cost', v_cost,
    'thresholds', jsonb_build_object('high_risk', s.high_risk_threshold, 'large_discount_pct', s.large_discount_pct,
                                     'bulk_audience', s.bulk_audience_threshold, 'max_discount_pct', s.max_discount_pct,
                                     'min_group_size', s.min_group_size),
    'measurable', v_t >= s.min_group_size AND v_c >= s.min_group_size,
    'incentive_estimate', v_est,
    'as_of', p_as_of);

  UPDATE public.campaigns
     SET risk = v_result, requires_approval = v_needs, audience_as_of = p_as_of,
         submitted_at = now(), decision_note = NULL, approved_by = NULL, approved_at = NULL,
         status = CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END
   WHERE id = c.id;

  RETURN jsonb_build_object('accepted', true,
                            'status', CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END) || v_result;
END
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND x.marketing_consent AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM valued v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 'شارژ کیف پول کوچک به‌جای تخفیف (نیاز به تأیید).', 'تخفیف هدفمند؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.'])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE v_cost END, coalesce(sh.e_np, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH rules AS (
    SELECT ar.* FROM public.product_affinity_rules ar
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND x.marketing_consent AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;

CREATE OR REPLACE FUNCTION public.record_suggestion_outcomes(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of);
  c        record;
  v_rows   integer;  v_measured integer := 0;
BEGIN
  WITH due AS (
    SELECT s.*, cp.starts_at AS w_from, cp.starts_at + make_interval(days => cp.attribution_window_days) AS w_to,
           s.result_metadata_json ->> 'group' AS grp
    FROM public.smart_suggestions s
    JOIN public.campaigns cp ON cp.seller_id = s.seller_id AND cp.id = s.campaign_id
    WHERE s.seller_id = v_seller AND s.status = 'executed' AND s.result_type IS NULL
      AND cp.starts_at + make_interval(days => cp.attribution_window_days) <= v_cut
  ),
  obs AS (
    SELECT d.id, d.grp, d.w_from, d.w_to, d.customer_id, d.product_id, d.suggestion_type, d.recommended_incentive,
           d.expected_net_profit, d.ladder_step, d.reason_metadata_json -> 'uplift' AS uplift,
           (SELECT count(*) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS orders,
           (SELECT coalesce(sum(i.total_amount), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS revenue,
           (SELECT coalesce(sum(i.net_profit), 0) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'completed' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS net_profit,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id
              AND i.status = 'returned' AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to) AS returned,
           EXISTS (SELECT 1 FROM public.consent_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND NOT e.marketing_consent AND e.created_at >= d.w_from AND e.created_at < d.w_to) AS unsubscribed,
           EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = v_seller AND e.customer_id = d.customer_id
              AND e.event_type = 'complained' AND e.occurred_at >= d.w_from AND e.occurred_at < d.w_to) AS complained,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
              WHERE i.seller_id = v_seller AND i.customer_id = d.customer_id AND i.status = 'completed'
                AND i.purchased_at >= d.w_from AND i.purchased_at < d.w_to AND it.product_id = d.product_id) AS bought_suggested
    FROM due d
  ),
  res AS (
    SELECT o.*,
      CASE WHEN o.grp = 'control' THEN 'held_out_control' WHEN o.orders > 0 THEN 'purchase' ELSE 'no_purchase' END AS rtype,
      CASE WHEN o.grp = 'control' THEN 'held_out' WHEN o.orders > 0 THEN 'positive' ELSE 'not_positive' END AS outcome,
      CASE
        WHEN o.grp = 'control' THEN 'none'
        WHEN o.unsubscribed OR o.complained THEN 'stop_messaging'
        WHEN o.orders > 0 THEN 'continue_lifecycle'
        WHEN o.suggestion_type IN ('winback', 'reactivation') AND coalesce(o.ladder_step, 0) < 3
          THEN 'escalate:' || (ARRAY['feedback_request', 'wallet_credit', 'targeted_discount'])[coalesce(o.ladder_step, 0) + 1]
        WHEN o.suggestion_type IN ('winback', 'reactivation') THEN 'stop_messaging'
        ELSE 'review' END AS next_action
    FROM obs o
  ),
  upd AS (
    UPDATE public.smart_suggestions s
       SET result_type = r.rtype,
           result_metadata_json = coalesce(s.result_metadata_json, '{}'::jsonb) || jsonb_build_object(
             'window', jsonb_build_object('from', r.w_from, 'to', r.w_to), 'orders', r.orders, 'revenue', r.revenue,
             'net_profit', r.net_profit, 'bought_suggested_product', r.bought_suggested, 'next_action', r.next_action)
      FROM res r
     WHERE s.seller_id = v_seller AND s.id = r.id
    RETURNING s.id
  )
  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence,
    suggestion_id, customer_id, incentive_type, expected_outcome, observation_window_start, observation_window_end,
    actual_purchase, actual_revenue, actual_net_profit, wallet_used, complaint_flag, unsubscribe_flag, return_flag,
    outcome_status, next_action)
  SELECT v_seller, r.id, 'suggestion', r.outcome, now(),
         jsonb_build_object('group', r.grp, 'orders', r.orders, 'bought_suggested_product', r.bought_suggested,
                            'method', 'purchase of a valid completed invoice inside the attribution window'),
         r.id, r.customer_id, r.recommended_incentive,
         jsonb_build_object('expected_net_profit', r.expected_net_profit, 'uplift', r.uplift),
         r.w_from, r.w_to, r.orders > 0, r.revenue, r.net_profit, 0, r.complained, r.unsubscribed, r.returned,
         r.rtype, r.next_action
  FROM res r
  ON CONFLICT (seller_id, action_type, action_id) DO NOTHING;
  GET DIAGNOSTICS v_rows = ROW_COUNT;

  -- measure the suggestion campaigns themselves: the measured uplift feeds the next suggestions
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND inclusion_rules ->> 'source' = 'smart_suggestions' AND status IN ('running', 'completed')
              AND starts_at + make_interval(days => attribution_window_days) <= v_cut LOOP
    PERFORM app.measure_campaign_at(c.id, p_as_of);
    v_measured := v_measured + 1;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'outcomes_recorded', v_rows, 'campaigns_measured', v_measured);
END
$function$;

CREATE OR REPLACE FUNCTION app.import_customer_row(p_seller uuid, r jsonb, p_seen text[], OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_phone text;  v_email text;  v_birth date;  v_consent boolean;
  cur public.customers%ROWTYPE;
  v_exists boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := app.normalize_code(r ->> 'code');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_code', 'code', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'code', key); fatal := true; outcome := 'error'; RETURN;
  END IF;

  IF nullif(btrim(r ->> 'phone'), '') IS NOT NULL THEN
    v_phone := app.normalize_phone(r ->> 'phone');
    IF v_phone IS NULL THEN issues := issues || app.issue('warning', 'invalid_phone', 'phone', app.mask_value(r ->> 'phone')); END IF;
  END IF;
  IF nullif(btrim(r ->> 'email'), '') IS NOT NULL THEN
    v_email := lower(btrim(r ->> 'email'));
    IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
      issues := issues || app.issue('warning', 'invalid_email', 'email', app.mask_value(v_email)); v_email := NULL;
    END IF;
  END IF;
  IF nullif(btrim(r ->> 'birth_date'), '') IS NOT NULL THEN
    BEGIN
      v_birth := app.normalize_digits(btrim(r ->> 'birth_date'))::date;
      IF v_birth > current_date OR v_birth < date '1900-01-01' THEN RAISE EXCEPTION 'out of range'; END IF;
    EXCEPTION WHEN OTHERS THEN
      v_birth := NULL; issues := issues || app.issue('warning', 'invalid_birth_date', 'birth_date', NULL);
    END;
  END IF;
  v_consent := app.parse_bool(r ->> 'marketing_consent');


  SELECT * INTO cur FROM public.customers WHERE seller_id = p_seller AND code = key FOR UPDATE;
  v_exists := FOUND;                                  -- PERFORM below resets FOUND
  IF v_exists AND cur.erased_at IS NOT NULL THEN
    issues := issues || app.issue('warning', 'erased_customer_skipped', 'code', NULL); outcome := 'skipped'; RETURN;
  END IF;

  PERFORM set_config('app.consent_source', 'import', true);
  IF NOT v_exists THEN
    INSERT INTO public.customers (seller_id, code, first_name, last_name, phone, email, birth_date, city, region, marketing_consent)
    VALUES (p_seller, key, nullif(btrim(r ->> 'first_name'), ''), nullif(btrim(r ->> 'last_name'), ''), v_phone, v_email,
            v_birth, nullif(btrim(r ->> 'city'), ''), nullif(btrim(r ->> 'region'), ''), coalesce(v_consent, false));
    outcome := 'inserted';
  ELSE
    -- an import never grants consent; it may record an opt-out
    IF v_consent IS TRUE AND NOT cur.marketing_consent THEN
      issues := issues || app.issue('warning', 'consent_not_granted_by_import', 'marketing_consent', NULL);
    END IF;
    UPDATE public.customers SET
      first_name = coalesce(nullif(btrim(r ->> 'first_name'), ''), first_name),
      last_name  = coalesce(nullif(btrim(r ->> 'last_name'), ''), last_name),
      phone      = coalesce(v_phone, phone),
      email      = coalesce(v_email, email),
      birth_date = coalesce(v_birth, birth_date),
      city       = coalesce(nullif(btrim(r ->> 'city'), ''), city),
      region     = coalesce(nullif(btrim(r ->> 'region'), ''), region),
      marketing_consent = CASE WHEN v_consent IS FALSE THEN false ELSE marketing_consent END
    WHERE seller_id = p_seller AND id = cur.id;
    outcome := 'updated';
  END IF;
  PERFORM set_config('app.consent_source', '', true);
END
$function$;


DROP TRIGGER customers_log_consent ON public.customers;
CREATE TRIGGER customers_log_consent AFTER INSERT OR UPDATE OF marketing_consent, archived_for_marketing
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.log_consent_event();
DROP TRIGGER customers_guard_consent ON public.customers;
CREATE TRIGGER customers_guard_consent BEFORE UPDATE OF marketing_consent, archived_for_marketing
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.guard_customer_consent();
DROP TRIGGER customers_consent_sync ON public.customers;
DROP FUNCTION app.sync_channel_consent();
DROP FUNCTION app.channel_consent(boolean, boolean, text);

ALTER TABLE public.consent_events DROP COLUMN consent_email, DROP COLUMN consent_sms;
ALTER TABLE public.customers DROP COLUMN consent_email, DROP COLUMN consent_sms;
