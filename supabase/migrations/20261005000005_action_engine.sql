-- =============================================================================
-- 20261005000005_action_engine
-- Action Engine, campaigns and control groups (CLAUDE.md §8, §9).
--
-- Workflow (state machine enforced by trigger):
--   draft -> pending_approval -> approved -> running -> completed -> measured
--   draft -> approved            (only when the risk check needs no human)
--   pending_approval -> rejected -> draft (edit and resubmit)
--   draft | pending_approval | approved -> cancelled
--
-- Guardrails:
--   GR-05 fake urgency : message validator; deadline words need a real future
--                        events_calendar entry linked to the campaign
--   GR-06 discounts    : expected ΔNetProfit > 0 or submit is refused
--                        (non_incremental_profit); estimate is fully itemised
--   GR-07 human review : big discount / bulk / sensitive / any discount ->
--                        pending_approval; only a JWT with seller_role=owner
--                        can approve; content is frozen after submission
--   GR-04 idempotency  : one campaign_logs row per (campaign, customer) via
--                        idempotency_key; re-dispatch is a no-op
--   §9 compliance      : consent + archived_for_marketing checked at audience
--                        build AND again at dispatch; daily cap; quiet hours;
--                        kill switch (messaging_enabled, off by default)
--
-- Stable randomisation: bucket = first 28 bits of md5(campaign_id:customer_id)
-- mod 100; control when bucket < control_group_pct. (md5 instead of hashtext:
-- hashtext can be negative, which breaks "% 100", and md5 is reproducible
-- outside Postgres for audits and tests.)
--
-- Measurement is intent-to-treat: everyone assigned to treatment counts,
-- delivered or not; organic purchases in control are subtracted (§8).
--   incremental_net_profit = n_t * (mean_t(Y) - mean_c(Y)),  Y = net profit
--   ΔNetProfit             = incremental_net_profit - message_cost
--
-- Workflow functions are SECURITY DEFINER so clients cannot write status,
-- risk or logs directly; each one resolves the tenant from the JWT claim and
-- filters every statement by that seller_id explicitly.
-- =============================================================================

-- +migrate Up

-- ---------------------------------------------------------------------------
-- events_calendar: real dates that may justify a deadline in a message
-- ---------------------------------------------------------------------------
CREATE TABLE public.events_calendar (
  id         uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  title      text NOT NULL CHECK (length(btrim(title)) > 0),
  event_date date NOT NULL,
  end_date   date,
  type       text NOT NULL DEFAULT 'other' CHECK (type IN ('holiday', 'promotion', 'seasonal', 'other')),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT events_calendar_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT events_calendar_dates CHECK (end_date IS NULL OR end_date >= event_date)
);
CREATE INDEX idx_events_calendar_seller_date ON public.events_calendar (seller_id, event_date);

