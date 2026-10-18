-- =============================================================================
-- 20261005000050_marketing_budget
-- A monthly marketing budget, spent where it earns the most.
-- - messaging_settings.monthly_marketing_budget (toman; NULL = no limit).
-- - marketing_budget_status(now): budget, spent this Tehran month (message cost
--   of queued/sent campaign messages + wallet credit granted by campaigns),
--   remaining.
-- - app.suggestion_cost: message cost + the incentive's exposure (the wallet
--   credit, or discount % x the customer's AOV).
-- - execute_suggestions: with a budget, approved suggestions are taken in order
--   of expected incremental net profit per toman of cost until the remaining
--   budget is used; the rest stay approved and wait (waiting_for_budget).
-- Down restores execute_suggestions exactly and drops the rest.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.messaging_settings
  ADD COLUMN monthly_marketing_budget numeric(14,2) CHECK (monthly_marketing_budget IS NULL OR monthly_marketing_budget >= 0);

/** Expected cost of acting on one suggestion: the message plus the incentive's exposure. */
CREATE FUNCTION app.suggestion_cost(p_incentive text, p_meta jsonb, p_message_cost numeric)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
SET search_path = ''
AS $$
  SELECT coalesce(p_message_cost, 0) + CASE p_incentive
    WHEN 'wallet_credit' THEN coalesce((p_meta -> 'wallet' ->> 'credit_amount')::numeric, 0)
    WHEN 'discount' THEN coalesce((p_meta -> 'discount' ->> 'discount_pct')::numeric, 0) / 100 * coalesce((p_meta ->> 'aov')::numeric, 0)
    ELSE 0 END
$$;

/** This month's marketing budget (Tehran calendar month): budget, spent, remaining. */
CREATE FUNCTION public.marketing_budget_status(p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH s AS (
    SELECT m.monthly_marketing_budget AS budget, m.cost_per_message_sms AS sms, m.cost_per_message_email AS email, m.cost_per_message_push AS push,
           (date_trunc('month', p_now AT TIME ZONE app.business_tz()) AT TIME ZONE app.business_tz()) AS m0
    FROM public.messaging_settings m WHERE m.seller_id = app.require_seller()
  ), msg AS (
    SELECT coalesce(sum(CASE c.channel WHEN 'sms' THEN s.sms WHEN 'email' THEN s.email ELSE s.push END), 0) AS cost
    FROM public.campaign_logs l JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id CROSS JOIN s
    WHERE l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= s.m0 AND l.queued_at <= p_now
  ), wal AS (
    SELECT coalesce(sum(t.amount), 0) AS credit FROM public.wallet_transactions t CROSS JOIN s
    WHERE t.transaction_type = 'credit' AND t.source_entity_type = 'campaign' AND t.created_at >= s.m0 AND t.created_at <= p_now
  )
  SELECT jsonb_build_object('budget', s.budget, 'month_start', s.m0, 'spent_messages', msg.cost, 'spent_wallet_credit', wal.credit,
                            'spent', msg.cost + wal.credit,
                            'remaining', CASE WHEN s.budget IS NULL THEN NULL ELSE greatest(0, s.budget - msg.cost - wal.credit) END,
                            'rule', 'message cost of queued/sent campaign messages + wallet credit granted by campaigns, this Tehran month')
  FROM s, msg, wal
$$;
REVOKE ALL ON FUNCTION app.suggestion_cost(text, jsonb, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.suggestion_cost(text, jsonb, numeric) TO app_definer, authenticated;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.marketing_budget_status(timestamptz) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.marketing_budget_status(timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.marketing_budget_status(timestamptz) TO authenticated, app_definer, app_worker;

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
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json, ms.cost_per_message_sms) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    ), ranked AS (
      SELECT cand.*, sum(cost) OVER (ORDER BY np / nullif(cost, 0) DESC NULLS LAST, id) AS cum FROM cand
    )
    SELECT array_agg(id) FILTER (WHERE cum <= (v_budget ->> 'remaining')::numeric), count(*) FILTER (WHERE cum > (v_budget ->> 'remaining')::numeric)
      INTO v_allowed, v_over FROM ranked;
    v_allowed := coalesce(v_allowed, ARRAY[]::uuid[]);
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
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
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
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
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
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
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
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
    'waiting_for_wallet_or_discount_support', v_waiting_incentive);
END
$function$;

DROP FUNCTION IF EXISTS public.marketing_budget_status(timestamptz);
DROP FUNCTION IF EXISTS app.suggestion_cost(text, jsonb, numeric);
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS monthly_marketing_budget;
