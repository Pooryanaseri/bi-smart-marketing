-- =============================================================================
-- 20261005000020_smart_suggestions
-- Phase 2a of the project prompt: Decision & Action Engine (PDF §14) with
-- Smart Suggestions (§3), tone profiles (§10) and the escalation ladder of the
-- learning loop (§15).
--
-- Every engine output ends as ONE of: an actionable suggestion, a dashboard
-- alert, an approval request, or an explicit "no action" with its reason.
--
-- public.generate_suggestions(as_of)   worker job, idempotent per (type, target, day)
--   customer engine (customer_rfm, contactable customers only):
--     At Risk  -> winback       tone empathetic   (PDF §10)
--     Churned  -> reactivation  tone empathetic, escalation ladder (§15)
--     VIP      -> vip_care      tone exclusive, service not discount (GR-06)
--     New      -> welcome       tone welcoming
--     Opportunity -> cross_sell tone encouraging, product from an active
--                  affinity rule the customer has not bought, in stock (§7)
--   inventory engine (inventory_intelligence):
--     dead stock -> dead_stock_clearance (dashboard; bundle / price review /
--                   previous buyers of the category; no automatic discount)
--     restock    -> restock_alert (dashboard alert, never a customer message)
--   expected value: p_uplift x AOV x margin - message cost, uplift from this
--   seller's measured no-incentive campaigns of the same objective (point
--   estimate, floored at 0), else an unproven default (2 pp, flagged).
--   Not positive -> no_action with reason (GR-06 spirit: no message whose
--   expected incremental net profit is not positive).
--   Escalation ladder for a customer whose earlier executed suggestions
--   failed: service message -> feedback request -> wallet credit -> targeted
--   discount -> stop. Never repeated blindly (CLAUDE.md §8, PDF §15).
-- Risk (PDF §14): low = thanks / information / reminder; medium = wallet
-- credit, free shipping, small incentive; high = discount, broad campaign,
-- price change. Low risk is approved automatically; medium and high wait
-- for the owner (GR-07). Open suggestions expire after 7 days.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.messaging_settings
  ADD COLUMN unproven_message_uplift_pp numeric(5, 2) NOT NULL DEFAULT 2
    CHECK (unproven_message_uplift_pp BETWEEN 0 AND 100);

CREATE TABLE public.smart_suggestions (
  id                    uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id             uuid NOT NULL REFERENCES public.sellers (id),
  customer_id           uuid,
  product_id            uuid,
  engine                text NOT NULL CHECK (engine IN ('customer', 'inventory', 'recommender')),
  suggestion_type       text NOT NULL CHECK (suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome',
                          'cross_sell', 'dead_stock_clearance', 'restock_alert', 'no_action')),
  title                 text NOT NULL,
  description           text NOT NULL,
  reason_code           text NOT NULL,
  reason_metadata_json  jsonb NOT NULL,
  confidence_score      numeric(4, 3) NOT NULL CHECK (confidence_score BETWEEN 0 AND 1),
  expected_revenue      numeric NOT NULL DEFAULT 0,
  expected_cost         numeric NOT NULL DEFAULT 0,
  expected_net_profit   numeric NOT NULL DEFAULT 0,
  risk_level            text NOT NULL CHECK (risk_level IN ('low', 'medium', 'high')),
  recommended_channel   text NOT NULL CHECK (recommended_channel IN ('sms', 'email', 'dashboard', 'none')),
  recommended_tone      text NOT NULL CHECK (recommended_tone IN ('exclusive', 'encouraging', 'empathetic', 'welcoming', 'transparent', 'neutral')),
  recommended_incentive text NOT NULL CHECK (recommended_incentive IN ('none', 'gift', 'free_shipping', 'wallet_credit', 'discount')),
  ladder_step           smallint CHECK (ladder_step BETWEEN 0 AND 4),
  status                text NOT NULL CHECK (status IN ('draft', 'pending_approval', 'approved', 'rejected', 'scheduled',
                          'executed', 'expired', 'cancelled')),
  model_name            text NOT NULL DEFAULT 'rules',
  model_version         text NOT NULL DEFAULT 'phase2a-2026.10',
  idempotency_key       text NOT NULL,
  generated_at          timestamptz NOT NULL DEFAULT now(),
  approved_at           timestamptz,
  approved_by           uuid,
  decision_note         text,
  executed_at           timestamptz,
  expires_at            timestamptz NOT NULL,
  result_type           text,
  result_metadata_json  jsonb,
  created_at            timestamptz NOT NULL DEFAULT now(),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT smart_suggestions_seller_key UNIQUE (seller_id, idempotency_key),
  CONSTRAINT smart_suggestions_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT smart_suggestions_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT smart_suggestions_product_fk FOREIGN KEY (seller_id, product_id) REFERENCES public.products (seller_id, id),
  CONSTRAINT smart_suggestions_target CHECK (customer_id IS NOT NULL OR product_id IS NOT NULL),
  CONSTRAINT smart_suggestions_reject_note CHECK (status <> 'rejected' OR length(btrim(decision_note)) > 0)
);
CREATE INDEX idx_smart_suggestions_seller_status ON public.smart_suggestions (seller_id, status, expected_net_profit DESC);
CREATE INDEX idx_smart_suggestions_seller_customer ON public.smart_suggestions (seller_id, customer_id, generated_at DESC);
CREATE INDEX idx_smart_suggestions_seller_generated ON public.smart_suggestions (seller_id, generated_at DESC);