-- ---------------------------------------------------------------------------
-- messaging_settings: kill switch, caps, quiet hours, risk thresholds
-- ---------------------------------------------------------------------------
CREATE TABLE public.messaging_settings (
  seller_id               uuid PRIMARY KEY REFERENCES public.sellers (id),
  messaging_enabled       boolean NOT NULL DEFAULT false,   -- kill switch: OFF unless explicitly enabled
  daily_message_cap       integer NOT NULL DEFAULT 3   CHECK (daily_message_cap BETWEEN 1 AND 10),
  quiet_hours_start       time NOT NULL DEFAULT '22:00',
  quiet_hours_end         time NOT NULL DEFAULT '08:00',
  timezone                text NOT NULL DEFAULT 'Asia/Tehran',
  cost_per_message_sms    numeric(10, 2) NOT NULL DEFAULT 100 CHECK (cost_per_message_sms >= 0),
  cost_per_message_email  numeric(10, 2) NOT NULL DEFAULT 20  CHECK (cost_per_message_email >= 0),
  cost_per_message_push   numeric(10, 2) NOT NULL DEFAULT 0   CHECK (cost_per_message_push >= 0),
  high_risk_threshold     numeric(5, 2) NOT NULL DEFAULT 70 CHECK (high_risk_threshold BETWEEN 0 AND 100),
  max_discount_pct        numeric(5, 2) NOT NULL DEFAULT 30 CHECK (max_discount_pct BETWEEN 0 AND 100),
  large_discount_pct      numeric(5, 2) NOT NULL DEFAULT 15 CHECK (large_discount_pct BETWEEN 0 AND 100),
  bulk_audience_threshold integer NOT NULL DEFAULT 100 CHECK (bulk_audience_threshold > 0),
  min_group_size          integer NOT NULL DEFAULT 10  CHECK (min_group_size > 0),
  updated_at              timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- campaigns
-- ---------------------------------------------------------------------------
CREATE TABLE public.campaigns (
  id                      uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id               uuid NOT NULL REFERENCES public.sellers (id),
  name                    text NOT NULL CHECK (length(btrim(name)) > 0),
  objective               text NOT NULL CHECK (objective IN ('winback', 'cross_sell', 'clearance', 'retention', 'onboarding')),
  audience                jsonb NOT NULL,             -- {"segments": ["At Risk", ...]}
  inclusion_rules         jsonb NOT NULL DEFAULT '{}'::jsonb,
  exclusion_rules         jsonb NOT NULL DEFAULT '{}'::jsonb,  -- {"segments": [...]}
  message                 text NOT NULL CHECK (length(btrim(message)) > 0),
  tone                    text NOT NULL DEFAULT 'friendly' CHECK (tone IN ('friendly', 'formal', 'neutral')),
  incentive_type          text NOT NULL DEFAULT 'none' CHECK (incentive_type IN ('none', 'discount', 'gift')),
  incentive_discount_pct  numeric(5, 2) NOT NULL DEFAULT 0 CHECK (incentive_discount_pct BETWEEN 0 AND 100),
  expected_uplift_pct     numeric(5, 2) NOT NULL DEFAULT 0 CHECK (expected_uplift_pct BETWEEN 0 AND 100),
  channel                 text NOT NULL CHECK (channel IN ('sms', 'email', 'push')),
  budget                  numeric(14, 2) CHECK (budget IS NULL OR budget >= 0),
  control_group_pct       integer NOT NULL DEFAULT 20 CHECK (control_group_pct BETWEEN 5 AND 50),
  attribution_window_days integer NOT NULL DEFAULT 7 CHECK (attribution_window_days BETWEEN 1 AND 90),
  success_kpi             text NOT NULL DEFAULT 'net_profit' CHECK (success_kpi IN ('net_profit', 'revenue', 'conversion_rate')),
  calendar_event_id       uuid,
  is_sensitive            boolean NOT NULL DEFAULT false,
  audience_as_of          date,
  status                  text NOT NULL DEFAULT 'draft' CHECK (status IN
                          ('draft', 'pending_approval', 'approved', 'rejected', 'running', 'completed', 'measured', 'cancelled')),
  risk                    jsonb,
  requires_approval       boolean,
  submitted_at            timestamptz,
  approved_by             uuid,
  approved_at             timestamptz,
  decision_note           text,
  starts_at               timestamptz,
  created_by              uuid,
  created_at              timestamptz NOT NULL DEFAULT now(),
  updated_at              timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT campaigns_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT campaigns_event_fk FOREIGN KEY (seller_id, calendar_event_id)
    REFERENCES public.events_calendar (seller_id, id),
  CONSTRAINT campaigns_discount_needs_incentive CHECK (incentive_type = 'discount' OR incentive_discount_pct = 0),
  CONSTRAINT campaigns_audience_shape CHECK (jsonb_typeof(audience -> 'segments') = 'array')
);
CREATE INDEX idx_campaigns_seller_status ON public.campaigns (seller_id, status, created_at DESC);
CREATE TRIGGER campaigns_touch_updated_at BEFORE UPDATE ON public.campaigns
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();

-- State machine + content freeze. Applies to every writer, privileged or not.
CREATE FUNCTION app.enforce_campaign_workflow() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  allowed text[];
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' THEN
      RAISE EXCEPTION 'campaigns must be created as draft' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF OLD.status <> 'draft' AND (
       NEW.name IS DISTINCT FROM OLD.name OR NEW.objective IS DISTINCT FROM OLD.objective OR
       NEW.audience IS DISTINCT FROM OLD.audience OR NEW.inclusion_rules IS DISTINCT FROM OLD.inclusion_rules OR
       NEW.exclusion_rules IS DISTINCT FROM OLD.exclusion_rules OR NEW.message IS DISTINCT FROM OLD.message OR
       NEW.tone IS DISTINCT FROM OLD.tone OR NEW.incentive_type IS DISTINCT FROM OLD.incentive_type OR
       NEW.incentive_discount_pct IS DISTINCT FROM OLD.incentive_discount_pct OR
       NEW.expected_uplift_pct IS DISTINCT FROM OLD.expected_uplift_pct OR NEW.channel IS DISTINCT FROM OLD.channel OR
       NEW.control_group_pct IS DISTINCT FROM OLD.control_group_pct OR
       NEW.attribution_window_days IS DISTINCT FROM OLD.attribution_window_days OR
       NEW.calendar_event_id IS DISTINCT FROM OLD.calendar_event_id OR NEW.is_sensitive IS DISTINCT FROM OLD.is_sensitive)
  THEN
    RAISE EXCEPTION 'campaign content is frozen after submission (status %)', OLD.status USING ERRCODE = '42501';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    allowed := CASE OLD.status
      WHEN 'draft'            THEN ARRAY['pending_approval', 'approved', 'cancelled']
      WHEN 'pending_approval' THEN ARRAY['approved', 'rejected', 'cancelled']
      WHEN 'approved'         THEN ARRAY['running', 'cancelled']
      WHEN 'running'          THEN ARRAY['completed']
      WHEN 'completed'        THEN ARRAY['measured']
      WHEN 'rejected'         THEN ARRAY['draft']
      ELSE ARRAY[]::text[]
    END;
    IF NOT NEW.status = ANY (allowed) THEN
      RAISE EXCEPTION 'illegal campaign transition % -> %', OLD.status, NEW.status USING ERRCODE = '42501';
    END IF;
    IF NEW.status IN ('approved', 'pending_approval') AND (NEW.risk IS NULL OR NEW.requires_approval IS NULL) THEN
      RAISE EXCEPTION 'campaign must pass submit checks first' USING ERRCODE = '42501';
    END IF;
    IF NEW.status = 'approved' AND NEW.requires_approval AND NEW.approved_by IS NULL THEN
      RAISE EXCEPTION 'this campaign needs a human approval (GR-07)' USING ERRCODE = '42501';
    END IF;
  END IF;
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.enforce_campaign_workflow() FROM PUBLIC;
CREATE TRIGGER campaigns_enforce_workflow BEFORE INSERT OR UPDATE ON public.campaigns
  FOR EACH ROW EXECUTE FUNCTION app.enforce_campaign_workflow();

-- ---------------------------------------------------------------------------
-- campaign_assignments: frozen audience snapshot + stable group
-- ---------------------------------------------------------------------------
CREATE TABLE public.campaign_assignments (
  id               uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id        uuid NOT NULL REFERENCES public.sellers (id),
  campaign_id      uuid NOT NULL,
  customer_id      uuid NOT NULL,
  group_name       text NOT NULL CHECK (group_name IN ('treatment', 'control', 'excluded')),
  exclusion_reason text,
  bucket           integer NOT NULL CHECK (bucket BETWEEN 0 AND 99),
  segment          text NOT NULL,
  assigned_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT campaign_assignments_unique UNIQUE (seller_id, campaign_id, customer_id),
  CONSTRAINT campaign_assignments_campaign_fk FOREIGN KEY (seller_id, campaign_id)
    REFERENCES public.campaigns (seller_id, id),
  CONSTRAINT campaign_assignments_customer_fk FOREIGN KEY (seller_id, customer_id)
    REFERENCES public.customers (seller_id, id),
  CONSTRAINT campaign_assignments_reason CHECK ((group_name = 'excluded') = (exclusion_reason IS NOT NULL))
);
CREATE INDEX idx_campaign_assignments_seller_campaign_group
  ON public.campaign_assignments (seller_id, campaign_id, group_name);

-- ---------------------------------------------------------------------------
-- campaign_logs: outbox + delivery funnel, one row per (campaign, customer)
-- ---------------------------------------------------------------------------
CREATE TABLE public.campaign_logs (
  id                 uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id          uuid NOT NULL REFERENCES public.sellers (id),
  campaign_id        uuid NOT NULL,
  customer_id        uuid NOT NULL,
  status             text NOT NULL CHECK (status IN
                     ('queued', 'sent', 'delivered', 'opened', 'clicked', 'converted', 'failed', 'suppressed')),
  suppression_reason text,
  queued_at          timestamptz NOT NULL,
  sent_at            timestamptz,
  delivered_at       timestamptz,
  opened_at          timestamptz,
  clicked_at         timestamptz,
  converted_at       timestamptz,
  idempotency_key    text NOT NULL,
  CONSTRAINT campaign_logs_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT campaign_logs_campaign_fk FOREIGN KEY (seller_id, campaign_id)
    REFERENCES public.campaigns (seller_id, id),
  CONSTRAINT campaign_logs_customer_fk FOREIGN KEY (seller_id, customer_id)
    REFERENCES public.customers (seller_id, id),
  CONSTRAINT campaign_logs_suppression CHECK ((status = 'suppressed') = (suppression_reason IS NOT NULL))
);
CREATE INDEX idx_campaign_logs_seller_customer_queued ON public.campaign_logs (seller_id, customer_id, queued_at);
CREATE INDEX idx_campaign_logs_seller_campaign ON public.campaign_logs (seller_id, campaign_id, status);

-- ---------------------------------------------------------------------------
-- action_outcome_logs: auditable measurement of every action (GR-09)
-- ---------------------------------------------------------------------------
CREATE TABLE public.action_outcome_logs (
  id          uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  action_id   uuid NOT NULL,
  action_type text NOT NULL CHECK (action_type IN ('campaign')),
  outcome     text NOT NULL CHECK (outcome IN ('positive', 'not_positive', 'insufficient_sample', 'pending')),
  measured_at timestamptz NOT NULL DEFAULT now(),
  evidence    jsonb NOT NULL,
  CONSTRAINT action_outcome_logs_unique UNIQUE (seller_id, action_type, action_id)
);
CREATE INDEX idx_action_outcome_logs_seller_measured ON public.action_outcome_logs (seller_id, measured_at DESC);

-- ---------------------------------------------------------------------------
-- RLS, policies, tenant trigger and grants
--   events_calendar, messaging_settings : tenant read/write
--   campaigns                           : tenant read/insert/delete(draft);
--                                         UPDATE only on editable content columns
--   assignments, logs, outcomes         : tenant read-only (written by workflow functions)
-- ---------------------------------------------------------------------------
ALTER TABLE public.events_calendar ENABLE ROW LEVEL SECURITY;
CREATE POLICY events_calendar_tenant_select ON public.events_calendar FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY events_calendar_tenant_insert ON public.events_calendar FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY events_calendar_tenant_update ON public.events_calendar FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY events_calendar_tenant_delete ON public.events_calendar FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER events_calendar_enforce_seller_id BEFORE INSERT OR UPDATE ON public.events_calendar
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.events_calendar FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.events_calendar TO authenticated;

ALTER TABLE public.messaging_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY messaging_settings_tenant_select ON public.messaging_settings FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY messaging_settings_tenant_insert ON public.messaging_settings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY messaging_settings_tenant_update ON public.messaging_settings FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER messaging_settings_enforce_seller_id BEFORE INSERT OR UPDATE ON public.messaging_settings
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER messaging_settings_touch_updated_at BEFORE UPDATE ON public.messaging_settings
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
REVOKE ALL ON public.messaging_settings FROM anon;
GRANT SELECT, INSERT, UPDATE ON public.messaging_settings TO authenticated;

ALTER TABLE public.campaigns ENABLE ROW LEVEL SECURITY;
CREATE POLICY campaigns_tenant_select ON public.campaigns FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY campaigns_tenant_insert ON public.campaigns FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY campaigns_tenant_update ON public.campaigns FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY campaigns_tenant_delete_draft ON public.campaigns FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND status = 'draft'
         AND NOT EXISTS (SELECT 1 FROM public.campaign_logs l WHERE l.seller_id = campaigns.seller_id AND l.campaign_id = campaigns.id));
