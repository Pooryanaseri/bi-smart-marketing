-- =============================================================================
-- 20261005000178_tiered_plans_success_fee
-- Subscriptions in three tiers, a fixed part with a floor, and a success fee
-- tied to the profit goal (the app is paid more only when the store earns more).
-- - billing_plans: support level (none | standard | dedicated), success fee
--   rate (% of the extra net profit; NULL = no success fee, the old plan) and
--   its cap (× the fixed part paid for the term). Three tiers seeded, NOT on
--   sale until the operator turns them on: «پایه» base (no support) 5,000,000
--   toman a month = 15,000,000 for 3 months, 10%, cap 1×; «همراه» support
--   8,000,000, 12%, cap 1.5×; «ویژه» premium 13,000,000, 15%, cap 2×.
-- - The floor: a tiered plan is never priced under 5,000,000 toman a month
--   (15,000,000 for 3 months); a discount code never takes the fixed part under
--   the floor (the duration discount, the reward for 6 / 12 months, may).
-- - billing_payments: kind (subscription | success_fee), the term a paid
--   subscription covers (covers_from, covers_until), set by billing_confirm.
-- - success_fees: one per paid term of a tiered plan, settled 7 days after the
--   matching goal's period ended (returns settle; GR-08), then frozen with its
--   evidence (GR-09):
--     goal       = the profit goal of the same length (3 / 6 / 12 months) that
--                  starts nearest the term's start (±31 days); none: no fee;
--     actual     = net profit of valid completed invoices in the goal's period;
--     extra      = actual − the goal's baseline (the store's own run rate, kept
--                  when the goal was set); never below 0;
--     target     = the app's own proposal kept with the goal (the owner's
--                  figure only when there was none): the app cannot lower it to
--                  earn more, and the owner cannot raise it to pay less;
--     factor     = 0 under 80% of the target, ½ from 80% to 100%, 1 from 100%;
--     fee        = extra × rate × factor, rounded to 1,000 toman, at most the
--                  cap; 0 → status none, else due.
-- - public.success_fees_settle(as_of): owner or nightly worker; idempotent.
-- - public.billing_pay_fee(fee, gateway, key): the owner pays a due fee through
--   the gateway (amount from the fee row, never from the browser); a new term
--   is not sold while a fee is due.
-- - operator: operator_set_plan_terms (support, rate, cap), the fees in
--   operator_billing_state, operator_waive_fee (with a reason; audited).
-- Down: the old bodies of 0119 back; refused while fees or fee payments exist
-- (unless --allow-data-loss); the seeded tiers removed when nothing uses them.
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.billing_plans
  ADD COLUMN support text NOT NULL DEFAULT 'none' CONSTRAINT billing_plans_support_check CHECK (support IN ('none', 'standard', 'dedicated')),
  ADD COLUMN success_rate_pct numeric(5, 2) CONSTRAINT billing_plans_success_rate_check CHECK (success_rate_pct > 0 AND success_rate_pct <= 30),
  ADD COLUMN success_cap_multiple numeric(4, 2) NOT NULL DEFAULT 1 CONSTRAINT billing_plans_success_cap_check CHECK (success_cap_multiple BETWEEN 0.5 AND 5);
ALTER TABLE public.billing_plans ADD CONSTRAINT billing_plans_floor
  CHECK (success_rate_pct IS NULL OR monthly_toman IS NULL OR monthly_toman >= 5000000);
COMMENT ON COLUMN public.billing_plans.success_rate_pct IS 'success fee: % of the extra net profit of a goal period (0178); NULL = none';
INSERT INTO public.billing_plans (key, name_fa, monthly_toman, active, support, success_rate_pct, success_cap_multiple) VALUES
  ('base', 'پایه', 5000000, false, 'none', 10, 1),
  ('support', 'همراه', 8000000, false, 'standard', 12, 1.5),
  ('premium', 'ویژه', 13000000, false, 'dedicated', 15, 2)
ON CONFLICT (key) DO NOTHING;
-- a term's plan may be taken off sale later: its fee is still settled
CREATE POLICY billing_plans_definer_tiered ON public.billing_plans FOR SELECT TO app_definer USING (success_rate_pct IS NOT NULL);

