-- =============================================================================
-- 20261005000180_store_size_pricing
-- A bigger store is more work: the subscription is priced by the store's size,
-- measured by the app itself, never by a figure the seller types (profit, a
-- goal). No reckoning at the end of a term.
-- - billing_size_bands (set by the operator): from how many valid sales
--   invoices a month, and the price multiplier. Seeded: small (from 0) ×1,
--   medium (600+) ×1.5, large (2,000+) ×2.5.
-- - app.store_size(): the claimed store's size at the moment of the quote:
--   valid completed invoices of the last 90 days, a month = count × 30 / days;
--   a store with less than 90 days of sales: over the days it has (the trial),
--   and under 50 invoices the smallest band. Evidence returned (GR-09).
-- - app.billing_price: list = monthly price × multiplier × months for a tiered
--   plan (one with a floor); the floor (billing_plans.floor_monthly_toman,
--   5,000,000 on the three tiers) is the small store's price and no code goes
--   under it. The band, multiplier and evidence are locked on the payment:
--   paid at the start of the term; the next renewal is priced afresh.
-- - The success fee (0178) is switched off on the three tiers (rate NULL): the
--   price no longer depends on figures the seller enters. Its tables and
--   functions stay (the operator may turn it on for a plan).
-- - operator_set_size_band(key, min, multiplier); the bands in the operator's
--   billing state.
-- Down: 0178's bodies back, the success fee rates back where still off; refused
-- while payments with a size band exist (unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.billing_size_bands (
  key                   text PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]{1,30}$'),
  name_fa               text NOT NULL CHECK (length(btrim(name_fa)) BETWEEN 1 AND 40),
  min_monthly_invoices  integer NOT NULL CHECK (min_monthly_invoices >= 0),
  multiplier            numeric(4, 2) NOT NULL CHECK (multiplier BETWEEN 1 AND 10),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT billing_size_bands_min_unique UNIQUE (min_monthly_invoices)
);
COMMENT ON TABLE public.billing_size_bands IS 'store size bands and their price multiplier (0180); set by the operator; a price list, the same for everyone';
INSERT INTO public.billing_size_bands (key, name_fa, min_monthly_invoices, multiplier) VALUES
  ('small', 'کوچک', 0, 1), ('medium', 'متوسط', 600, 1.5), ('large', 'بزرگ', 2000, 2.5);
ALTER TABLE public.billing_size_bands ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_size_bands_read ON public.billing_size_bands FOR SELECT TO authenticated, app_definer USING (true);
REVOKE ALL ON public.billing_size_bands FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_size_bands TO authenticated, app_definer;

ALTER TABLE public.billing_plans
  ADD COLUMN floor_monthly_toman bigint CONSTRAINT billing_plans_floor_monthly_check CHECK (floor_monthly_toman > 0);
UPDATE public.billing_plans SET floor_monthly_toman = 5000000 WHERE key IN ('base', 'support', 'premium');
ALTER TABLE public.billing_plans DROP CONSTRAINT billing_plans_floor;
ALTER TABLE public.billing_plans ADD CONSTRAINT billing_plans_floor
  CHECK (floor_monthly_toman IS NULL OR monthly_toman IS NULL OR monthly_toman >= floor_monthly_toman);
COMMENT ON COLUMN public.billing_plans.floor_monthly_toman IS 'the lowest monthly price of a tiered plan (0180); NULL = not priced by store size';
-- 0180: the price no longer depends on figures the seller enters
UPDATE public.billing_plans SET success_rate_pct = NULL WHERE key IN ('base', 'support', 'premium');

ALTER TABLE public.billing_payments
  ADD COLUMN size_band text,
  ADD COLUMN size_multiplier numeric(4, 2) CONSTRAINT billing_payments_size_multiplier_check CHECK (size_multiplier BETWEEN 1 AND 10),
  ADD COLUMN size_evidence jsonb;
