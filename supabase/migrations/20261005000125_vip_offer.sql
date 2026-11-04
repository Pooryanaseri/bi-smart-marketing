-- =============================================================================
-- 20261005000125_vip_offer
-- A discount for all VIP customers, its size set and approved by the owner:
-- those who accepted SMS hear about it; every VIP gets it at the till, whether
-- or not they accepted SMS. Still a discount under GR-06: it is offered only
-- when the expected incremental net profit of the whole offer is positive.
-- - vip_offer_create(pct, products, days, message): owner only. An ordinary
--   discount campaign (VIP segment, 20% control group, the window = the
--   offer's days, inclusion_rules.offer_all_vip) goes through the usual gate
--   (messaged customers), then app.vip_offer_quote adds the VIPs who will not
--   be messaged (no consent, no phone, fatigue, ...): they cannot be moved by
--   a message they do not get (uplift 0), so for them the discount is only
--   cost on what they would buy anyway. Whole offer:
--     Δ = Σ_msg[p1·AOV·(m−d) − p0·AOV·m] − SMS cost − Σ_unmsg p0·AOV·d
--   with p0 = organic purchase probability in the window, p1 = p0 + measured
--   (else capped unproven) uplift, d over the whole order (the till applies
--   it only to the offer's products: the real cost is lower). Δ ≤ 0 → not
--   offered (cancelled, with the break-even % shown). Δ > 0 → it waits for
--   the owner (discount → approval, GR-07).
-- - app.vip_offers_for(customer, at): the approved offers a customer gets
--   now (treatment, or excluded only from the message; never the control
--   group, the global holdout, archived or erased customers).
-- - quick_sale applies it to the covered products by itself (never typed at
--   the till) and records vip_offer_redemptions.
-- - customer_vip_offers(customer), vip_offer_results(): what to give at the
--   till; per offer the VIPs who got it vs the control group (net profit per
--   customer in the window) and what was given.
-- Down: restores quick_sale (0117); refused while offers or redemptions exist
-- (unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.vip_offer_redemptions (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id        uuid NOT NULL REFERENCES public.sellers (id),
  campaign_id      uuid NOT NULL,
  invoice_id       uuid NOT NULL,
  customer_id      uuid NOT NULL,
  discount_amount  numeric(14, 2) NOT NULL CHECK (discount_amount > 0),
  created_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT vip_offer_redemptions_campaign_fk FOREIGN KEY (seller_id, campaign_id) REFERENCES public.campaigns (seller_id, id),
  CONSTRAINT vip_offer_redemptions_once UNIQUE (seller_id, campaign_id, invoice_id)
);
COMMENT ON TABLE public.vip_offer_redemptions IS 'VIP offer discounts given at the till (0125)';
CREATE INDEX idx_vip_offer_redemptions_seller_created ON public.vip_offer_redemptions (seller_id, created_at);
ALTER TABLE public.vip_offer_redemptions ENABLE ROW LEVEL SECURITY;
CREATE POLICY vip_offer_redemptions_tenant_select ON public.vip_offer_redemptions FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY vip_offer_redemptions_definer ON public.vip_offer_redemptions FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.vip_offer_redemptions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.vip_offer_redemptions TO authenticated;
GRANT SELECT, INSERT ON public.vip_offer_redemptions TO app_definer;
CREATE TRIGGER vip_offer_redemptions_enforce_seller_id BEFORE INSERT OR UPDATE ON public.vip_offer_redemptions
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

-- who gets an approved offer now: its window, its treatment side, and the VIPs left out only of the message
CREATE OR REPLACE FUNCTION app.vip_offers_for(p_seller uuid, p_customer uuid, p_at timestamptz)
 RETURNS TABLE (campaign_id uuid, pct numeric, product_ids uuid[], ends_at timestamptz)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT c.id, c.incentive_discount_pct,
         CASE WHEN jsonb_array_length(coalesce(c.inclusion_rules -> 'product_ids', '[]')) > 0
              THEN ARRAY(SELECT jsonb_array_elements_text(c.inclusion_rules -> 'product_ids')::uuid) END,
         coalesce(c.starts_at, c.approved_at) + make_interval(days => c.attribution_window_days)
  FROM public.campaigns c
  JOIN public.campaign_assignments a ON a.seller_id = c.seller_id AND a.campaign_id = c.id AND a.customer_id = p_customer
  JOIN public.customers cu ON cu.seller_id = c.seller_id AND cu.id = p_customer
  WHERE c.seller_id = p_seller AND (c.inclusion_rules ->> 'offer_all_vip')::boolean IS TRUE AND c.incentive_type = 'discount'
    AND c.status IN ('approved', 'running', 'completed', 'measured')
    AND coalesce(c.starts_at, c.approved_at) <= p_at
    AND p_at < coalesce(c.starts_at, c.approved_at) + make_interval(days => c.attribution_window_days)
    AND a.bucket >= c.control_group_pct
    AND (a.group_name = 'treatment'
         OR (a.group_name = 'excluded' AND a.exclusion_reason IN ('no_consent', 'no_phone', 'no_email', 'message_fatigue', 'recently_messaged', 'sms_undeliverable')))
    AND cu.erased_at IS NULL AND NOT cu.archived_for_marketing
$function$;
REVOKE ALL ON FUNCTION app.vip_offers_for(uuid, uuid, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.vip_offers_for(uuid, uuid, timestamptz) TO authenticated, app_definer;

-- the whole offer's expected incremental net profit, both sides, and the % at which it turns positive
CREATE OR REPLACE FUNCTION app.vip_offer_quote(p_seller uuid, p_campaign uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE c public.campaigns%ROWTYPE; s public.messaging_settings%ROWTYPE; v_upl jsonb; v_u numeric; v_d numeric; v_cost numeric; q record;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE seller_id = p_seller AND id = p_campaign;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN s.cost_per_message_sms := 100; s.unproven_uplift_cap_pp := 10; END IF;
  v_d := c.incentive_discount_pct / 100;
  v_upl := app.uplift_for_window(app.discount_uplift_evidence(p_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
  v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
  WITH m AS (
    SELECT (a.group_name = 'treatment') AS messaged, coalesce(op.p0, 0) AS p0, coalesce(r.aov, 0) AS aov,
           coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm_fast(p_as_of) r
    JOIN public.campaign_assignments a ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id AND a.campaign_id = c.id
    JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
    CROSS JOIN LATERAL app.organic_p0(p_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
    WHERE r.seller_id = p_seller AND a.bucket >= c.control_group_pct AND cu.erased_at IS NULL AND NOT cu.archived_for_marketing
      AND (a.group_name = 'treatment'
           OR (a.group_name = 'excluded' AND a.exclusion_reason IN ('no_consent', 'no_phone', 'no_email', 'message_fatigue', 'recently_messaged', 'sms_undeliverable')))
  )
  SELECT count(*) FILTER (WHERE messaged) AS n_msg, count(*) FILTER (WHERE NOT messaged) AS n_un,
         coalesce(sum((least(1, p0 + v_u) - p0) * aov * margin) FILTER (WHERE messaged), 0) AS gain_msg,
         coalesce(sum(least(1, p0 + v_u) * aov) FILTER (WHERE messaged), 0) AS base_msg,
         coalesce(sum(p0 * aov) FILTER (WHERE NOT messaged), 0) AS base_un
    INTO q FROM m;
  v_cost := q.n_msg * s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars);
  RETURN jsonb_build_object(
    'messaged_customers', q.n_msg, 'unmessaged_customers', q.n_un, 'discount_pct', c.incentive_discount_pct,
    'uplift', v_upl, 'message_cost', round(v_cost, 0),
    'delta_messaged', round(q.gain_msg - v_d * q.base_msg - v_cost, 0),
    'delta_unmessaged', round(- v_d * q.base_un, 0),
    'expected_delta_net_profit', round(q.gain_msg - v_cost - v_d * (q.base_msg + q.base_un), 0),
    'break_even_pct', CASE WHEN q.base_msg + q.base_un > 0 AND q.gain_msg - v_cost > 0
                           THEN floor(100 * (q.gain_msg - v_cost) / (q.base_msg + q.base_un) * 10) / 10 END,
    'formula', 'Σ_msg[p1·AOV·(m−d) − p0·AOV·m] − cost − Σ_unmsg p0·AOV·d; d on the whole order (an upper bound of the cost)');
END
$function$;
REVOKE ALL ON FUNCTION app.vip_offer_quote(uuid, uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.vip_offer_quote(uuid, uuid, date) TO app_definer;

CREATE OR REPLACE FUNCTION public.vip_offer_create(p_pct numeric, p_product_ids uuid[], p_days integer, p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; v_id uuid; r jsonb; qt jsonb; v_ids uuid[];
  v_msg text := btrim(coalesce(p_message, '')); v_today date := (now() AT TIME ZONE 'Asia/Tehran')::date;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه تخفیف تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN s.max_discount_pct := 30; s.unproven_discount_uplift_pp := 5; END IF;
  IF p_pct IS NULL OR p_pct <= 0 OR p_pct > s.max_discount_pct THEN
    RAISE EXCEPTION 'درصد تخفیف باید بیشتر از صفر و حداکثر % باشد (سقف تنظیمات).', app.fa_number(s.max_discount_pct) USING ERRCODE = '22023';
  END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 30 THEN RAISE EXCEPTION 'مدت پیشنهاد ۱ تا ۳۰ روز است.' USING ERRCODE = '22023'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  v_ids := CASE WHEN cardinality(p_product_ids) > 0 THEN p_product_ids END;
  IF v_ids IS NOT NULL AND (cardinality(v_ids) > 50 OR (SELECT count(*) FROM public.products p WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (v_ids)) <> cardinality(v_ids)) THEN
    RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                incentive_discount_pct, expected_uplift_pct, channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, format('پیشنهاد ویژه VIP: %s٪ تخفیف%s، %s روز', app.fa_number(p_pct), CASE WHEN v_ids IS NULL THEN ' همه کالاها' ELSE ' کالاهای منتخب' END, app.fa_number(p_days)),
          CASE WHEN v_ids IS NULL THEN 'retention' ELSE 'new_arrivals' END, '{"segments": ["VIP"]}'::jsonb,
          jsonb_build_object('offer_all_vip', true, 'source', 'vip_offer', 'product_ids', coalesce(to_jsonb(v_ids), '[]'::jsonb)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'discount', p_pct, s.unproven_discount_uplift_pp, 'sms', 20, p_days, 'net_profit')
  RETURNING id INTO v_id;
  r := public.submit_campaign(v_id);
  -- GR-06 on the whole offer: the VIPs who get it without a message are only cost (kept for the owner either way)
  qt := app.vip_offer_quote(v_seller, v_id, v_today);
  UPDATE public.campaigns SET risk = jsonb_set(coalesce(risk, '{}'), '{vip_offer}', qt) WHERE seller_id = v_seller AND id = v_id;
  IF (r ->> 'accepted')::boolean IS FALSE THEN
    UPDATE public.campaigns SET status = 'cancelled' WHERE seller_id = v_seller AND id = v_id AND status = 'draft';
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', r ->> 'reason', 'quote', qt);
  END IF;
  IF (qt ->> 'expected_delta_net_profit')::numeric <= 0 THEN
    UPDATE public.campaigns SET status = 'cancelled', decision_note = 'non_incremental_profit' WHERE seller_id = v_seller AND id = v_id;
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', 'non_incremental_profit', 'quote', qt);
  END IF;
  RETURN jsonb_build_object('campaign_id', v_id, 'quote', qt) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;
ALTER FUNCTION public.vip_offer_create(numeric, uuid[], integer, text) OWNER TO app_definer;

-- what to give this customer at the till now (also for the full sale form, where the amount is typed)
CREATE OR REPLACE FUNCTION public.customer_vip_offers(p_customer uuid)
 RETURNS TABLE (campaign_id uuid, pct numeric, ends_at timestamptz, products text[])
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT o.campaign_id, o.pct, o.ends_at,
         CASE WHEN o.product_ids IS NOT NULL THEN ARRAY(SELECT p.name FROM public.products p WHERE p.id = ANY (o.product_ids) ORDER BY p.name) END
  FROM app.vip_offers_for(app.require_seller(), p_customer, now()) o
$function$;

-- per offer: who got it vs the control group (net profit per customer inside the window), and what was given
CREATE OR REPLACE FUNCTION public.vip_offer_results()
 RETURNS TABLE (campaign_id uuid, name text, status text, pct numeric, starts_at timestamptz, ends_at timestamptz,
                offered integer, control integer, redemptions integer, discount_given numeric,
                np_per_offered numeric, np_per_control numeric, quote jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH o AS (
    SELECT c.*, coalesce(c.starts_at, c.approved_at) AS t0, coalesce(c.starts_at, c.approved_at) + make_interval(days => c.attribution_window_days) AS t1
    FROM public.campaigns c WHERE c.seller_id = app.require_seller() AND (c.inclusion_rules ->> 'offer_all_vip')::boolean IS TRUE
  ), g AS (
    SELECT o.id, a.customer_id,
           CASE WHEN a.bucket < o.control_group_pct AND a.exclusion_reason IS DISTINCT FROM 'global_holdout' THEN 'control'
                WHEN a.group_name = 'treatment' OR a.exclusion_reason IN ('no_consent', 'no_phone', 'no_email', 'message_fatigue', 'recently_messaged', 'sms_undeliverable') THEN 'offered' END AS side
    FROM o JOIN public.campaign_assignments a ON a.seller_id = o.seller_id AND a.campaign_id = o.id
  ), np AS (
    SELECT g.id, g.side, g.customer_id, coalesce(sum(v.net_profit), 0) AS np
    FROM g JOIN o ON o.id = g.id
    LEFT JOIN public.v_valid_invoices v ON v.seller_id = o.seller_id AND v.customer_id = g.customer_id AND o.t0 IS NOT NULL AND v.purchased_at >= o.t0 AND v.purchased_at < o.t1
    WHERE g.side IS NOT NULL GROUP BY 1, 2, 3
  )
  SELECT o.id, o.name, o.status, o.incentive_discount_pct, o.t0, o.t1,
         (SELECT count(*) FROM np WHERE np.id = o.id AND side = 'offered')::integer,
         (SELECT count(*) FROM np WHERE np.id = o.id AND side = 'control')::integer,
         (SELECT count(*) FROM public.vip_offer_redemptions x WHERE x.campaign_id = o.id)::integer,
         (SELECT coalesce(sum(x.discount_amount), 0) FROM public.vip_offer_redemptions x WHERE x.campaign_id = o.id),
         (SELECT round(avg(np.np), 0) FROM np WHERE np.id = o.id AND side = 'offered'),
         (SELECT round(avg(np.np), 0) FROM np WHERE np.id = o.id AND side = 'control'),
         o.risk -> 'vip_offer'
  FROM o ORDER BY o.created_at DESC LIMIT 20
$function$;

REVOKE ALL ON FUNCTION public.vip_offer_create(numeric, uuid[], integer, text), public.customer_vip_offers(uuid), public.vip_offer_results() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.vip_offer_create(numeric, uuid[], integer, text), public.customer_vip_offers(uuid), public.vip_offer_results() TO authenticated;

CREATE OR REPLACE FUNCTION public.quick_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_phone text := app.normalize_phone(nullif(btrim(p ->> 'phone'), ''));
  v_name text := nullif(btrim(p ->> 'name'), ''); v_channel text := nullif(p ->> 'channel', ''); v_pay text := coalesce(p ->> 'pay', 'cash');
  v_cust uuid; v_new boolean := false; v_total numeric := 0; v_disc numeric := coalesce(app.parse_amount(p ->> 'discount_amount'), 0);
  v_consent boolean := coalesce((p ->> 'consent_sms')::boolean, false); v_consent_pending boolean := false;
  x jsonb; pr public.products%ROWTYPE; v_q integer; r jsonb;
  v_items jsonb := '[]'::jsonb; v_price numeric; v_off record; v_line_disc numeric; v_redeem jsonb := '[]'::jsonb;
BEGIN
  IF v_pay NOT IN ('cash', 'pos', 'bank', 'credit') THEN RAISE EXCEPTION 'روش پرداخت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_channel IS NOT NULL AND v_channel NOT IN ('instagram', 'telegram', 'marketplace', 'referral', 'direct', 'offline', 'other') THEN
    RAISE EXCEPTION 'کانال نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(p ->> 'phone'), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).' USING ERRCODE = '22023'; END IF;
  IF v_pay = 'credit' AND v_phone IS NULL THEN RAISE EXCEPTION 'برای فروش نسیه شماره مشتری لازم است.' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm = v_phone AND erased_at IS NULL
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
      -- a new customer's consent is what they said now (the consent history records it); default no
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, marketing_consent, consent_sms)
      VALUES (v_seller, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), left(v_name, 80), v_phone, v_channel, v_consent, v_consent)
      RETURNING id INTO v_cust;
      v_new := true;
    ELSE
      IF v_name IS NOT NULL THEN
        UPDATE public.customers SET first_name = left(v_name, 80) WHERE seller_id = v_seller AND id = v_cust AND first_name IS NULL;
      END IF;
      -- an existing customer without consent (never asked, or opted out): only the owner, with evidence, on the
      -- customer's page (record_consent_opt_in, 0009) — a tick at the till is not enough; say so
      v_consent_pending := v_consent AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust AND consent_sms AND marketing_consent);
    END IF;
  END IF;

  -- what will be paid now: the goods at the prices acc_sale will use, less the discount
  -- 0125: a VIP customer with an approved VIP offer gets its discount on the products it covers, worked out here (never
  -- typed at the till); the redemption is recorded with the invoice below
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_line_disc := 0;
    IF v_cust IS NOT NULL THEN
      SELECT o.campaign_id, o.pct INTO v_off FROM app.vip_offers_for(v_seller, v_cust, now()) o
       WHERE o.product_ids IS NULL OR pr.id = ANY (o.product_ids) ORDER BY o.pct DESC LIMIT 1;
      IF FOUND THEN
        v_line_disc := round(coalesce(v_q, 0) * v_price * v_off.pct / 100, 0);
        v_redeem := v_redeem || jsonb_build_object('campaign_id', v_off.campaign_id, 'discount', v_line_disc);
      END IF;
    END IF;
    v_items := v_items || (x || jsonb_build_object('discount_amount', v_line_disc));
    v_total := v_total + coalesce(v_q, 0) * v_price - v_line_disc;
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', v_items,
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  -- one row per offer used on this invoice (a repeated call with the same key reuses the invoice and adds nothing)
  IF NOT coalesce((r ->> 'reused')::boolean, false) THEN
    INSERT INTO public.vip_offer_redemptions (seller_id, campaign_id, invoice_id, customer_id, discount_amount)
    SELECT v_seller, (e ->> 'campaign_id')::uuid, (r ->> 'invoice_id')::uuid, v_cust, sum((e ->> 'discount')::numeric)
    FROM jsonb_array_elements(v_redeem) e GROUP BY 2 HAVING sum((e ->> 'discount')::numeric) > 0;
  END IF;
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending,
                                 'vip_discount', (SELECT coalesce(sum((e ->> 'discount')::numeric), 0) FROM jsonb_array_elements(v_redeem) e));
END
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.vip_offer_redemptions) OR EXISTS (SELECT 1 FROM public.campaigns WHERE (inclusion_rules ->> 'offer_all_vip')::boolean IS TRUE))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'VIP offers exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.quick_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_phone text := app.normalize_phone(nullif(btrim(p ->> 'phone'), ''));
  v_name text := nullif(btrim(p ->> 'name'), ''); v_channel text := nullif(p ->> 'channel', ''); v_pay text := coalesce(p ->> 'pay', 'cash');
  v_cust uuid; v_new boolean := false; v_total numeric := 0; v_disc numeric := coalesce(app.parse_amount(p ->> 'discount_amount'), 0);
  v_consent boolean := coalesce((p ->> 'consent_sms')::boolean, false); v_consent_pending boolean := false;
  x jsonb; pr public.products%ROWTYPE; v_q integer; r jsonb;
BEGIN
  IF v_pay NOT IN ('cash', 'pos', 'bank', 'credit') THEN RAISE EXCEPTION 'روش پرداخت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_channel IS NOT NULL AND v_channel NOT IN ('instagram', 'telegram', 'marketplace', 'referral', 'direct', 'offline', 'other') THEN
    RAISE EXCEPTION 'کانال نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(p ->> 'phone'), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).' USING ERRCODE = '22023'; END IF;
  IF v_pay = 'credit' AND v_phone IS NULL THEN RAISE EXCEPTION 'برای فروش نسیه شماره مشتری لازم است.' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm = v_phone AND erased_at IS NULL
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
      -- a new customer's consent is what they said now (the consent history records it); default no
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, marketing_consent, consent_sms)
      VALUES (v_seller, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), left(v_name, 80), v_phone, v_channel, v_consent, v_consent)
      RETURNING id INTO v_cust;
      v_new := true;
    ELSE
      IF v_name IS NOT NULL THEN
        UPDATE public.customers SET first_name = left(v_name, 80) WHERE seller_id = v_seller AND id = v_cust AND first_name IS NULL;
      END IF;
      -- an existing customer without consent (never asked, or opted out): only the owner, with evidence, on the
      -- customer's page (record_consent_opt_in, 0009) — a tick at the till is not enough; say so
      v_consent_pending := v_consent AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust AND consent_sms AND marketing_consent);
    END IF;
  END IF;

  -- what will be paid now: the goods at the prices acc_sale will use, less the discount
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_total := v_total + coalesce(v_q, 0) * round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', coalesce(p -> 'items', '[]'),
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending);
END
$function$;
DROP FUNCTION IF EXISTS public.vip_offer_results();
DROP FUNCTION IF EXISTS public.customer_vip_offers(uuid);
DROP FUNCTION IF EXISTS public.vip_offer_create(numeric, uuid[], integer, text);
DROP FUNCTION IF EXISTS app.vip_offer_quote(uuid, uuid, date);
DROP FUNCTION IF EXISTS app.vip_offers_for(uuid, uuid, timestamptz);
DROP TABLE IF EXISTS public.vip_offer_redemptions;
