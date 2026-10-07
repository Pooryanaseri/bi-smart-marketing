-- =============================================================================
-- 20261005000036_uplift_self_correction
-- Phase 4 (part 5): uplift analysis and self-correction (PDF §15 learning loop:
-- compare with the expectation and the control group, never repeat a failure
-- blindly, correct the parameter; §21 uplift; GR-06 incremental profit only;
-- GR-07 the owner decides).
--
-- app.uplift_cells(as_of)  one row per treated / control customer of every
--   started campaign: stratifiers (objective, incentive, channel, segment at
--   assignment, churn band of the model prediction before the start) and the
--   outcome in the attribution window (valid completed invoices, GR-08).
-- public.uplift_analysis(as_of, dimension)  uplift per stratum, only from
--   campaigns whose window is complete: conversion uplift (pp) and net-profit
--   uplift per treated customer, each a weighted mean of within-campaign
--   treatment − control differences (weights n_t·n_c/(n_t+n_c), so a campaign
--   with another control share or season does not bias the pool), 95% CI,
--   minus the message cost; verdict profitable (net and conversion uplift both
--   significantly > 0) / unprofitable (net significantly < 0) / uncertain /
--   insufficient.
-- public.expectation_vs_realized(as_of)  per measured incentive campaign the
--   gate's expected ΔNetProfit and assumed uplift vs what was measured.
-- uplift_corrections + public.propose_corrections(as_of) (worker) +
--   public.decide_correction (owner): (a) when incentive campaigns' measured
--   uplift is significantly below the unproven-uplift cap, propose lowering
--   the cap to the upper bound; (b) when an objective × segment stratum is
--   significantly unprofitable, propose suppressing it for 90 days. Nothing
--   changes until the owner approves; every step is audited.
-- app.submit_campaign_at: customers of a suppressed objective × segment are
--   excluded with reason 'uplift_suppressed' (the suggestion path goes through
--   the same gate).
-- Down: refused while corrections exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

/** Outcome rows of every started campaign (treatment and control). RLS: the caller's seller. */
CREATE FUNCTION app.uplift_cells(p_as_of date)
RETURNS TABLE (campaign_id uuid, objective text, incentive text, channel text, starts_at timestamptz, complete boolean,
               group_name text, segment text, churn_band text, converted integer, net_profit numeric, msg_cost numeric)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH cfg AS (
    SELECT app.day_start(p_as_of) AS cutoff,
           coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m), 100) AS sms,
           coalesce((SELECT m.cost_per_message_email FROM public.messaging_settings m), 20) AS email,
           coalesce((SELECT m.cost_per_message_push FROM public.messaging_settings m), 0) AS push
  )
  SELECT c.id, c.objective, c.incentive_type, c.channel, c.starts_at,
         c.starts_at + make_interval(days => c.attribution_window_days) <= cfg.cutoff,
         a.group_name, a.segment,
         coalesce((SELECT CASE WHEN p.probability >= 0.7 THEN 'high' WHEN p.probability >= 0.3 THEN 'medium' ELSE 'low' END
                     FROM public.ml_predictions p
                    WHERE p.seller_id = a.seller_id AND p.customer_id = a.customer_id AND p.model_key = 'churn_logreg'
                      AND p.as_of <= (c.starts_at AT TIME ZONE app.business_tz())::date
                    ORDER BY p.as_of DESC LIMIT 1), 'unknown'),
         CASE WHEN fut.n > 0 THEN 1 ELSE 0 END, fut.profit,
         CASE c.channel WHEN 'sms' THEN cfg.sms WHEN 'email' THEN cfg.email ELSE cfg.push END
  FROM public.campaigns c
  JOIN public.campaign_assignments a ON a.seller_id = c.seller_id AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
  CROSS JOIN cfg
  CROSS JOIN LATERAL (
    SELECT count(*) AS n, coalesce(sum(i.net_profit), 0) AS profit FROM public.v_valid_invoices i
     WHERE i.seller_id = a.seller_id AND i.customer_id = a.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.starts_at
       AND i.purchased_at < least(c.starts_at + make_interval(days => c.attribution_window_days), cfg.cutoff)) fut
  WHERE c.starts_at IS NOT NULL AND c.starts_at < cfg.cutoff AND c.status IN ('running', 'completed', 'measured')
