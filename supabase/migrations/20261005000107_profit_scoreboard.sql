-- =============================================================================
-- 20261005000107_profit_scoreboard
-- Every campaign is measured against its control group, but each result sat
-- on its own card: nobody could see whether, say, birthday greetings or
-- cross-sell reminders as a kind of action earn money for this store.
-- - public.action_scoreboard(days): per kind of action (the suggestion type
--   a campaign came from, or the objective of a campaign made by hand) the
--   measured campaigns, how many were positive / not positive / too small,
--   the summed incremental net profit with the summed 95% bounds, the cost
--   (messages and credit), and a verdict:
--     pays     - the summed lower bound is above zero;
--     loses    - the summed upper bound is below zero, or 3+ measured, none
--                positive and the total is not above zero;
--     unclear  - measured, but the range still crosses zero;
--     not_measured.
--   Evidence (GR-09): every number comes from action_outcome_logs.
-- - action_kind_switches + public.set_action_kind(kind, enabled, note): the
--   owner switches a kind off (a reason is required) or on again; audited.
--   execute_suggestions cancels approved suggestions of a switched-off kind
--   with that note. Nothing is switched off automatically.
-- Down: the previous execute_suggestions; the switches are dropped.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.action_kind_switches (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  kind        text NOT NULL CONSTRAINT action_kind_switches_kind_check CHECK (kind ~ '^[a-z][a-z_]{2,40}$'),
  enabled     boolean NOT NULL,
  note        text CONSTRAINT action_kind_switches_note_check CHECK (char_length(note) <= 500),
  decided_by  uuid,
  decided_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, kind),
  CONSTRAINT action_kind_switches_off_reason CHECK (enabled OR note IS NOT NULL)
);
COMMENT ON TABLE public.action_kind_switches IS 'the owner''s choice per kind of action after its measured profit (0107)';
CREATE INDEX idx_action_kind_switches_seller_decided ON public.action_kind_switches (seller_id, decided_at);
ALTER TABLE public.action_kind_switches ENABLE ROW LEVEL SECURITY;
CREATE POLICY action_kind_switches_tenant_select ON public.action_kind_switches FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY action_kind_switches_definer_tenant ON public.action_kind_switches FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.action_kind_switches FROM anon, authenticated;
GRANT SELECT ON public.action_kind_switches TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.action_kind_switches TO app_definer;
CREATE TRIGGER action_kind_switches_enforce_seller_id BEFORE INSERT OR UPDATE ON public.action_kind_switches
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER action_kind_switches_audit AFTER INSERT OR DELETE OR UPDATE ON public.action_kind_switches
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('action_kind_switches', 'seller_id', 'kind,enabled,note');