ALTER TABLE public.billing_payments
  ADD COLUMN kind text NOT NULL DEFAULT 'subscription' CONSTRAINT billing_payments_kind_check CHECK (kind IN ('subscription', 'success_fee')),
  ADD COLUMN covers_from timestamptz,
  ADD COLUMN covers_until timestamptz;
COMMENT ON COLUMN public.billing_payments.covers_from IS 'the term a paid subscription covers (0178)';

CREATE TABLE public.success_fees (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  payment_id      uuid NOT NULL REFERENCES public.billing_payments (id),
  goal_id         uuid REFERENCES public.profit_goals (id),
  plan_key        text NOT NULL REFERENCES public.billing_plans (key),
  months          integer NOT NULL CHECK (months IN (3, 6, 12)),
  period_start    date,
  period_end      date,
  baseline        numeric(14, 2),
  target          numeric(14, 2),
  actual          numeric(14, 2),
  extra           numeric(14, 2),
  achievement     numeric(7, 4),
  rate_pct        numeric(5, 2) NOT NULL,
  factor          numeric(3, 2) NOT NULL CHECK (factor IN (0, 0.5, 1)),
  cap_toman       bigint NOT NULL CHECK (cap_toman >= 0),
  fee_toman       bigint NOT NULL CHECK (fee_toman >= 0),
  status          text NOT NULL CHECK (status IN ('none', 'due', 'paid', 'waived')),
  evidence        jsonb NOT NULL,
  waive_reason    text CHECK (length(waive_reason) <= 300),
  fee_payment_id  uuid REFERENCES public.billing_payments (id),
  computed_at     timestamptz NOT NULL DEFAULT now(),
  paid_at         timestamptz,
  CONSTRAINT success_fees_payment_unique UNIQUE (payment_id),
  CONSTRAINT success_fees_due_check CHECK ((status = 'none') = (fee_toman = 0))
);
COMMENT ON TABLE public.success_fees IS 'the success fee of each paid term of a tiered plan, settled after its goal period, with the evidence (0178)';
CREATE UNIQUE INDEX success_fees_goal_unique ON public.success_fees (goal_id) WHERE goal_id IS NOT NULL;
CREATE INDEX idx_success_fees_seller_computed ON public.success_fees (seller_id, computed_at);
ALTER TABLE public.success_fees ENABLE ROW LEVEL SECURITY;
CREATE POLICY success_fees_owner_select ON public.success_fees FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY success_fees_definer_tenant ON public.success_fees FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.success_fees FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.success_fees TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.success_fees TO app_definer;
CREATE TRIGGER success_fees_enforce_seller_id BEFORE INSERT OR UPDATE ON public.success_fees
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
ALTER TABLE public.billing_payments ADD COLUMN success_fee_id uuid REFERENCES public.success_fees (id);

-- the price of one subscription: list price, the duration's discount, then the code's; a tiered plan's code never
-- takes it under the floor (5,000,000 toman a month after the duration discount). Rounded to the toman.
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