ALTER TABLE public.smart_suggestions ENABLE ROW LEVEL SECURITY;
CREATE POLICY smart_suggestions_tenant_select ON public.smart_suggestions FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY smart_suggestions_definer_tenant ON public.smart_suggestions FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER smart_suggestions_touch_updated_at BEFORE UPDATE ON public.smart_suggestions
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
REVOKE ALL ON public.smart_suggestions FROM anon, authenticated;
GRANT SELECT ON public.smart_suggestions TO authenticated;               -- writes only through the functions below
GRANT SELECT, INSERT, UPDATE ON public.smart_suggestions TO app_definer;

-- decisions on suggestions are audited like campaigns
CREATE TRIGGER smart_suggestions_audit AFTER UPDATE ON public.smart_suggestions
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('suggestion', 'seller_id', 'suggestion_type,title,status,decision_note,approved_by,executed_at,result_type');

-- ---------------------------------------------------------------------------
-- Uplift a plain (no-incentive) message may assume, from measured campaigns
-- ---------------------------------------------------------------------------
CREATE FUNCTION app.message_uplift_evidence(p_seller uuid, p_objective text, p_default_pp numeric)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH hist AS (
    SELECT (o.evidence -> 'treatment' ->> 'customers')::numeric AS n_t, (o.evidence -> 'treatment' ->> 'converters')::numeric AS x_t,
           (o.evidence -> 'control' ->> 'customers')::numeric AS n_c, (o.evidence -> 'control' ->> 'converters')::numeric AS x_c
    FROM public.action_outcome_logs o
    JOIN public.campaigns c ON c.seller_id = o.seller_id AND c.id = o.action_id
    WHERE o.seller_id = p_seller AND o.action_type = 'campaign' AND o.outcome IN ('positive', 'not_positive')
      AND c.objective = p_objective AND c.incentive_type IN ('none', 'gift')
  ), p AS (
    SELECT count(*) AS k, sum(n_t) n_t, sum(x_t) x_t, sum(n_c) n_c, sum(x_c) x_c FROM hist WHERE n_t > 0 AND n_c > 0
  )
  SELECT CASE WHEN p.k > 0 THEN jsonb_build_object(
      'source', 'measured', 'objective', p_objective, 'measured_campaigns', p.k,
      'treatment_rate', round(p.x_t / p.n_t, 4), 'control_rate', round(p.x_c / p.n_c, 4),
      'used_uplift_pp', round(greatest(0, p.x_t / p.n_t - p.x_c / p.n_c) * 100, 2),
      'rule', 'point estimate of treatment - control conversion over measured no-incentive campaigns, floored at 0')
    ELSE jsonb_build_object('source', 'unproven_default', 'objective', p_objective, 'measured_campaigns', 0,
      'used_uplift_pp', p_default_pp, 'rule', 'no measured campaign of this objective yet: messaging_settings.unproven_message_uplift_pp')
    END
  FROM p
$$;
REVOKE ALL ON FUNCTION app.message_uplift_evidence(uuid, text, numeric) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------------
-- generate_suggestions(as_of)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.generate_suggestions(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
  v_upl_re := app.message_uplift_evidence(v_seller, 'reactivation', coalesce(s.unproven_message_uplift_pp, 2));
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
$$;

-- Owner decides on pending suggestions (GR-07); a rejection needs a reason.
CREATE FUNCTION public.decide_suggestion(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v       public.smart_suggestions%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can decide on suggestions' USING ERRCODE = '42501';
  END IF;
  IF NOT p_approve AND length(btrim(coalesce(p_note, ''))) = 0 THEN
    RAISE EXCEPTION 'a reason is required to reject' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v FROM public.smart_suggestions WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'suggestion not found' USING ERRCODE = 'P0002'; END IF;
  IF v.status <> 'pending_approval' THEN
    RETURN jsonb_build_object('decided', false, 'reason', 'not_pending', 'status', v.status);
  END IF;
  IF v.expires_at <= now() THEN
    UPDATE public.smart_suggestions SET status = 'expired' WHERE id = v.id;
    RETURN jsonb_build_object('decided', false, 'reason', 'expired');
  END IF;
  UPDATE public.smart_suggestions
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         approved_at = CASE WHEN p_approve THEN now() END, approved_by = app.current_user_id(),
         decision_note = nullif(btrim(coalesce(p_note, '')), '')
   WHERE id = v.id;
  RETURN jsonb_build_object('decided', true, 'status', CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END);
END
$$;

GRANT CREATE ON SCHEMA public, app TO app_definer;
ALTER FUNCTION app.message_uplift_evidence(uuid, text, numeric) OWNER TO app_definer;
ALTER FUNCTION public.generate_suggestions(date) OWNER TO app_definer;
ALTER FUNCTION public.decide_suggestion(uuid, boolean, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public, app FROM app_definer;
REVOKE ALL ON FUNCTION public.generate_suggestions(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_suggestions(date) TO app_worker;
REVOKE ALL ON FUNCTION public.decide_suggestion(uuid, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_suggestion(uuid, boolean, text) TO authenticated;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.smart_suggestions WHERE status IN ('approved', 'rejected', 'executed') AND approved_by IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0020: human decisions on suggestions exist (use --allow-data-loss after exporting)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.decide_suggestion(uuid, boolean, text);
DROP FUNCTION IF EXISTS public.generate_suggestions(date);
DROP FUNCTION IF EXISTS app.message_uplift_evidence(uuid, text, numeric);
DROP TRIGGER IF EXISTS smart_suggestions_audit ON public.smart_suggestions;
DROP TRIGGER IF EXISTS smart_suggestions_touch_updated_at ON public.smart_suggestions;
DROP POLICY IF EXISTS smart_suggestions_definer_tenant ON public.smart_suggestions;
DROP POLICY IF EXISTS smart_suggestions_tenant_select ON public.smart_suggestions;
DROP TABLE IF EXISTS public.smart_suggestions;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS unproven_message_uplift_pp;