COMMENT ON COLUMN public.billing_payments.size_band IS 'the store size band the price was computed with, locked at the start of the term (0180)';

-- the claimed store's size now (see the header); never another store's
CREATE FUNCTION app.store_size()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.current_seller_id(); v_n integer := 0; v_first timestamptz; v_days integer; v_monthly integer; v_basis text;
  b public.billing_size_bands%ROWTYPE;
BEGIN
  IF v_seller IS NOT NULL THEN
    SELECT min(i.purchased_at) INTO v_first FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < now();
    SELECT count(*) INTO v_n FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= now() - interval '90 days' AND i.purchased_at < now();
  END IF;
  v_days := CASE WHEN v_first IS NULL THEN 0 ELSE least(90, greatest(1, ceil(extract(epoch FROM now() - v_first) / 86400)::integer)) END;
  IF v_first IS NULL OR (v_days < 90 AND v_n < 50) THEN
    v_basis := 'new_store';
    SELECT * INTO b FROM public.billing_size_bands ORDER BY min_monthly_invoices LIMIT 1;
  ELSE
    v_basis := CASE WHEN v_days < 90 THEN 'short_history' ELSE 'last_90_days' END;
    v_monthly := round(v_n * 30.0 / v_days);
    SELECT * INTO b FROM public.billing_size_bands WHERE min_monthly_invoices <= v_monthly ORDER BY min_monthly_invoices DESC LIMIT 1;
  END IF;
  RETURN jsonb_build_object('band', b.key, 'name_fa', b.name_fa, 'multiplier', coalesce(b.multiplier, 1), 'invoices', v_n, 'days', v_days,
    'monthly_invoices', v_monthly, 'basis', v_basis, 'measured_at', now(),
    'rule', 'valid completed invoices of the last 90 days (or of the days the store has), a month = count × 30 ÷ days; '
         || 'under 50 invoices before 90 days: the smallest band; the band = the highest one whose minimum is reached');
END
$function$;
REVOKE ALL ON FUNCTION app.store_size() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.store_size() TO authenticated, app_definer;

-- the price of one subscription: list price (× the store's size for a tiered plan), the duration's discount, then the
-- code's; a code never takes a tiered plan under its floor (the floor after the duration discount). Rounded to the toman.
CREATE OR REPLACE FUNCTION app.billing_price(p_plan text, p_months integer, p_coupon text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE pl public.billing_plans%ROWTYPE; v_dur numeric; c public.billing_coupons%ROWTYPE; v_code text := nullif(upper(btrim(p_coupon)), '');
  v_list numeric; v_amount numeric; v_floor numeric; v_size jsonb; v_mult numeric := 1;
BEGIN
  SELECT * INTO pl FROM public.billing_plans WHERE key = p_plan AND active;
  IF pl.monthly_toman IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'plan'); END IF;
  SELECT discount_pct INTO v_dur FROM public.billing_durations WHERE months = p_months AND active;
  IF v_dur IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'months'); END IF;
  IF v_code IS NOT NULL THEN
    SELECT * INTO c FROM public.billing_coupons WHERE code = v_code;
    IF NOT FOUND OR NOT c.active OR (c.valid_until IS NOT NULL AND c.valid_until < now())
       OR (c.max_redemptions IS NOT NULL AND c.redeemed >= c.max_redemptions)
       OR (c.months IS NOT NULL AND NOT (p_months = ANY (c.months))) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'coupon');
    END IF;
  END IF;
  IF pl.floor_monthly_toman IS NOT NULL THEN
    v_size := app.store_size();
    v_mult := (v_size ->> 'multiplier')::numeric;
  END IF;
  v_list := round(pl.monthly_toman * v_mult) * p_months * 10;
  v_amount := round(v_list * (1 - v_dur / 100) * (1 - coalesce(c.percent_off, 0) / 100) / 10) * 10;
  IF pl.floor_monthly_toman IS NOT NULL THEN
    v_floor := round(pl.floor_monthly_toman * p_months * 10 * (1 - v_dur / 100) / 10) * 10;
    v_amount := greatest(v_amount, least(v_floor, round(v_list * (1 - v_dur / 100) / 10) * 10));
  END IF;
  RETURN jsonb_build_object('ok', true, 'list_rial', v_list, 'amount_rial', v_amount, 'duration_pct', v_dur,
                            'coupon', CASE WHEN v_code IS NOT NULL THEN v_code END, 'coupon_pct', c.percent_off,
                            'support', pl.support, 'success_rate_pct', pl.success_rate_pct, 'success_cap_multiple', pl.success_cap_multiple,
                            'size', v_size);