CREATE OR REPLACE FUNCTION public.billing_confirm(p_authority text, p_ref_id text, p_ok boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE p public.billing_payments%ROWTYPE; v_until timestamptz; v_from timestamptz;
BEGIN
  SELECT * INTO p FROM public.billing_payments WHERE authority = p_authority FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown'); END IF;
  IF p.status <> 'pending' THEN   -- the gateway may send the payer back twice: once is enough
    RETURN jsonb_build_object('status', p.status, 'kind', p.kind, 'paid_until', (SELECT paid_until FROM public.subscriptions WHERE seller_id = p.seller_id));
  END IF;
  IF NOT p_ok OR p_ref_id IS NULL OR btrim(p_ref_id) = '' THEN
    UPDATE public.billing_payments SET status = 'failed' WHERE id = p.id;
    RETURN jsonb_build_object('status', 'failed', 'kind', p.kind);
  END IF;
  -- 0178: a success fee settles the fee; the subscription's term is not extended
  IF p.kind = 'success_fee' THEN
    UPDATE public.billing_payments SET status = 'paid', ref_id = p_ref_id, paid_at = now() WHERE id = p.id;
    UPDATE public.success_fees SET status = 'paid', paid_at = now(), fee_payment_id = p.id WHERE id = p.success_fee_id AND status = 'due';
    PERFORM app.audit_append(p.seller_id, 'billing.success_fee_paid', 'billing_payment', p.id, NULL,
      jsonb_build_object('fee', p.success_fee_id, 'amount_rial', p.amount_rial, 'ref_id', p_ref_id));
    RETURN jsonb_build_object('status', 'paid', 'kind', p.kind);
  END IF;
  -- paid time starts after what is already covered (the trial or an earlier payment), so nothing is lost
  SELECT greatest(now(), s.trial_ends_at, coalesce(s.paid_until, now())) INTO v_from FROM public.subscriptions s WHERE s.seller_id = p.seller_id;
  v_from := coalesce(v_from, now());
  UPDATE public.billing_payments SET status = 'paid', ref_id = p_ref_id, paid_at = now(),
         covers_from = v_from, covers_until = v_from + make_interval(months => p.months) WHERE id = p.id;
  -- a code counts as used only by a payment that went through (0119)
  IF p.coupon_code IS NOT NULL THEN UPDATE public.billing_coupons SET redeemed = redeemed + 1 WHERE code = p.coupon_code; END IF;
  INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until)
  VALUES (p.seller_id, p.plan_key, now(), now() + make_interval(months => p.months))
  ON CONFLICT (seller_id) DO UPDATE SET plan_key = EXCLUDED.plan_key, updated_at = now(),
    paid_until = greatest(now(), public.subscriptions.trial_ends_at, coalesce(public.subscriptions.paid_until, now())) + make_interval(months => p.months)
  RETURNING paid_until INTO v_until;
  PERFORM app.audit_append(p.seller_id, 'billing.paid', 'billing_payment', p.id, NULL,
    jsonb_build_object('months', p.months, 'amount_rial', p.amount_rial, 'list_rial', p.list_amount_rial, 'coupon', p.coupon_code,
                       'ref_id', p_ref_id, 'paid_until', v_until));
  RETURN jsonb_build_object('status', 'paid', 'kind', p.kind, 'paid_until', v_until);
END
$function$;

