-- =============================================================================
-- 20261005000103_birthday_discount
-- The owner asked for the birthday greeting to go by SMS and to carry a
-- discount when they choose one.
-- - messaging_settings.birthday_discount_pct (empty = greeting only; owner;
--   audited). The greeting suggestion then carries that discount (capped by
--   max_discount_pct). It is still a campaign like any other: the profit gate
--   sends the discount only when the expected incremental net profit is
--   positive (GR-06, measured uplift or the capped unproven default), a large
--   discount waits for the owner's approval (GR-07), and the control group
--   measures it.
-- - app.birthday_discount_message: the greeting with the discount and its real
--   validity (7 days); no countdown, no scarcity (GR-05).
-- - Birthday campaigns go by SMS only, even for customers linked on Bale.
-- Down: waiting birthday discounts are cancelled (--allow-data-loss); the
-- previous definitions.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.messaging_settings ADD COLUMN birthday_discount_pct numeric(5,2)
  CONSTRAINT messaging_settings_birthday_discount_check CHECK (birthday_discount_pct > 0 AND birthday_discount_pct <= 50);
GRANT UPDATE (birthday_discount_pct) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct');

-- the greeting with the owner's discount: the real validity, no countdown, no scarcity (GR-05)
CREATE OR REPLACE FUNCTION app.birthday_discount_message(p_store text, p_pct numeric, p_days integer)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT format('سلام، تولدتان مبارک! همه ما در %s برایتان سالی پر از شادی آرزو می‌کنیم. به همین مناسبت برای خرید بعدی‌تان %s درصد تخفیف در نظر گرفته‌ایم که %s روز اعتبار دارد؛ هنگام خرید همین پیام را نشان دهید.',
                p_store, app.fa_number(p_pct), app.fa_number(p_days))
$function$;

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

CREATE OR REPLACE FUNCTION public.queue_birthday_suggestions(p_as_of date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); n integer; v_pct numeric;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.messaging_settings m WHERE m.seller_id = v_seller AND m.birthday_enabled) THEN RETURN 0; END IF;
  -- 0103: the owner may add a discount; the campaign's profit gate (GR-06) still decides whether it is sent
  SELECT CASE WHEN m.birthday_discount_pct IS NOT NULL THEN least(m.birthday_discount_pct, m.max_discount_pct) END INTO v_pct
    FROM public.messaging_settings m WHERE m.seller_id = v_seller;   -- least() would turn an empty choice into the cap
  INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
    reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
    recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
  SELECT v_seller, c.id, 'customer', 'birthday', 'تبریک تولد',
         CASE WHEN v_pct > 0 THEN format('پیام تبریک تولد با %s درصد تخفیف به انتخاب مالک؛ فقط اگر سود خالص افزایشی مثبت باشد فرستاده می‌شود.', v_pct)
              ELSE 'پیام تبریک تولد، بدون هدیه یا پیشنهاد.' END, 'birthday_today',
         jsonb_build_object('birthday', to_char(c.birth_date, 'MM-DD'), 'as_of', p_as_of, 'rule', 'birthday today; once a year; by SMS')
           || CASE WHEN v_pct > 0 THEN jsonb_build_object('discount', jsonb_build_object('discount_pct', v_pct, 'set_by', 'owner', 'valid_days', 7)) ELSE '{}'::jsonb END,
         1, 0, 0, 0, 'low', 'sms', 'welcoming', CASE WHEN v_pct > 0 THEN 'discount' ELSE 'none' END, 'approved', now(),
         CASE WHEN v_pct > 0 THEN 'auto: owner-chosen discount; the campaign profit gate (GR-06) and approval rules (GR-07) apply'
              ELSE 'auto: low risk (greeting, no incentive)' END,
         format('birthday:%s:%s', c.id, extract(year FROM p_as_of)::int), app.day_start(p_as_of) + interval '1 day'
  FROM public.customers c
  WHERE c.seller_id = v_seller AND c.birth_date IS NOT NULL AND c.erased_at IS NULL
    AND (to_char(c.birth_date, 'MM-DD') = to_char(p_as_of, 'MM-DD')
         OR (to_char(c.birth_date, 'MM-DD') = '02-29' AND to_char(p_as_of, 'MM-DD') = '02-28'
             AND NOT (extract(year FROM p_as_of)::int % 4 = 0 AND (extract(year FROM p_as_of)::int % 100 <> 0 OR extract(year FROM p_as_of)::int % 400 = 0))))
    AND c.consent_sms AND NOT c.archived_for_marketing AND coalesce(c.phone, '') <> '' AND c.sms_undeliverable_at IS NULL
    AND NOT app.in_global_holdout(v_seller, c.id) AND NOT app.is_fatigued(v_seller, c.id, app.day_start(p_as_of))
    AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = c.id AND i.status = 'completed')
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$function$;

