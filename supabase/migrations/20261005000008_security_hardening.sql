-- =============================================================================
-- 20261005000008_security_hardening
-- Fixes from the independent security and database reviews (docs/reviews).
--
--  C-01  outbox functions were callable by any authenticated user -> worker only
--  F1    SECURITY DEFINER functions ran as the table owner (RLS bypassed) ->
--        owned by app_definer: no BYPASSRLS, own seller-scoped policies, so RLS
--        filters even inside workflow functions
--  H-01  staff could change thresholds / kill switch -> owner only + platform bounds
--  M-01  caller-supplied time in user-callable functions -> server time; the
--        dated variants live in schema app and only app_worker may call them
--  H-02  fake-urgency validator bypassable -> normalised text, wider patterns,
--        scarcity/social-proof always refused, deadlines always need a human
--  F3    budget / success_kpi editable after approval -> frozen; budget enforced
--  F10   tenants could write the job ledger / derived rules -> read-only
--  dead-letter for leases that expire on the last attempt
--
-- Roles (cluster-wide, NOLOGIN, created if missing, never dropped by Down):
--   app_definer : owns workflow functions; seller-scoped policies on tenant tables
--   app_worker  : trusted jobs (outbox, affinity, demo); may run app.*_at
-- Functions that must work without a tenant claim keep their previous owner on
-- purpose: custom_access_token_hook, opt_out_by_log, record_delivery_status.
-- FORCE ROW LEVEL SECURITY is intentionally not used: it would block those
-- system paths for a non-superuser owner (Supabase) and is a no-op for the
-- local superuser, i.e. untestable here. The owner change above covers F1.
-- =============================================================================

-- +migrate Up

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_definer') THEN
    CREATE ROLE app_definer NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_worker') THEN
    CREATE ROLE app_worker NOLOGIN NOINHERIT;
  END IF;
  EXECUTE format('GRANT app_definer, app_worker TO %I', current_user);
END $$;
GRANT USAGE ON SCHEMA public, app TO app_definer, app_worker;

-- ---------------------------------------------------------------------------
-- Claims helpers: read the request claims GUC directly (same source as
-- auth.jwt()), so no privileges on Supabase's auth schema are needed.
-- ---------------------------------------------------------------------------
CREATE FUNCTION app.current_claims() RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce(nullif(current_setting('request.jwt.claim', true), ''),
                  nullif(current_setting('request.jwt.claims', true), ''))::jsonb
$$;

CREATE OR REPLACE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(app.current_claims() ->> 'seller_id', '')::uuid
$$;

CREATE FUNCTION app.current_user_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(app.current_claims() ->> 'sub', '')::uuid
$$;

CREATE FUNCTION app.current_seller_role() RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(app.current_claims() ->> 'seller_role', '')
$$;

REVOKE ALL ON FUNCTION app.current_claims(), app.current_user_id(), app.current_seller_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.current_claims(), app.current_seller_id(), app.current_user_id(), app.current_seller_role()
  TO authenticated, app_definer, app_worker;
GRANT EXECUTE ON FUNCTION app.require_seller(), app.campaign_bucket(uuid, uuid) TO app_definer;