END
$function$;

CREATE OR REPLACE FUNCTION public.billing_start(p_plan text, p_months integer, p_gateway text, p_key text, p_coupon text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); q jsonb; r public.billing_payments%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اشتراک را پرداخت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO r FROM public.billing_payments WHERE seller_id = v_seller AND idempotency_key = p_key;
  IF NOT FOUND THEN
    -- 0178: a new term is sold once the success fee of the last one is settled
    IF EXISTS (SELECT 1 FROM public.success_fees f WHERE f.status = 'due') THEN
      RAISE EXCEPTION 'اول سهم موفقیت دوره قبل را پرداخت کنید (در همین صفحه).' USING ERRCODE = '22023';
    END IF;
    q := app.billing_price(p_plan, p_months, p_coupon);
    IF NOT (q ->> 'ok')::boolean THEN
      RAISE EXCEPTION '%', CASE q ->> 'reason' WHEN 'plan' THEN 'این اشتراک فعلاً فروخته نمی‌شود.'
                               WHEN 'months' THEN 'این مدت اشتراک فعلاً فروخته نمی‌شود.'
                               ELSE 'کد تخفیف معتبر نیست، تمام شده یا برای این مدت نیست.' END USING ERRCODE = '22023';
    END IF;
    -- 0180: the store's size band is locked on the payment with its evidence
    INSERT INTO public.billing_payments (seller_id, plan_key, months, amount_rial, list_amount_rial, duration_discount_pct, coupon_code, coupon_percent,
                                         gateway, idempotency_key, created_by, size_band, size_multiplier, size_evidence)
    VALUES (v_seller, p_plan, p_months, (q ->> 'amount_rial')::bigint, (q ->> 'list_rial')::bigint, (q ->> 'duration_pct')::numeric,
            q ->> 'coupon', (q ->> 'coupon_pct')::numeric, p_gateway, p_key, app.current_user_id(),
            q -> 'size' ->> 'band', (q -> 'size' ->> 'multiplier')::numeric, q -> 'size')
    RETURNING * INTO r;
  END IF;
  RETURN jsonb_build_object('id', r.id, 'amount_rial', r.amount_rial, 'status', r.status, 'authority', r.authority, 'months', r.months,
                            'size_band', r.size_band);
END
$function$;

-- the floor holds in the operator's price form (0180: the plan's own floor)
CREATE OR REPLACE FUNCTION public.operator_set_plan(p_key text, p_name text, p_monthly_toman bigint, p_active boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_floor bigint;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_active AND (p_monthly_toman IS NULL OR p_monthly_toman <= 0) THEN RAISE EXCEPTION 'برای فروش، قیمت ماهانه را وارد کنید.' USING ERRCODE = '22023'; END IF;
  SELECT floor_monthly_toman INTO v_floor FROM public.billing_plans WHERE key = p_key;
  IF p_monthly_toman < v_floor THEN
    RAISE EXCEPTION 'این اشتراک کف دارد: ماهی % تومان.', to_char(v_floor, 'FM999,999,999,999') USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.billing_plans (key, name_fa, monthly_toman, active) VALUES (p_key, btrim(p_name), p_monthly_toman, p_active)
  ON CONFLICT (key) DO UPDATE SET name_fa = EXCLUDED.name_fa, monthly_toman = EXCLUDED.monthly_toman, active = EXCLUDED.active;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'plan.set', jsonb_build_object('key', p_key, 'name', p_name, 'monthly_toman', p_monthly_toman, 'active', p_active));