CREATE OR REPLACE FUNCTION public.message_bale_targets(p_log_ids uuid[])
 RETURNS TABLE(log_id uuid, chat_id text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT g.id, cu.bale_chat_id
  FROM public.campaign_logs g
  JOIN public.customers cu ON cu.seller_id = g.seller_id AND cu.id = g.customer_id
  JOIN public.messaging_settings m ON m.seller_id = g.seller_id
  WHERE g.id = ANY (p_log_ids) AND g.seller_id = app.require_seller()
    -- 0103: birthday greetings go by SMS only
    AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ss WHERE ss.seller_id = g.seller_id AND ss.campaign_id = g.campaign_id
                     AND ss.suggestion_type = 'birthday')
    AND m.bale_preferred AND cu.consent_bale AND cu.bale_chat_id IS NOT NULL AND cu.erased_at IS NULL AND NOT cu.archived_for_marketing
$function$;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.smart_suggestions WHERE suggestion_type = 'birthday' AND recommended_incentive = 'discount' AND status IN ('approved', 'scheduled'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'birthday suggestions with a discount are waiting; rerun with --allow-data-loss to cancel them';
  END IF;
  UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'migration 0103 reverted'
   WHERE suggestion_type = 'birthday' AND recommended_incentive = 'discount' AND status IN ('approved', 'scheduled');
END $$;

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

CREATE OR REPLACE FUNCTION public.queue_birthday_suggestions(p_as_of date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); n integer;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.messaging_settings m WHERE m.seller_id = v_seller AND m.birthday_enabled) THEN RETURN 0; END IF;
  INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
    reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
    recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
  SELECT v_seller, c.id, 'customer', 'birthday', 'تبریک تولد', 'پیام تبریک تولد، بدون هدیه یا پیشنهاد.', 'birthday_today',
         jsonb_build_object('birthday', to_char(c.birth_date, 'MM-DD'), 'as_of', p_as_of, 'rule', 'birthday today; once a year; no incentive'),
         1, 0, 0, 0, 'low', 'sms', 'welcoming', 'none', 'approved', now(), 'auto: low risk (greeting, no incentive)',
         format('birthday:%s:%s', c.id, extract(year FROM p_as_of)::int), app.day_start(p_as_of) + interval '1 day'
  FROM public.customers c
  WHERE c.seller_id = v_seller AND c.birth_date IS NOT NULL AND c.erased_at IS NULL
    AND (to_char(c.birth_date, 'MM-DD') = to_char(p_as_of, 'MM-DD')
         OR (to_char(c.birth_date, 'MM-DD') = '02-29' AND to_char(p_as_of, 'MM-DD') = '02-28'
             AND NOT (extract(year FROM p_as_of)::int % 4 = 0 AND (extract(year FROM p_as_of)::int % 100 <> 0 OR extract(year FROM p_as_of)::int % 400 = 0))))
    AND c.consent_sms AND NOT c.archived_for_marketing AND coalesce(c.phone, '') <> '' AND c.sms_undeliverable_at IS NULL
    AND NOT app.in_global_holdout(v_seller, c.id) AND NOT app.is_fatigued(v_seller, c.id, app.day_start(p_as_of))
    AND EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = c.id AND i.status = 'completed')
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$function$;

CREATE OR REPLACE FUNCTION public.message_bale_targets(p_log_ids uuid[])
 RETURNS TABLE(log_id uuid, chat_id text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT g.id, cu.bale_chat_id
  FROM public.campaign_logs g
  JOIN public.customers cu ON cu.seller_id = g.seller_id AND cu.id = g.customer_id
  JOIN public.messaging_settings m ON m.seller_id = g.seller_id
  WHERE g.id = ANY (p_log_ids) AND g.seller_id = app.require_seller()
    AND m.bale_preferred AND cu.consent_bale AND cu.bale_chat_id IS NOT NULL AND cu.erased_at IS NULL AND NOT cu.archived_for_marketing
$function$;

DROP FUNCTION IF EXISTS app.birthday_discount_message(text, numeric, integer);
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled');
REVOKE UPDATE (birthday_discount_pct) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS birthday_discount_pct;