-- ---------------------------------------------------------------------------
-- app_definer: seller-scoped access to tenant tables (RLS applies to it)
-- ---------------------------------------------------------------------------
GRANT SELECT ON public.sellers TO app_definer;
CREATE POLICY sellers_definer_own ON public.sellers FOR SELECT TO app_definer
  USING (id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.v_valid_invoices TO app_definer;
GRANT SELECT ON public.product_categories TO app_definer;
CREATE POLICY product_categories_definer_tenant ON public.product_categories FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.products TO app_definer;
CREATE POLICY products_definer_tenant ON public.products FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.customers TO app_definer;
CREATE POLICY customers_definer_tenant ON public.customers FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.invoices TO app_definer;
CREATE POLICY invoices_definer_tenant ON public.invoices FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.invoice_items TO app_definer;
CREATE POLICY invoice_items_definer_tenant ON public.invoice_items FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.inventory_events TO app_definer;
CREATE POLICY inventory_events_definer_tenant ON public.inventory_events FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.analytics_settings TO app_definer;
CREATE POLICY analytics_settings_definer_tenant ON public.analytics_settings FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.job_runs TO app_definer;
CREATE POLICY job_runs_definer_tenant ON public.job_runs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_affinity_rules TO app_definer;
CREATE POLICY product_affinity_rules_definer_tenant ON public.product_affinity_rules FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.events_calendar TO app_definer;
CREATE POLICY events_calendar_definer_tenant ON public.events_calendar FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.messaging_settings TO app_definer;
CREATE POLICY messaging_settings_definer_tenant ON public.messaging_settings FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.campaigns TO app_definer;
CREATE POLICY campaigns_definer_tenant ON public.campaigns FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.campaign_assignments TO app_definer;
CREATE POLICY campaign_assignments_definer_tenant ON public.campaign_assignments FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.campaign_logs TO app_definer;
CREATE POLICY campaign_logs_definer_tenant ON public.campaign_logs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON public.action_outcome_logs TO app_definer;
CREATE POLICY action_outcome_logs_definer_tenant ON public.action_outcome_logs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
GRANT EXECUTE ON FUNCTION public.customer_rfm(date), public.market_basket_rules(date) TO app_definer;

-- ---------------------------------------------------------------------------
-- F10: job ledger and derived rules are read-only for tenants
-- ---------------------------------------------------------------------------
DROP POLICY job_runs_tenant_insert ON public.job_runs;
DROP POLICY job_runs_tenant_update ON public.job_runs;
DROP POLICY job_runs_tenant_delete ON public.job_runs;
DROP POLICY product_affinity_rules_tenant_insert ON public.product_affinity_rules;
DROP POLICY product_affinity_rules_tenant_update ON public.product_affinity_rules;
DROP POLICY product_affinity_rules_tenant_delete ON public.product_affinity_rules;
REVOKE INSERT, UPDATE, DELETE ON public.job_runs, public.product_affinity_rules FROM authenticated;

-- ---------------------------------------------------------------------------
-- H-01: messaging settings are owner-only, inside platform bounds
-- ---------------------------------------------------------------------------
DROP POLICY messaging_settings_tenant_insert ON public.messaging_settings;
DROP POLICY messaging_settings_tenant_update ON public.messaging_settings;
CREATE POLICY messaging_settings_owner_insert ON public.messaging_settings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY messaging_settings_owner_update ON public.messaging_settings FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
ALTER TABLE public.messaging_settings
  ADD CONSTRAINT messaging_settings_platform_bounds CHECK (
        high_risk_threshold <= 80
    AND bulk_audience_threshold <= 1000
    AND max_discount_pct <= 50
    AND large_discount_pct <= 30
    AND large_discount_pct <= max_discount_pct
    AND daily_message_cap <= 5
    AND min_group_size >= 10);

-- ---------------------------------------------------------------------------
-- H-02: normalised fake-urgency / scarcity / social-proof detection
-- ---------------------------------------------------------------------------
CREATE FUNCTION app.normalize_message(p text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT lower(btrim(regexp_replace(
           translate(
             regexp_replace(normalize(coalesce(p, ''), NFKC),
                            '[\u200B-\u200F\u202A-\u202E\u2066-\u2069\u0640\u064B-\u065F\u0670\uFEFF]', '', 'g'),
             'يكۀةأإٱ۰۱۲۳۴۵۶۷۸۹٠١٢٣٤٥٦٧٨٩',
             'یکههااا01234567890123456789'),
           '\s+', ' ', 'g')))
$$;

-- Which claim categories a message makes: deadline | scarcity | social_proof.
CREATE FUNCTION app.message_claims(p text) RETURNS text[]
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  WITH m AS (SELECT app.normalize_message(p) AS t)
  SELECT array_remove(ARRAY[
    CASE WHEN t ~ '(فقط ?تا|تا پایان (امروز|امشب|هفته)|تا امشب|آخرین (فرصت|روز|ساعت|مهلت)|فرصت (را |رو )?از دست ند|فرصت محدود|زمان محدود|عجله کن|فقط امروز|همین (امروز|امشب|الان|حالا)|دیگه? تکرار نمی|تکرار نمیشه|قیمت (از )?فردا|به زودی تموم|تموم میشه|تمام میشود|[0-9]+ ?(ساعت|دقیقه|روز|ثانیه) ?(دیگه?|مونده|مانده|باقی)|last chance|only today|today only|ends (today|tonight|soon)|hurry|limited time|expires (today|tonight|soon))'
         THEN 'deadline' END,
    CASE WHEN t ~ '(فقط [0-9]+ ?(عدد|تا|دانه|جفت|بسته|نفر|جا) ?(مونده|مانده|باقی|دیگه?)|تعداد محدود|موجودی محدود|ظرفیت محدود|در حال اتمام|رو به اتمام|only [0-9]+ left|limited stock|almost gone|selling fast)'
         THEN 'scarcity' END,
    CASE WHEN t ~ '([0-9]+ ?نفر.{0,25}(در حال|همین|الان|حالا|خرید|میخرند|خریدند|مشاهده|میبینند)|تایمر|شمارش معکوس|countdown|[0-9]+ (people|others) (are )?(viewing|buying|watching))'
         THEN 'social_proof' END
  ], NULL)
  FROM m
$$;

-- Returns NULL when acceptable, otherwise the refusal reason.
--   social proof / timers : always refused (cannot be backed by our data)
--   scarcity              : always refused (no verified stock link yet)
--   deadline              : refused unless a real future calendar event backs it
CREATE OR REPLACE FUNCTION public.validate_campaign_message(p_message text, p_has_future_event boolean)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  WITH c AS (SELECT app.message_claims(p_message) AS claims)
  SELECT CASE
    WHEN 'social_proof' = ANY (claims) THEN 'fake_social_proof_or_timer'
    WHEN 'scarcity' = ANY (claims) THEN 'unverifiable_scarcity_claim'
    WHEN 'deadline' = ANY (claims) AND NOT coalesce(p_has_future_event, false) THEN 'deadline_without_calendar_event'
  END
  FROM c
$$;
REVOKE ALL ON FUNCTION app.normalize_message(text), app.message_claims(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.normalize_message(text), app.message_claims(text) TO authenticated, app_definer;
GRANT EXECUTE ON FUNCTION public.validate_campaign_message(text, boolean) TO app_definer;

-- ---------------------------------------------------------------------------
-- F3: budget and success KPI are frozen after submission too
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.enforce_campaign_workflow() RETURNS trigger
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
       NEW.calendar_event_id IS DISTINCT FROM OLD.calendar_event_id OR NEW.is_sensitive IS DISTINCT FROM OLD.is_sensitive OR
       NEW.budget IS DISTINCT FROM OLD.budget OR NEW.success_kpi IS DISTINCT FROM OLD.success_kpi)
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

-- ---------------------------------------------------------------------------
-- M-01: dated workflow variants move to schema app (app_worker only);
-- user-callable wrappers use server time.
-- ---------------------------------------------------------------------------
DROP FUNCTION public.submit_campaign(uuid, date);
CREATE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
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

  -- Budget: the expected message cost must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost > c.budget THEN
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget);
  END IF;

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
$$;

ALTER FUNCTION public.dispatch_campaign(uuid, timestamptz) SET SCHEMA app;
ALTER FUNCTION app.dispatch_campaign(uuid, timestamptz) RENAME TO dispatch_campaign_at;
ALTER FUNCTION public.measure_campaign(uuid, date) SET SCHEMA app;
ALTER FUNCTION app.measure_campaign(uuid, date) RENAME TO measure_campaign_at;

CREATE FUNCTION public.submit_campaign(p_campaign_id uuid)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.submit_campaign_at(p_campaign_id, (now() AT TIME ZONE 'Asia/Tehran')::date)
$$;

-- Starting delivery is an owner decision (H-01); staff cannot dispatch.
CREATE FUNCTION public.dispatch_campaign(p_campaign_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only a human owner of the seller can start sending' USING ERRCODE = '42501';
  END IF;
  RETURN app.dispatch_campaign_at(p_campaign_id, now());
END
$$;

CREATE FUNCTION public.measure_campaign(p_campaign_id uuid)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.measure_campaign_at(p_campaign_id, (now() AT TIME ZONE 'Asia/Tehran')::date)
$$;

CREATE OR REPLACE FUNCTION public.decide_campaign(p_campaign_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  c        public.campaigns%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR v_user IS NULL THEN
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

-- ---------------------------------------------------------------------------
-- C-01: outbox and job functions are for app_worker only; dead-letter on
-- expired final lease.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(),
                                          p_lease_seconds integer DEFAULT 300)
RETURNS TABLE (log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text,
               message text, attempt integer, idempotency_key text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

ALTER FUNCTION public.refresh_product_affinity_rules(date) SECURITY DEFINER;

-- ---------------------------------------------------------------------------
-- Ownership: every tenant workflow function is owned by app_definer
-- (CREATE on the schema is needed only for the ownership change itself).
-- ---------------------------------------------------------------------------
GRANT CREATE ON SCHEMA public, app TO app_definer;
ALTER FUNCTION app.submit_campaign_at(uuid, date) OWNER TO app_definer;
ALTER FUNCTION app.dispatch_campaign_at(uuid, timestamptz) OWNER TO app_definer;
ALTER FUNCTION app.measure_campaign_at(uuid, date) OWNER TO app_definer;
ALTER FUNCTION public.submit_campaign(uuid) OWNER TO app_definer;
ALTER FUNCTION public.dispatch_campaign(uuid) OWNER TO app_definer;
ALTER FUNCTION public.measure_campaign(uuid) OWNER TO app_definer;
ALTER FUNCTION public.decide_campaign(uuid, boolean, text) OWNER TO app_definer;
ALTER FUNCTION public.reopen_campaign(uuid) OWNER TO app_definer;
ALTER FUNCTION public.claim_outbox_batch(integer, timestamptz, integer) OWNER TO app_definer;
ALTER FUNCTION public.report_send_result(uuid, boolean, text, text, text, timestamptz) OWNER TO app_definer;
ALTER FUNCTION public.refresh_product_affinity_rules(date) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public, app FROM app_definer;

-- Execute rights
REVOKE ALL ON FUNCTION app.submit_campaign_at(uuid, date), app.dispatch_campaign_at(uuid, timestamptz),
                       app.measure_campaign_at(uuid, date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app.submit_campaign_at(uuid, date), app.dispatch_campaign_at(uuid, timestamptz),
                          app.measure_campaign_at(uuid, date) TO app_worker;
REVOKE ALL ON FUNCTION public.submit_campaign(uuid), public.dispatch_campaign(uuid), public.measure_campaign(uuid)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_campaign(uuid), public.dispatch_campaign(uuid), public.measure_campaign(uuid)
  TO authenticated;
REVOKE ALL ON FUNCTION public.claim_outbox_batch(integer, timestamptz, integer),
                       public.report_send_result(uuid, boolean, text, text, text, timestamptz),
                       public.refresh_product_affinity_rules(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_outbox_batch(integer, timestamptz, integer),
                          public.report_send_result(uuid, boolean, text, text, text, timestamptz),
                          public.refresh_product_affinity_rules(date) TO app_worker;

-- +migrate Down

-- Ownership back to the migrating user
ALTER FUNCTION public.refresh_product_affinity_rules(date) OWNER TO CURRENT_USER;
ALTER FUNCTION public.refresh_product_affinity_rules(date) SECURITY INVOKER;
ALTER FUNCTION public.report_send_result(uuid, boolean, text, text, text, timestamptz) OWNER TO CURRENT_USER;
ALTER FUNCTION public.claim_outbox_batch(integer, timestamptz, integer) OWNER TO CURRENT_USER;
ALTER FUNCTION public.reopen_campaign(uuid) OWNER TO CURRENT_USER;
ALTER FUNCTION public.decide_campaign(uuid, boolean, text) OWNER TO CURRENT_USER;
REVOKE ALL ON FUNCTION public.claim_outbox_batch(integer, timestamptz, integer),
                       public.report_send_result(uuid, boolean, text, text, text, timestamptz),
                       public.refresh_product_affinity_rules(date) FROM app_worker;
GRANT EXECUTE ON FUNCTION public.claim_outbox_batch(integer, timestamptz, integer),
                          public.report_send_result(uuid, boolean, text, text, text, timestamptz),
                          public.refresh_product_affinity_rules(date) TO authenticated;

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(),
                                          p_lease_seconds integer DEFAULT 300)
RETURNS TABLE (log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text,
               message text, attempt integer, idempotency_key text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

CREATE OR REPLACE FUNCTION public.decide_campaign(p_campaign_id uuid, p_approve boolean, p_note text DEFAULT NULL)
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

DROP FUNCTION public.measure_campaign(uuid);
DROP FUNCTION public.dispatch_campaign(uuid);
DROP FUNCTION public.submit_campaign(uuid);
DROP FUNCTION app.submit_campaign_at(uuid, date);
ALTER FUNCTION app.measure_campaign_at(uuid, date) OWNER TO CURRENT_USER;
ALTER FUNCTION app.measure_campaign_at(uuid, date) RENAME TO measure_campaign;
ALTER FUNCTION app.measure_campaign(uuid, date) SET SCHEMA public;
ALTER FUNCTION app.dispatch_campaign_at(uuid, timestamptz) OWNER TO CURRENT_USER;
ALTER FUNCTION app.dispatch_campaign_at(uuid, timestamptz) RENAME TO dispatch_campaign;
ALTER FUNCTION app.dispatch_campaign(uuid, timestamptz) SET SCHEMA public;
REVOKE ALL ON FUNCTION public.dispatch_campaign(uuid, timestamptz), public.measure_campaign(uuid, date) FROM app_worker;
GRANT EXECUTE ON FUNCTION public.dispatch_campaign(uuid, timestamptz), public.measure_campaign(uuid, date) TO authenticated;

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
REVOKE ALL ON FUNCTION public.submit_campaign(uuid, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_campaign(uuid, date) TO authenticated;

CREATE OR REPLACE FUNCTION app.enforce_campaign_workflow() RETURNS trigger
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

CREATE OR REPLACE FUNCTION public.validate_campaign_message(p_message text, p_has_future_event boolean)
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
REVOKE ALL ON FUNCTION public.validate_campaign_message(text, boolean) FROM app_definer;
DROP FUNCTION app.message_claims(text);
DROP FUNCTION app.normalize_message(text);

ALTER TABLE public.messaging_settings DROP CONSTRAINT messaging_settings_platform_bounds;
DROP POLICY messaging_settings_owner_update ON public.messaging_settings;
DROP POLICY messaging_settings_owner_insert ON public.messaging_settings;
CREATE POLICY messaging_settings_tenant_insert ON public.messaging_settings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY messaging_settings_tenant_update ON public.messaging_settings FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));

GRANT INSERT, UPDATE, DELETE ON public.job_runs, public.product_affinity_rules TO authenticated;
CREATE POLICY job_runs_tenant_insert ON public.job_runs FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY job_runs_tenant_update ON public.job_runs FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY job_runs_tenant_delete ON public.job_runs FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_affinity_rules_tenant_insert ON public.product_affinity_rules FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_affinity_rules_tenant_update ON public.product_affinity_rules FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_affinity_rules_tenant_delete ON public.product_affinity_rules FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));

REVOKE ALL ON FUNCTION public.customer_rfm(date), public.market_basket_rules(date) FROM app_definer;
DROP POLICY action_outcome_logs_definer_tenant ON public.action_outcome_logs;
REVOKE ALL ON public.action_outcome_logs FROM app_definer;
DROP POLICY campaign_logs_definer_tenant ON public.campaign_logs;
REVOKE ALL ON public.campaign_logs FROM app_definer;
DROP POLICY campaign_assignments_definer_tenant ON public.campaign_assignments;
REVOKE ALL ON public.campaign_assignments FROM app_definer;
DROP POLICY campaigns_definer_tenant ON public.campaigns;
REVOKE ALL ON public.campaigns FROM app_definer;
DROP POLICY messaging_settings_definer_tenant ON public.messaging_settings;
REVOKE ALL ON public.messaging_settings FROM app_definer;
DROP POLICY events_calendar_definer_tenant ON public.events_calendar;
REVOKE ALL ON public.events_calendar FROM app_definer;
DROP POLICY product_affinity_rules_definer_tenant ON public.product_affinity_rules;
REVOKE ALL ON public.product_affinity_rules FROM app_definer;
DROP POLICY job_runs_definer_tenant ON public.job_runs;
REVOKE ALL ON public.job_runs FROM app_definer;
DROP POLICY analytics_settings_definer_tenant ON public.analytics_settings;
REVOKE ALL ON public.analytics_settings FROM app_definer;
DROP POLICY inventory_events_definer_tenant ON public.inventory_events;
REVOKE ALL ON public.inventory_events FROM app_definer;
DROP POLICY invoice_items_definer_tenant ON public.invoice_items;
REVOKE ALL ON public.invoice_items FROM app_definer;
DROP POLICY invoices_definer_tenant ON public.invoices;
REVOKE ALL ON public.invoices FROM app_definer;
DROP POLICY customers_definer_tenant ON public.customers;
REVOKE ALL ON public.customers FROM app_definer;
DROP POLICY products_definer_tenant ON public.products;
REVOKE ALL ON public.products FROM app_definer;
DROP POLICY product_categories_definer_tenant ON public.product_categories;
REVOKE ALL ON public.product_categories FROM app_definer;
REVOKE ALL ON public.v_valid_invoices FROM app_definer;
DROP POLICY sellers_definer_own ON public.sellers;
REVOKE ALL ON public.sellers FROM app_definer;
REVOKE ALL ON FUNCTION app.require_seller(), app.campaign_bucket(uuid, uuid) FROM app_definer;

CREATE OR REPLACE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(auth.jwt() ->> 'seller_id', '')::uuid
$$;
DROP FUNCTION app.current_seller_role();
DROP FUNCTION app.current_user_id();
DROP FUNCTION app.current_claims();
REVOKE ALL ON FUNCTION app.current_seller_id() FROM app_definer, app_worker;
REVOKE USAGE ON SCHEMA public, app FROM app_definer, app_worker;
-- Roles app_definer / app_worker are cluster-wide and left in place (they own nothing now).