CREATE TRIGGER campaigns_enforce_seller_id BEFORE INSERT OR UPDATE ON public.campaigns
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.campaigns FROM anon;
GRANT SELECT, DELETE ON public.campaigns TO authenticated;
-- Workflow columns (status, risk, approval, starts_at, ...) can be neither inserted
-- nor updated by clients; only the workflow functions below write them.
GRANT INSERT (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
              incentive_discount_pct, expected_uplift_pct, channel, budget, control_group_pct,
              attribution_window_days, success_kpi, calendar_event_id, is_sensitive)
  ON public.campaigns TO authenticated;
GRANT UPDATE (name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
              incentive_discount_pct, expected_uplift_pct, channel, budget, control_group_pct,
              attribution_window_days, success_kpi, calendar_event_id, is_sensitive)
  ON public.campaigns TO authenticated;

ALTER TABLE public.campaign_assignments ENABLE ROW LEVEL SECURITY;
CREATE POLICY campaign_assignments_tenant_select ON public.campaign_assignments FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.campaign_assignments FROM anon;
GRANT SELECT ON public.campaign_assignments TO authenticated;

ALTER TABLE public.campaign_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY campaign_logs_tenant_select ON public.campaign_logs FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.campaign_logs FROM anon;
GRANT SELECT ON public.campaign_logs TO authenticated;