$$;

CREATE FUNCTION app.require_uplift_dimension(p_dimension text)
RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
BEGIN
  IF p_dimension IS NULL OR p_dimension NOT IN ('overall', 'segment', 'objective', 'incentive', 'incentive_any', 'channel', 'churn_band', 'objective_segment') THEN
    RAISE EXCEPTION 'dimension is one of overall, segment, objective, incentive, incentive_any, channel, churn_band, objective_segment' USING ERRCODE = '22023';
  END IF;
  RETURN p_dimension;
END
$$;

/**
 * Uplift per stratum from campaigns with a complete window. Within each campaign: treatment − control
 * (conversion rate; mean net profit). Pooled with weights w = n_t·n_c / (n_t + n_c);
 * SE = sqrt(Σ w²·var) / Σw. net = profit uplift − message cost per treated customer.
 */
CREATE FUNCTION public.uplift_analysis(p_as_of date, p_dimension text DEFAULT 'overall')
RETURNS TABLE (dimension text, stratum text, campaigns integer, treated integer, control integer, conv_treated numeric, conv_control numeric,
               uplift_pp numeric, uplift_pp_lo numeric, uplift_pp_hi numeric, profit_uplift numeric, profit_uplift_lo numeric,
               profit_uplift_hi numeric, cost_per_treated numeric, net_per_treated numeric, net_lo numeric, net_hi numeric,
               verdict text, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH cfg AS (
    SELECT coalesce((SELECT m.min_group_size FROM public.messaging_settings m), 10) AS min_n, app.require_uplift_dimension(p_dimension) AS dim
  ), s AS (
    SELECT CASE cfg.dim WHEN 'overall' THEN 'all' WHEN 'segment' THEN u.segment WHEN 'objective' THEN u.objective
                        WHEN 'incentive' THEN u.incentive WHEN 'incentive_any' THEN CASE WHEN u.incentive = 'none' THEN 'none' ELSE 'with_incentive' END
                        WHEN 'channel' THEN u.channel WHEN 'churn_band' THEN u.churn_band
                        ELSE u.objective || ' / ' || u.segment END AS stratum, u.*
    FROM app.uplift_cells(p_as_of) u CROSS JOIN cfg WHERE u.complete
  ), per AS (
    SELECT s.stratum, s.campaign_id,
           count(*) FILTER (WHERE s.group_name = 'treatment')::numeric AS nt,
           count(*) FILTER (WHERE s.group_name = 'control')::numeric AS nc,
           avg(s.converted) FILTER (WHERE s.group_name = 'treatment') AS pt,
           avg(s.converted) FILTER (WHERE s.group_name = 'control') AS pc,
           avg(s.net_profit) FILTER (WHERE s.group_name = 'treatment') AS mt,
           avg(s.net_profit) FILTER (WHERE s.group_name = 'control') AS mc,
           coalesce(var_samp(s.net_profit) FILTER (WHERE s.group_name = 'treatment'), 0) AS vt,
           coalesce(var_samp(s.net_profit) FILTER (WHERE s.group_name = 'control'), 0) AS vc,
           max(s.msg_cost) AS cost
    FROM s GROUP BY 1, 2
  ), w AS (
    SELECT per.*, per.nt * per.nc / (per.nt + per.nc) AS w FROM per WHERE per.nt > 0 AND per.nc > 0
  ), agg AS (
    SELECT w.stratum, count(*) AS k, sum(w.nt) AS nt, sum(w.nc) AS nc, sum(w.w) AS sw,
           sum(w.w * (w.pt - w.pc)) / sum(w.w) AS d_conv,
           sqrt(sum(w.w * w.w * (w.pt * (1 - w.pt) / w.nt + w.pc * (1 - w.pc) / w.nc))) / sum(w.w) AS se_conv,
           sum(w.w * (w.mt - w.mc)) / sum(w.w) AS d_profit,
           sqrt(sum(w.w * w.w * (w.vt / w.nt + w.vc / w.nc))) / sum(w.w) AS se_profit,
           sum(w.w * w.cost) / sum(w.w) AS cost,
           sum(w.pt * w.nt) / sum(w.nt) AS raw_pt, sum(w.pc * w.nc) / sum(w.nc) AS raw_pc,
           jsonb_agg(jsonb_build_object('campaign_id', w.campaign_id, 'treated', w.nt, 'control', w.nc,
                     'conv_t', round(w.pt, 4), 'conv_c', round(w.pc, 4), 'mean_profit_t', round(w.mt, 0), 'mean_profit_c', round(w.mc, 0))) AS per_campaign
    FROM w GROUP BY 1
  )
  SELECT cfg.dim, agg.stratum, agg.k::integer, agg.nt::integer, agg.nc::integer, round(agg.raw_pt, 4), round(agg.raw_pc, 4),
         round(100 * agg.d_conv, 2), round(100 * (agg.d_conv - 1.96 * agg.se_conv), 2), round(100 * (agg.d_conv + 1.96 * agg.se_conv), 2),
         round(agg.d_profit, 0), round(agg.d_profit - 1.96 * agg.se_profit, 0), round(agg.d_profit + 1.96 * agg.se_profit, 0),
         round(agg.cost, 0), round(agg.d_profit - agg.cost, 0),
         round(agg.d_profit - agg.cost - 1.96 * agg.se_profit, 0), round(agg.d_profit - agg.cost + 1.96 * agg.se_profit, 0),
         CASE WHEN agg.nt < cfg.min_n OR agg.nc < cfg.min_n THEN 'insufficient'
              -- profit is skewed and zero-inflated: "profitable" also needs the conversion uplift itself to be significant
              WHEN agg.d_profit - agg.cost - 1.96 * agg.se_profit > 0 AND agg.d_conv - 1.96 * agg.se_conv > 0 THEN 'profitable'
              WHEN agg.d_profit - agg.cost + 1.96 * agg.se_profit < 0 THEN 'unprofitable'
              ELSE 'uncertain' END,
         jsonb_build_object('method', 'within-campaign treatment − control, pooled with weights n_t·n_c/(n_t+n_c); 95% CI; intent-to-treat',
                            'outcome', 'valid completed invoices in each campaign''s attribution window (GR-08); net profit after discount and wallet',
                            'only_complete_windows', true, 'min_group_size', cfg.min_n,
                            'verdict', 'profitable = net lower bound > 0 AND conversion uplift lower bound > 0; unprofitable = net upper bound < 0; else uncertain',
                            'cost', 'message cost per treated customer of the channel (wallet credit spent in the window is already in net profit)',
                            'campaigns', agg.per_campaign)
  FROM agg CROSS JOIN cfg
  ORDER BY agg.nt DESC, agg.stratum
$$;

/** Measured incentive campaigns: what the GR-06 gate expected vs what the control group comparison measured. */
CREATE FUNCTION public.expectation_vs_realized(p_as_of date)
RETURNS TABLE (campaign_id uuid, name text, incentive text, starts_at timestamptz, assumed_uplift_pp numeric, realized_uplift_pp numeric,
               expected_delta numeric, realized_delta numeric, outcome text, treated integer, control integer)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT c.id, c.name, c.incentive_type, c.starts_at,
         (c.risk -> 'incentive_estimate' ->> 'expected_uplift_pp')::numeric,
         round(100 * ((o.evidence -> 'treatment' ->> 'conversion_rate')::numeric - (o.evidence -> 'control' ->> 'conversion_rate')::numeric), 2),
         (c.risk -> 'incentive_estimate' ->> 'expected_delta_net_profit')::numeric,
         (o.evidence ->> 'delta_net_profit')::numeric, o.outcome,
         (o.evidence -> 'treatment' ->> 'customers')::integer, (o.evidence -> 'control' ->> 'customers')::integer
  FROM public.campaigns c
  JOIN public.action_outcome_logs o ON o.seller_id = c.seller_id AND o.action_type = 'campaign' AND o.action_id = c.id
  WHERE c.status = 'measured' AND c.incentive_type <> 'none' AND c.risk -> 'incentive_estimate' IS NOT NULL
    AND c.starts_at < app.day_start(p_as_of)
  ORDER BY c.starts_at DESC
$$;

CREATE TABLE public.uplift_corrections (
  id             uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  as_of          date NOT NULL,
  kind           text NOT NULL CHECK (kind IN ('uplift_cap', 'suppress_stratum')),
  stratum        jsonb NOT NULL DEFAULT '{}'::jsonb,
  current_value  numeric,
  proposed_value numeric,
  evidence       jsonb NOT NULL,
  status         text NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'applied', 'rejected')),
  valid_until    date,
  decided_by     uuid,
  decided_at     timestamptz,
  decision_note  text,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT uplift_corrections_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT uplift_corrections_suppression_stratum CHECK (kind <> 'suppress_stratum' OR (stratum ? 'objective' AND stratum ? 'segment'))
);
-- one open proposal per kind and stratum
CREATE UNIQUE INDEX uplift_corrections_one_open ON public.uplift_corrections (seller_id, kind, stratum) WHERE status = 'proposed';
CREATE INDEX idx_uplift_corrections_seller_created ON public.uplift_corrections (seller_id, created_at DESC);
CREATE INDEX idx_uplift_corrections_active ON public.uplift_corrections (seller_id, kind, valid_until) WHERE status = 'applied';
ALTER TABLE public.uplift_corrections ENABLE ROW LEVEL SECURITY;
CREATE POLICY uplift_corrections_tenant_select ON public.uplift_corrections FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY uplift_corrections_definer_tenant ON public.uplift_corrections FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER uplift_corrections_enforce_seller_id BEFORE INSERT OR UPDATE ON public.uplift_corrections FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER uplift_corrections_audit AFTER INSERT OR UPDATE ON public.uplift_corrections
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('uplift_correction', 'seller_id', 'kind,stratum,current_value,proposed_value,status,valid_until,decision_note');
REVOKE ALL ON public.uplift_corrections FROM anon, authenticated;
GRANT SELECT ON public.uplift_corrections TO authenticated;
GRANT SELECT, INSERT ON public.uplift_corrections TO app_definer;
GRANT UPDATE (status, valid_until, decided_by, decided_at, decision_note) ON public.uplift_corrections TO app_definer;
GRANT UPDATE (unproven_uplift_cap_pp) ON public.messaging_settings TO app_definer;