END
$function$;

CREATE FUNCTION public.operator_set_size_band(p_key text, p_min integer, p_multiplier numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_key = 'small' AND p_min <> 0 THEN RAISE EXCEPTION 'کوچک‌ترین اندازه از صفر شروع می‌شود.' USING ERRCODE = '22023'; END IF;
  IF p_min IS NULL OR p_min < 0 OR p_multiplier IS NULL OR p_multiplier NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'حداقل فاکتور ماهانه صفر یا بیشتر و ضریب بین ۱ و ۱۰ باشد.' USING ERRCODE = '22023';
  END IF;
  UPDATE public.billing_size_bands SET min_monthly_invoices = p_min, multiplier = p_multiplier, updated_at = now() WHERE key = p_key;
  IF NOT FOUND THEN RAISE EXCEPTION 'این اندازه پیدا نشد.' USING ERRCODE = '22023'; END IF;
  -- a bigger store never pays a smaller multiplier
  IF EXISTS (SELECT 1 FROM public.billing_size_bands a JOIN public.billing_size_bands b ON a.min_monthly_invoices < b.min_monthly_invoices
              WHERE a.multiplier > b.multiplier) THEN
    RAISE EXCEPTION 'ضریب اندازه بزرگ‌تر نباید از اندازه کوچک‌تر کمتر باشد.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'size_band.set', jsonb_build_object('key', p_key, 'min', p_min, 'multiplier', p_multiplier));
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_size_band(text, integer, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_size_band(text, integer, numeric) TO authenticated;

-- the operator's view, with the size bands and each payment's band
CREATE OR REPLACE FUNCTION public.operator_billing_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'plans', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.monthly_toman NULLS LAST, p.key), '[]') FROM public.billing_plans p),
    'durations', (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.months), '[]') FROM public.billing_durations d),
    'size_bands', (SELECT coalesce(jsonb_agg(to_jsonb(b) ORDER BY b.min_monthly_invoices), '[]') FROM public.billing_size_bands b),
    'coupons', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.created_at DESC), '[]') FROM public.billing_coupons c),
    'stores', (SELECT coalesce(jsonb_object_agg(st, n), '{}') FROM (
                 SELECT app.subscription_state(s.id) ->> 'state' AS st, count(*) AS n FROM public.sellers s WHERE s.status = 'active' GROUP BY 1) x),
    'paid_30d_rial', (SELECT coalesce(sum(amount_rial), 0) FROM public.billing_payments WHERE status = 'paid' AND paid_at > now() - interval '30 days'),
    'payments', (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
                   SELECT p.created_at, s.name AS store, p.months, p.list_amount_rial, p.amount_rial, p.coupon_code, p.status, p.ref_id, p.kind,
                          p.plan_key, p.size_band
                   FROM public.billing_payments p JOIN public.sellers s ON s.id = p.seller_id ORDER BY p.created_at DESC LIMIT 50) x),
    'fees', (SELECT coalesce(jsonb_agg(x ORDER BY x.computed_at DESC), '[]') FROM (
               SELECT f.id, s.name AS store, f.plan_key, f.period_start, f.period_end, f.actual, f.baseline, f.target, f.achievement,
                      f.fee_toman, f.status, f.waive_reason, f.computed_at
               FROM public.success_fees f JOIN public.sellers s ON s.id = f.seller_id ORDER BY f.computed_at DESC LIMIT 50) x));
END
$function$;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.billing_payments WHERE size_band IS NOT NULL) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'payments priced by store size exist; revert with --allow-data-loss to drop their size';
  END IF;
