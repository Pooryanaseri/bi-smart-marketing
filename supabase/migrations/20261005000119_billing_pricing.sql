-- =============================================================================
-- 20261005000119_billing_pricing
-- The app's owner (the operator, not a store) sets the price and the discounts.
-- - Subscriptions are sold for 3, 6 or 12 months (earlier 1-month payments
--   stay valid history).
-- - billing_durations: per duration a discount % (e.g. 12 months 15% off) and
--   whether it is on sale.
-- - billing_coupons: discount codes (percent off, optional expiry, optional
--   cap on uses, optional durations); a use counts when the payment is paid.
-- - billing_payments keeps the list price, the duration discount and the code
--   used: every amount can be explained.
-- - platform_operators: who runs the app (added with npm run operator:add);
--   operator_* functions (operator only, logged in operator_audit) read the
--   billing overview and change prices, durations and codes.
-- - billing_quote(plan, months, code): the price a store would pay, the same
--   computation billing_start uses (the amount is never taken from the browser).
-- Down: restores 0116's billing_start/billing_confirm; refused while payments
-- of 6 months, coupons, operators or discounted payments exist (unless
-- --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.billing_payments DROP CONSTRAINT billing_payments_months_check;
ALTER TABLE public.billing_payments ADD CONSTRAINT billing_payments_months_check CHECK (months IN (1, 3, 6, 12));
ALTER TABLE public.billing_payments
  ADD COLUMN list_amount_rial bigint CHECK (list_amount_rial > 0),
  ADD COLUMN duration_discount_pct numeric(5, 2) NOT NULL DEFAULT 0 CHECK (duration_discount_pct >= 0 AND duration_discount_pct <= 90),
  ADD COLUMN coupon_code text,
  ADD COLUMN coupon_percent numeric(5, 2) CHECK (coupon_percent > 0 AND coupon_percent <= 90);
COMMENT ON COLUMN public.billing_payments.list_amount_rial IS 'price before discounts (0119): monthly price x months';

CREATE TABLE public.billing_durations (
  months        integer PRIMARY KEY CHECK (months IN (3, 6, 12)),
  discount_pct  numeric(5, 2) NOT NULL DEFAULT 0 CHECK (discount_pct >= 0 AND discount_pct <= 90),
  active        boolean NOT NULL DEFAULT true,
  updated_at    timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.billing_durations IS 'subscription lengths on sale and their discount (0119); set by the operator';
INSERT INTO public.billing_durations (months) VALUES (3), (6), (12);
ALTER TABLE public.billing_durations ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_durations_on_sale ON public.billing_durations FOR SELECT TO authenticated USING (active);
CREATE POLICY billing_durations_definer ON public.billing_durations FOR SELECT TO app_definer USING (active);
REVOKE ALL ON public.billing_durations FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_durations TO authenticated, app_definer;

CREATE TABLE public.billing_coupons (
  code             text PRIMARY KEY CHECK (code ~ '^[A-Z0-9]{4,20}$'),
  percent_off      numeric(5, 2) NOT NULL CHECK (percent_off > 0 AND percent_off <= 90),
  max_redemptions  integer CHECK (max_redemptions > 0),
  redeemed         integer NOT NULL DEFAULT 0 CHECK (redeemed >= 0),
  valid_until      timestamptz,
  months           integer[] CHECK (months <@ ARRAY[3, 6, 12]),
  active           boolean NOT NULL DEFAULT true,
  note             text CHECK (length(note) <= 200),
  created_at       timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.billing_coupons IS 'discount codes for the subscription (0119); operator only; stores never read the list';
CREATE INDEX idx_billing_coupons_created ON public.billing_coupons (created_at);
ALTER TABLE public.billing_coupons ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_coupons_none ON public.billing_coupons FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
REVOKE ALL ON public.billing_coupons FROM PUBLIC, anon, authenticated;

CREATE TABLE public.platform_operators (
  user_id   uuid PRIMARY KEY,
  added_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.platform_operators IS 'who runs the app (0119): prices, durations, discount codes; added by npm run operator:add';
ALTER TABLE public.platform_operators ENABLE ROW LEVEL SECURITY;
CREATE POLICY platform_operators_none ON public.platform_operators FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
REVOKE ALL ON public.platform_operators FROM PUBLIC, anon, authenticated;

CREATE TABLE public.operator_audit (
  id       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id  uuid NOT NULL,
  action   text NOT NULL,
  detail   jsonb NOT NULL,
  at       timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.operator_audit IS 'every price, duration or code change by an operator (0119)';
CREATE INDEX idx_operator_audit_at ON public.operator_audit (at);
ALTER TABLE public.operator_audit ENABLE ROW LEVEL SECURITY;
CREATE POLICY operator_audit_none ON public.operator_audit FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
REVOKE ALL ON public.operator_audit FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION app.is_operator()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT EXISTS (SELECT 1 FROM public.platform_operators o WHERE o.user_id = app.current_user_id())
$function$;
REVOKE ALL ON FUNCTION app.is_operator() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.is_operator() TO authenticated;

CREATE OR REPLACE FUNCTION public.am_operator()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$ SELECT app.is_operator() $function$;
REVOKE ALL ON FUNCTION public.am_operator() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.am_operator() TO authenticated;

-- the price of one subscription: list price, the duration's discount, then the code's; rounded to the toman.
-- Returns {ok, list_rial, amount_rial, duration_pct, coupon_pct, coupon} or {ok: false, reason}.
CREATE OR REPLACE FUNCTION app.billing_price(p_plan text, p_months integer, p_coupon text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_price bigint; v_dur numeric; c public.billing_coupons%ROWTYPE; v_code text := nullif(upper(btrim(p_coupon)), '');
  v_list numeric; v_amount numeric;
BEGIN
  SELECT monthly_toman INTO v_price FROM public.billing_plans WHERE key = p_plan AND active;
  IF v_price IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'plan'); END IF;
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
  v_list := v_price * p_months * 10;
  v_amount := round(v_list * (1 - v_dur / 100) * (1 - coalesce(c.percent_off, 0) / 100) / 10) * 10;
  RETURN jsonb_build_object('ok', true, 'list_rial', v_list, 'amount_rial', v_amount, 'duration_pct', v_dur,
                            'coupon', CASE WHEN v_code IS NOT NULL THEN v_code END, 'coupon_pct', c.percent_off);
END
$function$;
REVOKE ALL ON FUNCTION app.billing_price(text, integer, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.billing_price(text, integer, text) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.billing_quote(p_plan text, p_months integer, p_coupon text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$ SELECT CASE WHEN app.require_seller() IS NOT NULL THEN app.billing_price(p_plan, p_months, p_coupon) END $function$;
REVOKE ALL ON FUNCTION public.billing_quote(text, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.billing_quote(text, integer, text) TO authenticated;

DROP FUNCTION public.billing_start(text, integer, text, text);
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
ALTER FUNCTION public.billing_start(text, integer, text, text, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.billing_start(text, integer, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.billing_start(text, integer, text, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.billing_confirm(p_authority text, p_ref_id text, p_ok boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE p public.billing_payments%ROWTYPE; v_until timestamptz;
BEGIN
  SELECT * INTO p FROM public.billing_payments WHERE authority = p_authority FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown'); END IF;
  IF p.status <> 'pending' THEN   -- the gateway may send the payer back twice: once is enough
    RETURN jsonb_build_object('status', p.status, 'paid_until', (SELECT paid_until FROM public.subscriptions WHERE seller_id = p.seller_id));
  END IF;
  IF NOT p_ok OR p_ref_id IS NULL OR btrim(p_ref_id) = '' THEN
    UPDATE public.billing_payments SET status = 'failed' WHERE id = p.id;
    RETURN jsonb_build_object('status', 'failed');
  END IF;
  UPDATE public.billing_payments SET status = 'paid', ref_id = p_ref_id, paid_at = now() WHERE id = p.id;
  -- a code counts as used only by a payment that went through (0119)
  IF p.coupon_code IS NOT NULL THEN UPDATE public.billing_coupons SET redeemed = redeemed + 1 WHERE code = p.coupon_code; END IF;
  -- paid time starts after what is already covered (the trial or an earlier payment), so nothing is lost
  INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until)
  VALUES (p.seller_id, p.plan_key, now(), now() + make_interval(months => p.months))
  ON CONFLICT (seller_id) DO UPDATE SET plan_key = EXCLUDED.plan_key, updated_at = now(),
    paid_until = greatest(now(), public.subscriptions.trial_ends_at, coalesce(public.subscriptions.paid_until, now())) + make_interval(months => p.months)
  RETURNING paid_until INTO v_until;
  PERFORM app.audit_append(p.seller_id, 'billing.paid', 'billing_payment', p.id, NULL,
    jsonb_build_object('months', p.months, 'amount_rial', p.amount_rial, 'list_rial', p.list_amount_rial, 'coupon', p.coupon_code,
                       'ref_id', p_ref_id, 'paid_until', v_until));
  RETURN jsonb_build_object('status', 'paid', 'paid_until', v_until);
END
$function$;

-- the operator's view: plans, durations, codes, how many stores are in each state, recent payments
CREATE OR REPLACE FUNCTION public.operator_billing_state()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'plans', (SELECT coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.key), '[]') FROM public.billing_plans p),
    'durations', (SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d.months), '[]') FROM public.billing_durations d),
    'coupons', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.created_at DESC), '[]') FROM public.billing_coupons c),
    'stores', (SELECT coalesce(jsonb_object_agg(st, n), '{}') FROM (
                 SELECT app.subscription_state(s.id) ->> 'state' AS st, count(*) AS n FROM public.sellers s WHERE s.status = 'active' GROUP BY 1) x),
    'paid_30d_rial', (SELECT coalesce(sum(amount_rial), 0) FROM public.billing_payments WHERE status = 'paid' AND paid_at > now() - interval '30 days'),
    'payments', (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
                   SELECT p.created_at, s.name AS store, p.months, p.list_amount_rial, p.amount_rial, p.coupon_code, p.status, p.ref_id
                   FROM public.billing_payments p JOIN public.sellers s ON s.id = p.seller_id ORDER BY p.created_at DESC LIMIT 50) x));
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
  INSERT INTO public.billing_plans (key, name_fa, monthly_toman, active) VALUES (p_key, btrim(p_name), p_monthly_toman, p_active)
  ON CONFLICT (key) DO UPDATE SET name_fa = EXCLUDED.name_fa, monthly_toman = EXCLUDED.monthly_toman, active = EXCLUDED.active;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'plan.set', jsonb_build_object('key', p_key, 'name', p_name, 'monthly_toman', p_monthly_toman, 'active', p_active));
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_duration(p_months integer, p_discount_pct numeric, p_active boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  UPDATE public.billing_durations SET discount_pct = p_discount_pct, active = p_active, updated_at = now() WHERE months = p_months;
  IF NOT FOUND THEN RAISE EXCEPTION 'مدت باید ۳، ۶ یا ۱۲ ماه باشد.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'duration.set', jsonb_build_object('months', p_months, 'discount_pct', p_discount_pct, 'active', p_active));
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_save_coupon(p_code text, p_percent numeric, p_max integer, p_valid_until timestamptz, p_months integer[], p_active boolean, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_code text := upper(btrim(p_code));
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.billing_coupons (code, percent_off, max_redemptions, valid_until, months, active, note)
  VALUES (v_code, p_percent, p_max, p_valid_until, nullif(p_months, '{}'), p_active, nullif(btrim(p_note), ''))
  ON CONFLICT (code) DO UPDATE SET percent_off = EXCLUDED.percent_off, max_redemptions = EXCLUDED.max_redemptions,
    valid_until = EXCLUDED.valid_until, months = EXCLUDED.months, active = EXCLUDED.active, note = EXCLUDED.note;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'coupon.save', jsonb_build_object('code', v_code, 'percent', p_percent, 'max', p_max, 'valid_until', p_valid_until,
                                                                   'months', p_months, 'active', p_active));
END
$function$;

REVOKE ALL ON FUNCTION public.operator_billing_state(), public.operator_set_plan(text, text, bigint, boolean),
  public.operator_set_duration(integer, numeric, boolean), public.operator_save_coupon(text, numeric, integer, timestamptz, integer[], boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_billing_state(), public.operator_set_plan(text, text, bigint, boolean),
  public.operator_set_duration(integer, numeric, boolean), public.operator_save_coupon(text, numeric, integer, timestamptz, integer[], boolean, text) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

-- app_definer owns functions in schema public again: CREATE while ownership moves, revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;   -- ownership moves back to app_definer (see Up)
DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.billing_payments WHERE months = 6 OR coupon_code IS NOT NULL OR duration_discount_pct > 0)
      OR EXISTS (SELECT 1 FROM public.billing_coupons) OR EXISTS (SELECT 1 FROM public.platform_operators) OR EXISTS (SELECT 1 FROM public.operator_audit))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'discounted or 6-month payments, coupons or operators exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.operator_save_coupon(text, numeric, integer, timestamptz, integer[], boolean, text);
DROP FUNCTION IF EXISTS public.operator_set_duration(integer, numeric, boolean);
DROP FUNCTION IF EXISTS public.operator_set_plan(text, text, bigint, boolean);
DROP FUNCTION IF EXISTS public.operator_billing_state();
CREATE OR REPLACE FUNCTION public.billing_confirm(p_authority text, p_ref_id text, p_ok boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE p public.billing_payments%ROWTYPE; v_until timestamptz;
BEGIN
  SELECT * INTO p FROM public.billing_payments WHERE authority = p_authority FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown'); END IF;
  IF p.status <> 'pending' THEN   -- the gateway may send the payer back twice: once is enough
    RETURN jsonb_build_object('status', p.status, 'paid_until', (SELECT paid_until FROM public.subscriptions WHERE seller_id = p.seller_id));
  END IF;
  IF NOT p_ok OR p_ref_id IS NULL OR btrim(p_ref_id) = '' THEN
    UPDATE public.billing_payments SET status = 'failed' WHERE id = p.id;
    RETURN jsonb_build_object('status', 'failed');
  END IF;
  UPDATE public.billing_payments SET status = 'paid', ref_id = p_ref_id, paid_at = now() WHERE id = p.id;
  -- paid time starts after what is already covered (the trial or an earlier payment), so nothing is lost
  INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until)
  VALUES (p.seller_id, p.plan_key, now(), now() + make_interval(months => p.months))
  ON CONFLICT (seller_id) DO UPDATE SET plan_key = EXCLUDED.plan_key, updated_at = now(),
    paid_until = greatest(now(), public.subscriptions.trial_ends_at, coalesce(public.subscriptions.paid_until, now())) + make_interval(months => p.months)
  RETURNING paid_until INTO v_until;
  PERFORM app.audit_append(p.seller_id, 'billing.paid', 'billing_payment', p.id, NULL,
    jsonb_build_object('months', p.months, 'amount_rial', p.amount_rial, 'ref_id', p_ref_id, 'paid_until', v_until));
  RETURN jsonb_build_object('status', 'paid', 'paid_until', v_until);
END
$function$;
DROP FUNCTION IF EXISTS public.billing_start(text, integer, text, text, text);
CREATE OR REPLACE FUNCTION public.billing_start(p_plan text, p_months integer, p_gateway text, p_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_price bigint; r public.billing_payments%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اشتراک را پرداخت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_months NOT IN (1, 3, 12) THEN RAISE EXCEPTION 'مدت اشتراک باید ۱، ۳ یا ۱۲ ماه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT monthly_toman INTO v_price FROM public.billing_plans WHERE key = p_plan AND active;
  IF v_price IS NULL THEN RAISE EXCEPTION 'این اشتراک فعلاً فروخته نمی‌شود.' USING ERRCODE = '22023'; END IF;
  SELECT * INTO r FROM public.billing_payments WHERE seller_id = v_seller AND idempotency_key = p_key;
  IF NOT FOUND THEN
    INSERT INTO public.billing_payments (seller_id, plan_key, months, amount_rial, gateway, idempotency_key, created_by)
    VALUES (v_seller, p_plan, p_months, v_price * p_months * 10, p_gateway, p_key, app.current_user_id())
    RETURNING * INTO r;
  END IF;
  RETURN jsonb_build_object('id', r.id, 'amount_rial', r.amount_rial, 'status', r.status, 'authority', r.authority, 'months', r.months);
END
$function$;
ALTER FUNCTION public.billing_start(text, integer, text, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.billing_start(text, integer, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.billing_start(text, integer, text, text) TO authenticated;
DROP FUNCTION IF EXISTS public.billing_quote(text, integer, text);
DROP FUNCTION IF EXISTS app.billing_price(text, integer, text);
DROP FUNCTION IF EXISTS public.am_operator();
DROP FUNCTION IF EXISTS app.is_operator();
DROP TABLE IF EXISTS public.operator_audit;
DROP TABLE IF EXISTS public.platform_operators;
DROP TABLE IF EXISTS public.billing_coupons;
DROP TABLE IF EXISTS public.billing_durations;
ALTER TABLE public.billing_payments DROP COLUMN IF EXISTS coupon_percent, DROP COLUMN IF EXISTS coupon_code,
  DROP COLUMN IF EXISTS duration_discount_pct, DROP COLUMN IF EXISTS list_amount_rial;
ALTER TABLE public.billing_payments DROP CONSTRAINT billing_payments_months_check;
ALTER TABLE public.billing_payments ADD CONSTRAINT billing_payments_months_check CHECK (months IN (1, 3, 12));

REVOKE CREATE ON SCHEMA public FROM app_definer;