/** Is this objective × segment suppressed by an approved correction on p_day? */
CREATE FUNCTION app.uplift_suppressed(p_seller uuid, p_objective text, p_segment text, p_day date)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.uplift_corrections u
                  WHERE u.seller_id = p_seller AND u.kind = 'suppress_stratum' AND u.status = 'applied'
                    AND u.stratum ->> 'objective' = p_objective AND u.stratum ->> 'segment' = p_segment AND u.valid_until > p_day)
$$;

/**
 * Worker: proposes corrections from the measured evidence. Nothing is changed until the owner approves.
 * (a) uplift_cap: pooled conversion uplift of incentive campaigns (dimension incentive_any) whose 95% upper bound
 *     is below the unproven-uplift cap -> lower the cap to that bound (floor, at least 0).
 * (b) suppress_stratum: an objective × segment that is significantly unprofitable -> suppress it for 90 days.
 * Skips what is already proposed or in force. Idempotent.
 */
CREATE FUNCTION public.propose_corrections(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_cap    numeric := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m WHERE m.seller_id = v_seller), 10);
  r        record;
  v_cap_n  integer := 0;
  v_sup_n  integer := 0;
BEGIN
  SELECT * INTO r FROM public.uplift_analysis(p_as_of, 'incentive_any') ua WHERE ua.stratum = 'with_incentive';
  IF FOUND AND r.verdict <> 'insufficient' AND r.uplift_pp_hi < v_cap
     AND NOT EXISTS (SELECT 1 FROM public.uplift_corrections WHERE seller_id = v_seller AND kind = 'uplift_cap' AND status = 'proposed') THEN
    INSERT INTO public.uplift_corrections (seller_id, as_of, kind, current_value, proposed_value, evidence)
    VALUES (v_seller, p_as_of, 'uplift_cap', v_cap, greatest(0, floor(r.uplift_pp_hi)),
            jsonb_build_object('rule', 'measured uplift of incentive campaigns: 95% upper bound below the unproven cap -> the cap is too optimistic',
                               'uplift_pp', r.uplift_pp, 'uplift_pp_lo', r.uplift_pp_lo, 'uplift_pp_hi', r.uplift_pp_hi,
                               'campaigns', r.campaigns, 'treated', r.treated, 'control', r.control));
    v_cap_n := 1;
  END IF;
  FOR r IN SELECT * FROM public.uplift_analysis(p_as_of, 'objective_segment') ua WHERE ua.verdict = 'unprofitable' LOOP
    IF NOT EXISTS (SELECT 1 FROM public.uplift_corrections u WHERE u.seller_id = v_seller AND u.kind = 'suppress_stratum'
                     AND u.stratum ->> 'objective' = split_part(r.stratum, ' / ', 1) AND u.stratum ->> 'segment' = split_part(r.stratum, ' / ', 2)
                     AND (u.status = 'proposed' OR (u.status = 'applied' AND u.valid_until > p_as_of))) THEN
      INSERT INTO public.uplift_corrections (seller_id, as_of, kind, stratum, current_value, proposed_value, evidence)
      VALUES (v_seller, p_as_of, 'suppress_stratum',
              jsonb_build_object('objective', split_part(r.stratum, ' / ', 1), 'segment', split_part(r.stratum, ' / ', 2)),
              r.net_per_treated, 90,
              jsonb_build_object('rule', 'net profit per treated customer significantly below 0 (95% upper bound < 0): do not repeat it blindly (PDF §15)',
                                 'net_per_treated', r.net_per_treated, 'net_lo', r.net_lo, 'net_hi', r.net_hi, 'uplift_pp', r.uplift_pp,
                                 'campaigns', r.campaigns, 'treated', r.treated, 'control', r.control));
      v_sup_n := v_sup_n + 1;
    END IF;
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'cap_proposals', v_cap_n, 'suppression_proposals', v_sup_n);
END
$$;