END $$;
-- the bodies of 0178 back
CREATE OR REPLACE FUNCTION app.billing_price(p_plan text, p_months integer, p_coupon text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE pl public.billing_plans%ROWTYPE; v_dur numeric; c public.billing_coupons%ROWTYPE; v_code text := nullif(upper(btrim(p_coupon)), '');
  v_list numeric; v_amount numeric; v_floor numeric;
BEGIN
  SELECT * INTO pl FROM public.billing_plans WHERE key = p_plan AND active;
  IF pl.monthly_toman IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'plan'); END IF;
  SELECT discount_pct INTO v_dur FROM public.billing_durations WHERE months = p_months AND active;
  IF v_dur IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'months'); END IF;
  IF v_code IS NOT NULL THEN
    SELECT * INTO c FROM public.billing_coupons WHERE code = v_code;
    IF NOT FOUND OR NOT c.active OR (c.valid_until IS NOT NULL AND c.valid_until < now())
       OR (c.max_redemptions IS NOT NULL AND c.redeemed >= c.max_redemptions)
       OR (c.months IS NOT NULL AND NOT (p_months = ANY (c.months))) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'coupon');
    END IF;
  END IF;
  v_list := pl.monthly_toman * p_months * 10;
  v_amount := round(v_list * (1 - v_dur / 100) * (1 - coalesce(c.percent_off, 0) / 100) / 10) * 10;
  IF pl.success_rate_pct IS NOT NULL THEN
    v_floor := round(5000000 * p_months * 10 * (1 - v_dur / 100) / 10) * 10;
    v_amount := greatest(v_amount, least(v_floor, round(v_list * (1 - v_dur / 100) / 10) * 10));
  END IF;
  RETURN jsonb_build_object('ok', true, 'list_rial', v_list, 'amount_rial', v_amount, 'duration_pct', v_dur,
                            'coupon', CASE WHEN v_code IS NOT NULL THEN v_code END, 'coupon_pct', c.percent_off,
                            'support', pl.support, 'success_rate_pct', pl.success_rate_pct, 'success_cap_multiple', pl.success_cap_multiple);
END
$function$;