CREATE OR REPLACE FUNCTION public.set_action_kind(p_kind text, p_enabled boolean, p_note text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_note text := nullif(btrim(p_note), '');
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner switches a kind of action' USING ERRCODE = '42501';
  END IF;
  IF NOT p_enabled AND v_note IS NULL THEN RAISE EXCEPTION 'خاموش کردن دلیل لازم دارد.' USING ERRCODE = 'P0001'; END IF;
  INSERT INTO public.action_kind_switches (seller_id, kind, enabled, note, decided_by, decided_at)
  VALUES (v_seller, p_kind, p_enabled, v_note, app.current_user_id(), now())
  ON CONFLICT (seller_id, kind) DO UPDATE SET enabled = EXCLUDED.enabled, note = EXCLUDED.note,
    decided_by = EXCLUDED.decided_by, decided_at = EXCLUDED.decided_at;
  RETURN jsonb_build_object('kind', p_kind, 'enabled', p_enabled);
END
$function$;
ALTER FUNCTION public.set_action_kind(text, boolean, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_action_kind(text, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_action_kind(text, boolean, text) TO authenticated;

-- the scoreboard: measured outcomes of campaigns created in the last p_days, per kind of action (RLS: the caller's store)
CREATE OR REPLACE FUNCTION public.action_scoreboard(p_days integer DEFAULT 365)
 RETURNS TABLE (kind text, campaigns integer, measured integer, positive integer, not_positive integer, too_small integer,
                incremental_net_profit numeric, low_95 numeric, high_95 numeric, cost numeric, treated integer,
                verdict text, enabled boolean, switch_note text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH camp AS (
    SELECT c.id,
           coalesce((SELECT mode() WITHIN GROUP (ORDER BY s.suggestion_type) FROM public.smart_suggestions s
                      WHERE s.seller_id = c.seller_id AND s.campaign_id = c.id), 'manual_' || c.objective) AS kind,
           o.outcome, o.evidence
    FROM public.campaigns c
    LEFT JOIN public.action_outcome_logs o ON o.seller_id = c.seller_id AND o.action_type = 'campaign' AND o.action_id = c.id
    WHERE c.created_at >= now() - make_interval(days => p_days) AND c.status NOT IN ('rejected', 'draft', 'pending_approval')
  ), agg AS (
    SELECT camp.kind, count(*)::int AS campaigns,
           count(*) FILTER (WHERE outcome IS NOT NULL)::int AS measured,
           count(*) FILTER (WHERE outcome = 'positive')::int AS positive,
           count(*) FILTER (WHERE outcome = 'not_positive')::int AS not_positive,
           count(*) FILTER (WHERE outcome = 'insufficient_sample')::int AS too_small,
           round(sum((evidence ->> 'delta_net_profit')::numeric) FILTER (WHERE outcome IN ('positive', 'not_positive')), 0) AS d,
           round(sum((evidence -> 'delta_net_profit_95' ->> 0)::numeric) FILTER (WHERE outcome IN ('positive', 'not_positive')), 0) AS lo,
           round(sum((evidence -> 'delta_net_profit_95' ->> 1)::numeric) FILTER (WHERE outcome IN ('positive', 'not_positive')), 0) AS hi,
           round(sum(coalesce((evidence ->> 'message_cost')::numeric, 0) + coalesce((evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
           coalesce(sum((evidence -> 'treatment' ->> 'customers')::int), 0)::int AS treated
    FROM camp GROUP BY camp.kind
  )
  SELECT a.kind, a.campaigns, a.measured, a.positive, a.not_positive, a.too_small, a.d, a.lo, a.hi, a.cost, a.treated,
         CASE WHEN a.positive + a.not_positive = 0 THEN 'not_measured'
              WHEN a.lo > 0 THEN 'pays'
              WHEN a.hi < 0 OR (a.positive + a.not_positive >= 3 AND a.positive = 0 AND a.d <= 0) THEN 'loses'
              ELSE 'unclear' END,
         coalesce(k.enabled, true), k.note
  FROM agg a LEFT JOIN public.action_kind_switches k ON k.seller_id = (SELECT app.current_seller_id()) AND k.kind = a.kind
  UNION ALL   -- a switched-off kind with no campaign in the period stays listed so it can be switched on
  SELECT k.kind, 0, 0, 0, 0, 0, NULL, NULL, NULL, 0, 0, 'not_measured', k.enabled, k.note
  FROM public.action_kind_switches k WHERE NOT k.enabled AND NOT EXISTS (SELECT 1 FROM agg WHERE agg.kind = k.kind)
  ORDER BY 7 DESC NULLS LAST, 1
$function$;
COMMENT ON FUNCTION public.action_scoreboard(integer) IS 'measured incremental net profit per kind of action (0107)';
REVOKE ALL ON FUNCTION public.action_scoreboard(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.action_scoreboard(integer) TO authenticated;

-- execute_suggestions skips (cancels) kinds the owner switched off

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;  v_left numeric;  bc record;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;
  -- 0107: a kind of action the owner switched off (its measured profit was not there) is not sent
  UPDATE public.smart_suggestions s SET status = 'cancelled', decision_note = 'switched off by the owner (profit scoreboard)'
   WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL
     AND EXISTS (SELECT 1 FROM public.action_kind_switches k WHERE k.seller_id = v_seller AND k.kind = s.suggestion_type AND NOT k.enabled);

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    -- best profit per toman first (free ones first); one that does not fit is skipped and the next ones still
    -- get their chance (a cumulative cut stopped at the first expensive one); never one without positive profit (0058)
    v_allowed := ARRAY[]::uuid[];  v_left := (v_budget ->> 'remaining')::numeric;
    FOR bc IN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    )
      SELECT cand.id, cand.np, greatest(cand.cost, 0) AS cost FROM cand
      ORDER BY (cand.cost <= 0) DESC, cand.np / nullif(cand.cost, 0) DESC NULLS LAST, cand.id
    LOOP
      IF coalesce(bc.np, 0) > 0 AND bc.cost <= v_left THEN
        v_allowed := v_allowed || bc.id;  v_left := v_left - bc.cost;
      ELSE
        v_over := v_over + 1;
      END IF;
    END LOOP;
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type IN ('cross_sell', 'replenishment', 'back_in_stock', 'inquiry_followup') THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'second_purchase', 'cross_sell', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer', 'loyalty_upgrade', 'referral_invite', 'birthday')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' WHEN 'second_purchase' THEN 'یادآوری خرید دوم' WHEN 'replenishment' THEN 'یادآوری خرید دوباره' WHEN 'abandoned_cart' THEN 'یادآوری سبد خرید' WHEN 'back_in_stock' THEN 'خبر موجود شدن' WHEN 'inquiry_followup' THEN 'پیگیری استعلام' WHEN 'inquiry_offer' THEN 'تخفیف استعلام'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' WHEN 'birthday' THEN 'تبریک تولد' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention' WHEN 'birthday' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' WHEN 'second_purchase' THEN 'onboarding' WHEN 'replenishment' THEN 'replenishment' WHEN 'abandoned_cart' THEN 'cart_recovery' WHEN 'back_in_stock' THEN 'inquiry_conversion' WHEN 'inquiry_followup' THEN 'inquiry_conversion' WHEN 'inquiry_offer' THEN 'inquiry_conversion' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' AND g.t = 'birthday' THEN app.birthday_discount_message(v_store, g.dpct, 7)   -- 0103
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'birthday' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming' WHEN 'replenishment' THEN 'friendly' WHEN 'abandoned_cart' THEN 'transparent' WHEN 'back_in_stock' THEN 'friendly' WHEN 'inquiry_followup' THEN 'friendly' WHEN 'inquiry_offer' THEN 'friendly' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;  v_left numeric;  bc record;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    -- best profit per toman first (free ones first); one that does not fit is skipped and the next ones still
    -- get their chance (a cumulative cut stopped at the first expensive one); never one without positive profit (0058)
    v_allowed := ARRAY[]::uuid[];  v_left := (v_budget ->> 'remaining')::numeric;
    FOR bc IN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    )
      SELECT cand.id, cand.np, greatest(cand.cost, 0) AS cost FROM cand
      ORDER BY (cand.cost <= 0) DESC, cand.np / nullif(cand.cost, 0) DESC NULLS LAST, cand.id
    LOOP
      IF coalesce(bc.np, 0) > 0 AND bc.cost <= v_left THEN
        v_allowed := v_allowed || bc.id;  v_left := v_left - bc.cost;
      ELSE
        v_over := v_over + 1;
      END IF;
    END LOOP;
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type IN ('cross_sell', 'replenishment', 'back_in_stock', 'inquiry_followup') THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'second_purchase', 'cross_sell', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer', 'loyalty_upgrade', 'referral_invite', 'birthday')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' WHEN 'second_purchase' THEN 'یادآوری خرید دوم' WHEN 'replenishment' THEN 'یادآوری خرید دوباره' WHEN 'abandoned_cart' THEN 'یادآوری سبد خرید' WHEN 'back_in_stock' THEN 'خبر موجود شدن' WHEN 'inquiry_followup' THEN 'پیگیری استعلام' WHEN 'inquiry_offer' THEN 'تخفیف استعلام'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' WHEN 'birthday' THEN 'تبریک تولد' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention' WHEN 'birthday' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' WHEN 'second_purchase' THEN 'onboarding' WHEN 'replenishment' THEN 'replenishment' WHEN 'abandoned_cart' THEN 'cart_recovery' WHEN 'back_in_stock' THEN 'inquiry_conversion' WHEN 'inquiry_followup' THEN 'inquiry_conversion' WHEN 'inquiry_offer' THEN 'inquiry_conversion' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' AND g.t = 'birthday' THEN app.birthday_discount_message(v_store, g.dpct, 7)   -- 0103
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'birthday' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming' WHEN 'replenishment' THEN 'friendly' WHEN 'abandoned_cart' THEN 'transparent' WHEN 'back_in_stock' THEN 'friendly' WHEN 'inquiry_followup' THEN 'friendly' WHEN 'inquiry_offer' THEN 'friendly' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;

DROP FUNCTION IF EXISTS public.action_scoreboard(integer);
DROP FUNCTION IF EXISTS public.set_action_kind(text, boolean, text);
DROP TABLE IF EXISTS public.action_kind_switches;