-- settle every ended term of a tiered plan (see the header); returns the store's fees, newest first
CREATE FUNCTION public.success_fees_settle(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := least(p_as_of, (now() AT TIME ZONE 'Asia/Tehran')::date);
  t record; g public.profit_goals%ROWTYPE; v_actual numeric; v_n integer; v_target numeric; v_extra numeric; v_ach numeric;
  v_factor numeric; v_fee numeric; v_cap numeric; v_from date;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'فقط مالک فروشگاه سهم موفقیت را می‌بیند.' USING ERRCODE = '42501';
  END IF;
  FOR t IN
    SELECT p.id, p.plan_key, p.months, p.amount_rial, p.covers_from, p.covers_until, pl.success_rate_pct, pl.success_cap_multiple
      FROM public.billing_payments p JOIN public.billing_plans pl ON pl.key = p.plan_key
     WHERE p.kind = 'subscription' AND p.status = 'paid' AND p.covers_from IS NOT NULL AND pl.success_rate_pct IS NOT NULL
       AND p.months IN (3, 6, 12)
       AND NOT EXISTS (SELECT 1 FROM public.success_fees f WHERE f.payment_id = p.id)
     ORDER BY p.covers_from
  LOOP
    v_from := (t.covers_from AT TIME ZONE 'Asia/Tehran')::date;
    SELECT pg.* INTO g FROM public.profit_goals pg
     WHERE pg.horizon_months = t.months AND pg.month_start BETWEEN v_from - 31 AND v_from + 31
       AND NOT EXISTS (SELECT 1 FROM public.success_fees f WHERE f.goal_id = pg.id)
     ORDER BY abs(pg.month_start - v_from), pg.month_start LIMIT 1;
    v_cap := round(t.amount_rial / 10.0 * t.success_cap_multiple);
    IF g.id IS NULL THEN
      -- no goal of this length: no fee, settled once the term itself is 7 days past
      CONTINUE WHEN (t.covers_until AT TIME ZONE 'Asia/Tehran')::date + 7 > v_as_of;
      INSERT INTO public.success_fees (seller_id, payment_id, plan_key, months, rate_pct, factor, cap_toman, fee_toman, status, evidence)
      VALUES (v_seller, t.id, t.plan_key, t.months, t.success_rate_pct, 0, v_cap, 0, 'none',
              jsonb_build_object('reason', 'no_goal', 'term_from', t.covers_from, 'term_until', t.covers_until,
                                 'rule', 'no profit goal of the same length started within 31 days of the term: no success fee'));
      CONTINUE;
    END IF;
    CONTINUE WHEN g.month_end + 7 > v_as_of;
    SELECT coalesce(sum(i.net_profit), 0), count(*) INTO v_actual, v_n FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1);
    v_target := coalesce(nullif(g.proposed, 0), g.target_profit);
    v_extra := greatest(v_actual - g.baseline, 0);
    v_ach := CASE WHEN v_target > 0 THEN v_actual / v_target ELSE 0 END;
    v_factor := CASE WHEN v_ach >= 1 THEN 1 WHEN v_ach >= 0.8 THEN 0.5 ELSE 0 END;
    v_fee := least(round(v_extra * t.success_rate_pct / 100 * v_factor / 1000) * 1000, v_cap);
    INSERT INTO public.success_fees (seller_id, payment_id, goal_id, plan_key, months, period_start, period_end, baseline, target, actual, extra,
                                     achievement, rate_pct, factor, cap_toman, fee_toman, status, evidence)
    VALUES (v_seller, t.id, g.id, t.plan_key, t.months, g.month_start, g.month_end, g.baseline, v_target, round(v_actual), round(v_extra),
            round(v_ach, 4), t.success_rate_pct, v_factor, v_cap, v_fee, CASE WHEN v_fee > 0 THEN 'due' ELSE 'none' END,
            jsonb_build_object('invoices', v_n, 'owner_target', g.target_profit, 'app_proposal', g.proposed,
                               'target_basis', CASE WHEN coalesce(g.proposed, 0) > 0 THEN 'app_proposal' ELSE 'owner_target' END,
                               'fixed_paid_toman', round(t.amount_rial / 10.0), 'cap_multiple', t.success_cap_multiple,
                               'uncapped_toman', round(v_extra * t.success_rate_pct / 100 * v_factor / 1000) * 1000,
                               'term_from', t.covers_from, 'term_until', t.covers_until,
                               'rule', 'extra = net profit of valid completed invoices in the goal period − the goal''s baseline (≥ 0); '
                                    || 'factor 0 under 80% of the target (the app''s proposal), ½ to 100%, 1 from 100%; '
                                    || 'fee = extra × rate × factor, to 1,000 toman, at most cap × the fixed part paid'));
  END LOOP;
  RETURN (SELECT coalesce(jsonb_agg(to_jsonb(f) - 'seller_id' ORDER BY f.computed_at DESC, f.id), '[]') FROM public.success_fees f);