CREATE OR REPLACE FUNCTION public.billing_start(p_plan text, p_months integer, p_gateway text, p_key text, p_coupon text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); q jsonb; r public.billing_payments%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اشتراک را پرداخت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO r FROM public.billing_payments WHERE seller_id = v_seller AND idempotency_key = p_key;
  IF NOT FOUND THEN
    -- 0178: a new term is sold once the success fee of the last one is settled
    IF EXISTS (SELECT 1 FROM public.success_fees f WHERE f.status = 'due') THEN
      RAISE EXCEPTION 'اول سهم موفقیت دوره قبل را پرداخت کنید (در همین صفحه).' USING ERRCODE = '22023';
    END IF;
    q := app.billing_price(p_plan, p_months, p_coupon);
    IF NOT (q ->> 'ok')::boolean THEN
      RAISE EXCEPTION '%', CASE q ->> 'reason' WHEN 'plan' THEN 'این اشتراک فعلاً فروخته نمی‌شود.'
                               WHEN 'months' THEN 'این مدت اشتراک فعلاً فروخته نمی‌شود.'
                               ELSE 'کد تخفیف معتبر نیست، تمام شده یا برای این مدت نیست.' END USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.billing_payments (seller_id, plan_key, months, amount_rial, list_amount_rial, duration_discount_pct, coupon_code, coupon_percent,
                                         gateway, idempotency_key, created_by)
    VALUES (v_seller, p_plan, p_months, (q ->> 'amount_rial')::bigint, (q ->> 'list_rial')::bigint, (q ->> 'duration_pct')::numeric,
            q ->> 'coupon', (q ->> 'coupon_pct')::numeric, p_gateway, p_key, app.current_user_id())
    RETURNING * INTO r;
  END IF;
  RETURN jsonb_build_object('id', r.id, 'amount_rial', r.amount_rial, 'status', r.status, 'authority', r.authority, 'months', r.months);
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_billing_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'plans', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.monthly_toman NULLS LAST, p.key), '[]') FROM public.billing_plans p),
    'durations', (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.months), '[]') FROM public.billing_durations d),
    'coupons', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.created_at DESC), '[]') FROM public.billing_coupons c),
    'stores', (SELECT coalesce(jsonb_object_agg(st, n), '{}') FROM (
                 SELECT app.subscription_state(s.id) ->> 'state' AS st, count(*) AS n FROM public.sellers s WHERE s.status = 'active' GROUP BY 1) x),
    'paid_30d_rial', (SELECT coalesce(sum(amount_rial), 0) FROM public.billing_payments WHERE status = 'paid' AND paid_at > now() - interval '30 days'),
    'payments', (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
                   SELECT p.created_at, s.name AS store, p.months, p.list_amount_rial, p.amount_rial, p.coupon_code, p.status, p.ref_id, p.kind
                   FROM public.billing_payments p JOIN public.sellers s ON s.id = p.seller_id ORDER BY p.created_at DESC LIMIT 50) x),
    'fees', (SELECT coalesce(jsonb_agg(x ORDER BY x.computed_at DESC), '[]') FROM (
               SELECT f.id, s.name AS store, f.plan_key, f.period_start, f.period_end, f.actual, f.baseline, f.target, f.achievement,
                      f.fee_toman, f.status, f.waive_reason, f.computed_at
               FROM public.success_fees f JOIN public.sellers s ON s.id = f.seller_id ORDER BY f.computed_at DESC LIMIT 50) x));
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_plan(p_key text, p_name text, p_monthly_toman bigint, p_active boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_active AND (p_monthly_toman IS NULL OR p_monthly_toman <= 0) THEN RAISE EXCEPTION 'برای فروش، قیمت ماهانه را وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF p_monthly_toman < 5000000 AND EXISTS (SELECT 1 FROM public.billing_plans WHERE key = p_key AND success_rate_pct IS NOT NULL) THEN
    RAISE EXCEPTION 'اشتراک با سهم موفقیت کف دارد: ماهی ۵ میلیون تومان (۱۵ میلیون برای سه ماه).' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.billing_plans (key, name_fa, monthly_toman, active) VALUES (p_key, btrim(p_name), p_monthly_toman, p_active)
  ON CONFLICT (key) DO UPDATE SET name_fa = EXCLUDED.name_fa, monthly_toman = EXCLUDED.monthly_toman, active = EXCLUDED.active;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'plan.set', jsonb_build_object('key', p_key, 'name', p_name, 'monthly_toman', p_monthly_toman, 'active', p_active));
END
$function$;

DROP FUNCTION IF EXISTS public.operator_set_size_band(text, integer, numeric);
DROP FUNCTION IF EXISTS app.store_size();
ALTER TABLE public.billing_payments DROP COLUMN IF EXISTS size_evidence, DROP COLUMN IF EXISTS size_multiplier, DROP COLUMN IF EXISTS size_band;
UPDATE public.billing_plans SET success_rate_pct = CASE key WHEN 'base' THEN 10 WHEN 'support' THEN 12 ELSE 15 END
 WHERE key IN ('base', 'support', 'premium') AND success_rate_pct IS NULL;
ALTER TABLE public.billing_plans DROP CONSTRAINT billing_plans_floor;
ALTER TABLE public.billing_plans ADD CONSTRAINT billing_plans_floor
  CHECK (success_rate_pct IS NULL OR monthly_toman IS NULL OR monthly_toman >= 5000000);
ALTER TABLE public.billing_plans DROP COLUMN IF EXISTS floor_monthly_toman;
DROP TABLE IF EXISTS public.billing_size_bands;
