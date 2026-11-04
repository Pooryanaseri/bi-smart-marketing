-- =============================================================================
-- 20261005000139_value_guarantee
-- «اپ خرجش را درآورد؟» and the money-back guarantee, both on the app operator's
-- own terms.
-- - public.value_report(): what the approved actions brought in the last 30 and
--   90 days, measured against their control groups (action_scoreboard: the
--   incremental net profit of kinds with a measurement), next to the price of
--   the store's plan as the operator set it (billing_plans.monthly_toman).
-- - Per plan, the operator sets the guarantee (operator_set_guarantee):
--   guarantee_days (NULL = no guarantee), guarantee_min_actions (the store must
--   have used the app: approved campaigns in the window), guarantee_multiple
--   (value must reach paid x multiple). Audited in operator_audit.
-- - public.guarantee_status(): the window starts at the store's first paid
--   payment; after it ends (and for 30 days), if the value measured since the
--   window began is below what was paid in the window x multiple and the store
--   used the app enough, the owner can claim: public.claim_guarantee() adds as
--   many free months as were paid in the window, once per store
--   (guarantee_claims), audited. The value is the same measured figure as above
--   (from the window's start to the claim), never an estimate.
-- Down: refused while claims exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.billing_plans
  ADD COLUMN guarantee_days smallint CONSTRAINT billing_plans_guarantee_days_check CHECK (guarantee_days BETWEEN 30 AND 365),
  ADD COLUMN guarantee_min_actions smallint NOT NULL DEFAULT 3 CONSTRAINT billing_plans_guarantee_min_actions_check CHECK (guarantee_min_actions BETWEEN 0 AND 50),
  ADD COLUMN guarantee_multiple numeric(4, 2) NOT NULL DEFAULT 1 CONSTRAINT billing_plans_guarantee_multiple_check CHECK (guarantee_multiple BETWEEN 0.5 AND 10);

CREATE OR REPLACE FUNCTION public.operator_set_guarantee(p_key text, p_days integer, p_min_actions integer, p_multiple numeric)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_days IS NOT NULL AND p_days NOT BETWEEN 30 AND 365 THEN RAISE EXCEPTION 'دوره ضمانت باید ۳۰ تا ۳۶۵ روز باشد.' USING ERRCODE = '22023'; END IF;
  IF p_min_actions IS NULL OR p_min_actions NOT BETWEEN 0 AND 50 THEN RAISE EXCEPTION 'حداقل اقدام باید ۰ تا ۵۰ باشد.' USING ERRCODE = '22023'; END IF;
  IF p_multiple IS NULL OR p_multiple NOT BETWEEN 0.5 AND 10 THEN RAISE EXCEPTION 'ضریب باید ۰٫۵ تا ۱۰ باشد.' USING ERRCODE = '22023'; END IF;
  UPDATE public.billing_plans SET guarantee_days = p_days, guarantee_min_actions = p_min_actions, guarantee_multiple = p_multiple WHERE key = p_key;
  IF NOT FOUND THEN RAISE EXCEPTION 'plan not found' USING ERRCODE = 'P0002'; END IF;
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'plan.guarantee', jsonb_build_object('key', p_key, 'days', p_days, 'min_actions', p_min_actions, 'multiple', p_multiple));
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_guarantee(text, integer, integer, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_guarantee(text, integer, integer, numeric) TO authenticated;

CREATE TABLE public.guarantee_claims (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id    uuid NOT NULL REFERENCES public.sellers (id),
  window_start timestamptz NOT NULL,
  window_end   timestamptz NOT NULL,
  paid_toman   numeric(14, 2) NOT NULL,
  value_toman  numeric(14, 2) NOT NULL,
  months_given integer NOT NULL CONSTRAINT guarantee_claims_months_check CHECK (months_given BETWEEN 1 AND 24),
  evidence     jsonb NOT NULL,
  created_by   uuid,
  created_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT guarantee_claims_once UNIQUE (seller_id)
);
COMMENT ON TABLE public.guarantee_claims IS 'a money-back guarantee honoured as free months (0139), once per store';
CREATE INDEX idx_guarantee_claims_seller_created ON public.guarantee_claims (seller_id, created_at);
ALTER TABLE public.guarantee_claims ENABLE ROW LEVEL SECURITY;
CREATE POLICY guarantee_claims_tenant_select ON public.guarantee_claims FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY guarantee_claims_definer_tenant ON public.guarantee_claims FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.guarantee_claims FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.guarantee_claims TO authenticated;
GRANT SELECT, INSERT ON public.guarantee_claims TO app_definer;
CREATE TRIGGER guarantee_claims_enforce_seller_id BEFORE INSERT OR UPDATE ON public.guarantee_claims
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

-- the claim extends the store's own subscription (and nothing else)
GRANT UPDATE (paid_until, updated_at) ON public.subscriptions TO app_definer;
CREATE POLICY subscriptions_definer_update ON public.subscriptions FOR UPDATE TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));