END
$function$;
ALTER FUNCTION public.success_fees_settle(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.success_fees_settle(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.success_fees_settle(date) TO authenticated, app_worker;

-- the owner pays a due fee; the amount comes from the fee row
CREATE FUNCTION public.billing_pay_fee(p_fee uuid, p_gateway text, p_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); f public.success_fees%ROWTYPE; r public.billing_payments%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه پرداخت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO r FROM public.billing_payments WHERE seller_id = v_seller AND idempotency_key = p_key;
  IF NOT FOUND THEN
    SELECT * INTO f FROM public.success_fees WHERE id = p_fee;
    IF NOT FOUND OR f.status <> 'due' THEN RAISE EXCEPTION 'این سهم موفقیت قابل پرداخت نیست.' USING ERRCODE = '22023'; END IF;
    INSERT INTO public.billing_payments (seller_id, plan_key, months, amount_rial, list_amount_rial, gateway, idempotency_key, created_by, kind, success_fee_id)
    VALUES (v_seller, f.plan_key, f.months, f.fee_toman * 10, f.fee_toman * 10, p_gateway, p_key, app.current_user_id(), 'success_fee', f.id)
    RETURNING * INTO r;
  END IF;
  RETURN jsonb_build_object('id', r.id, 'amount_rial', r.amount_rial, 'status', r.status, 'authority', r.authority, 'kind', r.kind);
END
$function$;
ALTER FUNCTION public.billing_pay_fee(uuid, text, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.billing_pay_fee(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.billing_pay_fee(uuid, text, text) TO authenticated;

-- the operator's view: plans (with their terms), durations, codes, stores per state, recent payments, success fees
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

CREATE FUNCTION public.operator_set_plan_terms(p_key text, p_support text, p_rate numeric, p_cap numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_price bigint;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  SELECT monthly_toman INTO v_price FROM public.billing_plans WHERE key = p_key;
  IF NOT FOUND THEN RAISE EXCEPTION 'این اشتراک پیدا نشد.' USING ERRCODE = '22023'; END IF;
  IF p_rate IS NOT NULL AND v_price IS NOT NULL AND v_price < 5000000 THEN
    RAISE EXCEPTION 'اشتراک با سهم موفقیت کف دارد: ماهی ۵ میلیون تومان (۱۵ میلیون برای سه ماه).' USING ERRCODE = '22023';
  END IF;
  UPDATE public.billing_plans SET support = p_support, success_rate_pct = p_rate, success_cap_multiple = coalesce(p_cap, 1) WHERE key = p_key;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'plan.terms', jsonb_build_object('key', p_key, 'support', p_support, 'rate', p_rate, 'cap', p_cap));
END
$function$;

CREATE FUNCTION public.operator_waive_fee(p_fee uuid, p_reason text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 3 THEN RAISE EXCEPTION 'دلیل بخشیدن را بنویسید.' USING ERRCODE = '22023'; END IF;
  UPDATE public.success_fees SET status = 'waived', waive_reason = btrim(p_reason) WHERE id = p_fee AND status = 'due';
  IF NOT FOUND THEN RAISE EXCEPTION 'این سهم موفقیت در انتظار پرداخت نیست.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'fee.waive', jsonb_build_object('fee', p_fee, 'reason', btrim(p_reason)));
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_plan_terms(text, text, numeric, numeric), public.operator_waive_fee(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_plan_terms(text, text, numeric, numeric), public.operator_waive_fee(uuid, text) TO authenticated;

-- the floor holds in the operator's price form too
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

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $$ BEGIN
  IF (EXISTS (SELECT 1 FROM public.success_fees) OR EXISTS (SELECT 1 FROM public.billing_payments WHERE kind = 'success_fee'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'success fees exist; revert with --allow-data-loss to drop them';
  END IF;
END $$;
-- the bodies of 0119 back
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

DROP FUNCTION IF EXISTS public.operator_waive_fee(uuid, text);
DROP FUNCTION IF EXISTS public.operator_set_plan_terms(text, text, numeric, numeric);
DROP FUNCTION IF EXISTS public.billing_pay_fee(uuid, text, text);
DROP FUNCTION IF EXISTS public.success_fees_settle(date);
ALTER TABLE public.billing_payments DROP COLUMN IF EXISTS success_fee_id;
DROP TABLE IF EXISTS public.success_fees;
DELETE FROM public.billing_payments WHERE kind = 'success_fee';
ALTER TABLE public.billing_payments DROP COLUMN IF EXISTS covers_until, DROP COLUMN IF EXISTS covers_from, DROP COLUMN IF EXISTS kind;
DROP POLICY IF EXISTS billing_plans_definer_tiered ON public.billing_plans;
DELETE FROM public.billing_plans p WHERE p.key IN ('base', 'support', 'premium')
  AND NOT EXISTS (SELECT 1 FROM public.billing_payments x WHERE x.plan_key = p.key)
  AND NOT EXISTS (SELECT 1 FROM public.subscriptions x WHERE x.plan_key = p.key);
ALTER TABLE public.billing_plans DROP CONSTRAINT IF EXISTS billing_plans_floor;
ALTER TABLE public.billing_plans DROP COLUMN IF EXISTS success_cap_multiple, DROP COLUMN IF EXISTS success_rate_pct, DROP COLUMN IF EXISTS support;