ALTER TABLE public.action_outcome_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY action_outcome_logs_tenant_select ON public.action_outcome_logs FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.action_outcome_logs FROM anon;
GRANT SELECT ON public.action_outcome_logs TO authenticated;

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------
CREATE FUNCTION app.campaign_bucket(p_campaign uuid, p_customer uuid) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT (('x' || substr(md5(p_campaign::text || ':' || p_customer::text), 1, 7))::bit(28)::integer % 100)
$$;

-- Tenant from claims, or an error (workflow functions never run tenant-less).
CREATE FUNCTION app.require_seller() RETURNS uuid
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE v uuid := app.current_seller_id();
BEGIN
  IF v IS NULL THEN
    RAISE EXCEPTION 'a seller_id claim is required' USING ERRCODE = '42501';
  END IF;
  RETURN v;
END
$$;

-- Fake-urgency validator (GR-05). Returns NULL when the message is acceptable,
-- otherwise the reason.
CREATE FUNCTION public.validate_campaign_message(p_message text, p_has_future_event boolean)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_message ~* '(نفر در حال (خرید|مشاهده)|تایمر|شمارش معکوس)'
      THEN 'fake_social_proof_or_timer'
    WHEN NOT p_has_future_event
     AND p_message ~* '(فقط تا (امروز|امشب|فردا|ساعت)|آخرین فرصت|فرصت (را )?از دست ندهید|عجله کنید|فقط امروز|دیگر تکرار نمی|قیمت (از )?فردا (بالا|گران)|تعداد محدود|موجودی محدود|همین الان بخرید)'
      THEN 'deadline_without_calendar_event'
    ELSE NULL
  END
