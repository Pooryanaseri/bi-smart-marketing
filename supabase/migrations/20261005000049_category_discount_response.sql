-- =============================================================================
-- 20261005000049_category_discount_response
-- How does each category's sales respond to discount depth?
-- category_discount_response(as_of, days): per category, weekly units sold vs
-- the revenue-weighted average discount (valid completed invoices, GR-08),
-- OLS of ln(1 + units) on discount % with a 95% interval for the slope.
-- Observational, not causal (discounts are not random): it is used only to
-- hold money back - never to give a bigger discount:
--   unresponsive = upper 95% bound of the slope <= 0.5% more units per point
--   responsive   = lower 95% bound > 0; unknown = otherwise or too little data
-- generate_suggestions: the targeted-discount step is skipped (no_action,
-- reason category_unresponsive_to_discount) for a customer whose top category
-- by spend is unresponsive.
-- Down restores generate_suggestions exactly and drops the functions.
-- =============================================================================

-- +migrate Up

/** The customer's category with the largest spend before the day (valid completed invoices). */
CREATE FUNCTION app.customer_top_category(p_seller uuid, p_customer uuid, p_as_of date)
RETURNS uuid
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT p.category_id
  FROM public.v_valid_invoices i
  JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
  JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
  WHERE i.seller_id = p_seller AND i.customer_id = p_customer AND i.status = 'completed'
    AND i.purchased_at < app.day_start(p_as_of) AND p.category_id IS NOT NULL
  GROUP BY p.category_id
  ORDER BY sum(it.quantity * it.unit_price) DESC, p.category_id
  LIMIT 1
$$;
REVOKE ALL ON FUNCTION app.customer_top_category(uuid, uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.customer_top_category(uuid, uuid, date) TO app_definer, authenticated;

/** Weekly sales vs discount depth per category: slope, 95% interval, verdict (observational). */
CREATE FUNCTION public.category_discount_response(p_as_of date, p_days integer DEFAULT 365)
RETURNS TABLE (category_id uuid, category_name text, weeks integer, discounted_weeks integer, avg_discount_pct numeric,
               slope numeric, slope_lo numeric, slope_hi numeric, units_change_per_10pp numeric, verdict text, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH lines AS (
    SELECT p.category_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.seller_id = app.require_seller() AND i.status = 'completed' AND p.category_id IS NOT NULL
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT category_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
    FROM lines GROUP BY 1, 2
  ), st AS (
    SELECT category_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - (SELECT avg(x) FROM wk w2 WHERE w2.category_id = wk.category_id)) ^ 2) AS sxx
    FROM wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (category_id) GROUP BY st.category_id, st.n, st.nd, st.mx, st.my, st.sxx
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (category_id) GROUP BY f.category_id, f.n, f.nd, f.mx, f.my, f.sxx, f.b
  )
  SELECT se.category_id, c.name, se.n, se.nd, round(se.mx::numeric, 2),
         round(se.b::numeric, 5), round((se.b - 1.96 * se.sb)::numeric, 5), round((se.b + 1.96 * se.sb)::numeric, 5),
         round((exp(10 * se.b) - 1)::numeric, 4),
         CASE WHEN se.n < 12 OR se.nd < 4 OR se.sb IS NULL THEN 'unknown'
              WHEN se.b - 1.96 * se.sb > 0 THEN 'responsive'
              WHEN se.b + 1.96 * se.sb <= 0.005 THEN 'unresponsive'
              ELSE 'unknown' END,
         jsonb_build_object('model', 'OLS ln(1 + weekly units) = a + b · weekly discount %', 'weeks', se.n, 'weeks_with_discount', se.nd,
                            'observational', 'discounts were not randomised: used only to withhold a discount, never to raise one',
                            'rule', 'unresponsive = upper 95% of b <= 0.005; responsive = lower 95% > 0; needs 12 weeks, 4 with discount')
  FROM se JOIN public.product_categories c ON c.id = se.category_id
  ORDER BY c.name
$$;
REVOKE ALL ON FUNCTION public.category_discount_response(date, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.category_discount_response(date, integer) TO authenticated, app_definer;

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
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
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
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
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
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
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
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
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
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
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
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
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
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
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

-- +migrate Down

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
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  v_cost := coalesce(s.cost_per_message_sms, 100);
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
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
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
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
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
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
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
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
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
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
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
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
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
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

DROP FUNCTION IF EXISTS public.category_discount_response(date, integer);
DROP FUNCTION IF EXISTS app.customer_top_category(uuid, uuid, date);