/** The owner applies or rejects a proposed correction (a rejection needs a reason). A suppression lasts 90 days. */
CREATE FUNCTION public.decide_correction(p_correction_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  k        public.uplift_corrections%ROWTYPE;
  v_n      integer;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR v_user IS NULL THEN
    RAISE EXCEPTION 'only a human owner of the seller decides on corrections' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO k FROM public.uplift_corrections WHERE id = p_correction_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'correction not found' USING ERRCODE = 'P0002'; END IF;
  IF k.status <> 'proposed' THEN RAISE EXCEPTION 'correction is %', k.status USING ERRCODE = '55000'; END IF;
  IF NOT p_approve AND coalesce(btrim(p_note), '') = '' THEN RAISE EXCEPTION 'a rejection needs a reason' USING ERRCODE = '22023'; END IF;
  IF p_approve AND k.kind = 'uplift_cap' THEN
    UPDATE public.messaging_settings SET unproven_uplift_cap_pp = k.proposed_value WHERE seller_id = v_seller;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 THEN RAISE EXCEPTION 'no messaging settings to correct' USING ERRCODE = '55000'; END IF;
  END IF;
  UPDATE public.uplift_corrections
     SET status = CASE WHEN p_approve THEN 'applied' ELSE 'rejected' END,
         valid_until = CASE WHEN p_approve AND k.kind = 'suppress_stratum' THEN (now() AT TIME ZONE app.business_tz())::date + k.proposed_value::integer END,
         decided_by = v_user, decided_at = now(), decision_note = p_note
   WHERE id = k.id;
  RETURN jsonb_build_object('correction_id', k.id, 'status', CASE WHEN p_approve THEN 'applied' ELSE 'rejected' END);
END
$$;

REVOKE ALL ON FUNCTION app.uplift_cells(date), app.uplift_suppressed(uuid, text, text, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.uplift_cells(date) TO authenticated, app_definer;
GRANT EXECUTE ON FUNCTION app.uplift_suppressed(uuid, text, text, date) TO app_definer;
REVOKE ALL ON FUNCTION public.uplift_analysis(date, text), public.expectation_vs_realized(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.uplift_analysis(date, text), public.expectation_vs_realized(date) TO authenticated, app_definer;
REVOKE ALL ON FUNCTION public.propose_corrections(date), public.decide_correction(uuid, boolean, text) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.propose_corrections(date) OWNER TO app_definer;
ALTER FUNCTION public.decide_correction(uuid, boolean, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.propose_corrections(date) TO app_worker;
GRANT EXECUTE ON FUNCTION public.decide_correction(uuid, boolean, text) TO authenticated;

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
      -- self-correction (migration 0036): an objective × segment the owner suppressed after it measured unprofitable
      WHEN app.uplift_suppressed(v_seller, c.objective, r.segment, p_as_of) THEN 'uplift_suppressed'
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

  -- Budget: the expected message cost (plus, for a wallet credit, the most that can be
  -- credited: every treated customer) must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost + v_t * coalesce(c.incentive_wallet_amount, 0) > c.budget THEN   -- amount is NULL unless a wallet credit
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget,
      'wallet_exposure', CASE WHEN c.incentive_type = 'wallet_credit' THEN v_t * c.incentive_wallet_amount END);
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

  -- GR-06 for a wallet credit (migration 0024). Same evidence rule as a discount
  -- (app.incentive_uplift_evidence over measured wallet campaigns, else the
  -- asserted value capped). Every buyer in the window is assumed to spend the
  -- whole credit, organic buyers included:
  --   Δ_i = p1·AOV·m − p1·credit − p0·AOV·m
  IF c.incentive_type = 'wallet_credit' THEN
    v_upl := app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp);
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


-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.uplift_corrections) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0036: corrections exist (owner decisions; use --allow-data-loss after exporting)';
  END IF;
END $$;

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

  -- Budget: the expected message cost (plus, for a wallet credit, the most that can be
  -- credited: every treated customer) must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost + v_t * coalesce(c.incentive_wallet_amount, 0) > c.budget THEN   -- amount is NULL unless a wallet credit
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget,
      'wallet_exposure', CASE WHEN c.incentive_type = 'wallet_credit' THEN v_t * c.incentive_wallet_amount END);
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

  -- GR-06 for a wallet credit (migration 0024). Same evidence rule as a discount
  -- (app.incentive_uplift_evidence over measured wallet campaigns, else the
  -- asserted value capped). Every buyer in the window is assumed to spend the
  -- whole credit, organic buyers included:
  --   Δ_i = p1·AOV·m − p1·credit − p0·AOV·m
  IF c.incentive_type = 'wallet_credit' THEN
    v_upl := app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp);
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


DROP FUNCTION IF EXISTS public.decide_correction(uuid, boolean, text);
DROP FUNCTION IF EXISTS public.propose_corrections(date);
DROP FUNCTION IF EXISTS app.uplift_suppressed(uuid, text, text, date);
REVOKE UPDATE (unproven_uplift_cap_pp) ON public.messaging_settings FROM app_definer;
DROP TABLE IF EXISTS public.uplift_corrections;
DROP FUNCTION IF EXISTS public.expectation_vs_realized(date);
DROP FUNCTION IF EXISTS public.uplift_analysis(date, text);
DROP FUNCTION IF EXISTS app.require_uplift_dimension(text);
DROP FUNCTION IF EXISTS app.uplift_cells(date);