$$;
GRANT EXECUTE ON FUNCTION public.validate_campaign_message(text, boolean) TO authenticated;

-- ---------------------------------------------------------------------------
-- submit_campaign: build audience, validate, assess risk, gate discounts
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.submit_campaign(p_campaign_id uuid, p_as_of date DEFAULT current_date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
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
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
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
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    AND r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments'))
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_u := c.expected_uplift_pct / 100;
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
             'expected_uplift_pp', c.expected_uplift_pct,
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
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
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
$$;

-- ---------------------------------------------------------------------------
-- approve / reject: humans only (JWT claim seller_role = owner)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.decide_campaign(p_campaign_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := auth.uid();
  c        public.campaigns%ROWTYPE;
BEGIN
  IF coalesce(auth.jwt() ->> 'seller_role', '') <> 'owner' OR v_user IS NULL THEN
    RAISE EXCEPTION 'only a human owner of the seller can decide on a campaign' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'pending_approval' THEN
    RAISE EXCEPTION 'campaign is not pending approval (status %)', c.status USING ERRCODE = '55000';
  END IF;
  IF NOT p_approve AND coalesce(btrim(p_note), '') = '' THEN
    RAISE EXCEPTION 'a rejection needs a reason' USING ERRCODE = '22023';
  END IF;

  UPDATE public.campaigns
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         approved_by = CASE WHEN p_approve THEN v_user END,
         approved_at = CASE WHEN p_approve THEN now() END,
         decision_note = p_note
   WHERE id = c.id;
  RETURN jsonb_build_object('campaign_id', c.id, 'status', CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
                            'decided_by', v_user);
END
$$;

-- Move a rejected campaign back to draft so it can be edited and resubmitted.
CREATE FUNCTION public.reopen_campaign(p_campaign_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  UPDATE public.campaigns SET status = 'draft', risk = NULL, requires_approval = NULL
   WHERE id = p_campaign_id AND seller_id = v_seller AND status = 'rejected';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'no rejected campaign with that id' USING ERRCODE = 'P0002';
  END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- dispatch_campaign: queue messages for the treatment group (idempotent)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.dispatch_campaign(p_campaign_id uuid, p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

-- ---------------------------------------------------------------------------
-- measure_campaign: Treatment vs Control, incremental lift and ΔNetProfit
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.measure_campaign(p_campaign_id uuid, p_as_of date DEFAULT current_date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := (p_as_of::timestamp AT TIME ZONE 'UTC');
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$$;

REVOKE ALL ON FUNCTION app.campaign_bucket(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.require_seller() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.campaign_bucket(uuid, uuid), app.require_seller() TO authenticated;
REVOKE ALL ON FUNCTION public.submit_campaign(uuid, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.decide_campaign(uuid, boolean, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.reopen_campaign(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.dispatch_campaign(uuid, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.measure_campaign(uuid, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.validate_campaign_message(text, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.validate_campaign_message(text, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_campaign(uuid, date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.decide_campaign(uuid, boolean, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.reopen_campaign(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.dispatch_campaign(uuid, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.measure_campaign(uuid, date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.measure_campaign(uuid, date);
DROP FUNCTION IF EXISTS public.dispatch_campaign(uuid, timestamptz);
DROP FUNCTION IF EXISTS public.reopen_campaign(uuid);
DROP FUNCTION IF EXISTS public.decide_campaign(uuid, boolean, text);
DROP FUNCTION IF EXISTS public.submit_campaign(uuid, date);
DROP FUNCTION IF EXISTS public.validate_campaign_message(text, boolean);
DROP FUNCTION IF EXISTS app.require_seller();
DROP FUNCTION IF EXISTS app.campaign_bucket(uuid, uuid);

-- this policy references campaign_logs, so it must go before that table
DROP POLICY IF EXISTS campaigns_tenant_delete_draft ON public.campaigns;

DROP POLICY IF EXISTS action_outcome_logs_tenant_select ON public.action_outcome_logs;
DROP TABLE IF EXISTS public.action_outcome_logs;
DROP POLICY IF EXISTS campaign_logs_tenant_select ON public.campaign_logs;
DROP TABLE IF EXISTS public.campaign_logs;
DROP POLICY IF EXISTS campaign_assignments_tenant_select ON public.campaign_assignments;
DROP TABLE IF EXISTS public.campaign_assignments;

DROP TRIGGER IF EXISTS campaigns_enforce_seller_id ON public.campaigns;
DROP TRIGGER IF EXISTS campaigns_enforce_workflow ON public.campaigns;
DROP POLICY IF EXISTS campaigns_tenant_delete_draft ON public.campaigns;
DROP POLICY IF EXISTS campaigns_tenant_update ON public.campaigns;
DROP POLICY IF EXISTS campaigns_tenant_insert ON public.campaigns;
DROP POLICY IF EXISTS campaigns_tenant_select ON public.campaigns;
DROP TABLE IF EXISTS public.campaigns;
DROP FUNCTION IF EXISTS app.enforce_campaign_workflow();

DROP TRIGGER IF EXISTS messaging_settings_enforce_seller_id ON public.messaging_settings;
DROP POLICY IF EXISTS messaging_settings_tenant_update ON public.messaging_settings;
DROP POLICY IF EXISTS messaging_settings_tenant_insert ON public.messaging_settings;
DROP POLICY IF EXISTS messaging_settings_tenant_select ON public.messaging_settings;
DROP TABLE IF EXISTS public.messaging_settings;

DROP TRIGGER IF EXISTS events_calendar_enforce_seller_id ON public.events_calendar;
DROP POLICY IF EXISTS events_calendar_tenant_delete ON public.events_calendar;
DROP POLICY IF EXISTS events_calendar_tenant_update ON public.events_calendar;
DROP POLICY IF EXISTS events_calendar_tenant_insert ON public.events_calendar;
DROP POLICY IF EXISTS events_calendar_tenant_select ON public.events_calendar;
DROP TABLE IF EXISTS public.events_calendar;