-- what the app brought (measured against control groups) next to what it costs (the operator's price)
CREATE OR REPLACE FUNCTION public.value_report()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH plan AS (
    SELECT p.key, p.name_fa, p.monthly_toman FROM public.billing_plans p
     WHERE p.key = coalesce((SELECT s.plan_key FROM public.subscriptions s LIMIT 1), 'standard')
  ), s30 AS (
    SELECT coalesce(sum(incremental_net_profit) FILTER (WHERE measured > 0), 0) AS profit, coalesce(sum(measured), 0)::int AS measured,
           coalesce(sum(cost) FILTER (WHERE measured > 0), 0) AS cost FROM public.action_scoreboard(30)
  ), s90 AS (
    SELECT coalesce(sum(incremental_net_profit) FILTER (WHERE measured > 0), 0) AS profit, coalesce(sum(measured), 0)::int AS measured
      FROM public.action_scoreboard(90)
  )
  SELECT jsonb_build_object('plan', (SELECT name_fa FROM plan), 'price_month', (SELECT monthly_toman FROM plan),
    'profit_30', round(s30.profit), 'measured_30', s30.measured, 'cost_30', round(s30.cost),
    'profit_90', round(s90.profit), 'measured_90', s90.measured,
    'multiple_30', CASE WHEN (SELECT monthly_toman FROM plan) > 0 THEN round(s30.profit / (SELECT monthly_toman FROM plan), 1) END)
  FROM s30, s90
$function$;
REVOKE ALL ON FUNCTION public.value_report() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.value_report() TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.guarantee_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE pl public.billing_plans%ROWTYPE; v_start timestamptz; v_end timestamptz; v_paid numeric; v_months integer; v_actions integer;
  v_value numeric; v_days integer; v_claim public.guarantee_claims%ROWTYPE; v_state text; v_needed numeric;
BEGIN
  SELECT p.* INTO pl FROM public.billing_plans p
   WHERE p.key = coalesce((SELECT s.plan_key FROM public.subscriptions s LIMIT 1), 'standard');
  IF NOT FOUND OR pl.guarantee_days IS NULL THEN RETURN jsonb_build_object('state', 'off'); END IF;
  SELECT * INTO v_claim FROM public.guarantee_claims LIMIT 1;
  SELECT min(paid_at) INTO v_start FROM public.billing_payments WHERE status = 'paid';
  IF v_start IS NULL THEN
    RETURN jsonb_build_object('state', 'not_paid', 'days', pl.guarantee_days, 'min_actions', pl.guarantee_min_actions, 'multiple', pl.guarantee_multiple);
  END IF;
  v_end := v_start + make_interval(days => pl.guarantee_days);
  SELECT coalesce(sum(amount_rial), 0) / 10.0, coalesce(sum(months), 0) INTO v_paid, v_months
    FROM public.billing_payments WHERE status = 'paid' AND paid_at >= v_start AND paid_at < v_end;
  SELECT count(*) INTO v_actions FROM public.campaigns
   WHERE status IN ('approved', 'running', 'completed', 'measured') AND coalesce(approved_at, created_at) >= v_start AND coalesce(approved_at, created_at) < v_end;
  v_days := greatest(1, ceil(extract(epoch FROM now() - v_start) / 86400))::integer;
  SELECT coalesce(sum(incremental_net_profit) FILTER (WHERE measured > 0), 0) INTO v_value FROM public.action_scoreboard(v_days);
  v_needed := round(v_paid * pl.guarantee_multiple);
  v_state := CASE
    WHEN v_claim.id IS NOT NULL THEN 'claimed'
    WHEN now() < v_end THEN 'running'
    WHEN v_value >= v_needed THEN 'met'
    WHEN now() >= v_end + interval '30 days' THEN 'expired'
    WHEN v_actions < pl.guarantee_min_actions THEN 'too_few_actions'
    ELSE 'eligible' END;
  RETURN jsonb_build_object('state', v_state, 'days', pl.guarantee_days, 'min_actions', pl.guarantee_min_actions, 'multiple', pl.guarantee_multiple,
    'window_start', v_start, 'window_end', v_end, 'paid', round(v_paid), 'months', v_months, 'needed', v_needed, 'value', round(v_value),
    'actions', v_actions, 'claimed_months', v_claim.months_given, 'claimed_at', v_claim.created_at);
END
$function$;
REVOKE ALL ON FUNCTION public.guarantee_status() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.guarantee_status() TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.claim_guarantee()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); g jsonb; v_until timestamptz;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه ضمانت را درخواست می‌کند.' USING ERRCODE = '42501'; END IF;
  PERFORM 1 FROM public.subscriptions WHERE seller_id = v_seller FOR UPDATE;
  g := public.guarantee_status();
  IF g ->> 'state' <> 'eligible' THEN RETURN jsonb_build_object('claimed', false, 'status', g); END IF;
  INSERT INTO public.guarantee_claims (seller_id, window_start, window_end, paid_toman, value_toman, months_given, evidence, created_by)
  VALUES (v_seller, (g ->> 'window_start')::timestamptz, (g ->> 'window_end')::timestamptz, (g ->> 'paid')::numeric, (g ->> 'value')::numeric,
          greatest(1, least((g ->> 'months')::integer, 24)), g, app.current_user_id());
  UPDATE public.subscriptions SET updated_at = now(),
         paid_until = greatest(now(), coalesce(paid_until, now())) + make_interval(months => greatest(1, least((g ->> 'months')::integer, 24)))
   WHERE seller_id = v_seller RETURNING paid_until INTO v_until;
  PERFORM app.audit_append(v_seller, 'billing.guarantee', 'seller', v_seller, NULL, g || jsonb_build_object('paid_until', v_until));
  RETURN jsonb_build_object('claimed', true, 'months', (g ->> 'months')::integer, 'paid_until', v_until);
END
$function$;
ALTER FUNCTION public.claim_guarantee() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_guarantee() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.claim_guarantee() TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.guarantee_claims) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'guarantee claims exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.claim_guarantee();
DROP FUNCTION IF EXISTS public.guarantee_status();
DROP FUNCTION IF EXISTS public.value_report();
DROP POLICY IF EXISTS subscriptions_definer_update ON public.subscriptions;
REVOKE UPDATE (paid_until, updated_at) ON public.subscriptions FROM app_definer;
DROP TABLE IF EXISTS public.guarantee_claims;
DROP FUNCTION IF EXISTS public.operator_set_guarantee(text, integer, integer, numeric);
ALTER TABLE public.billing_plans DROP COLUMN IF EXISTS guarantee_multiple, DROP COLUMN IF EXISTS guarantee_min_actions, DROP COLUMN IF EXISTS guarantee_days;
