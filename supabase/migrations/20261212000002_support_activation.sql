-- +migrate Up
ALTER TABLE public.billing_payments ADD COLUMN awaiting_activation boolean NOT NULL DEFAULT false;
CREATE INDEX billing_activation_queue ON public.billing_payments(seller_id,paid_at) WHERE awaiting_activation;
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
  IF EXISTS (SELECT FROM public.billing_plans WHERE key=p.plan_key AND support <> 'none') THEN
    UPDATE public.billing_payments SET status='paid', ref_id=p_ref_id, paid_at=now(), awaiting_activation=true WHERE id=p.id;
    IF p.coupon_code IS NOT NULL THEN UPDATE public.billing_coupons SET redeemed=redeemed+1 WHERE code=p.coupon_code; END IF;
    PERFORM app.audit_append(p.seller_id,'billing.paid','billing_payment',p.id,NULL,
      jsonb_build_object('amount_rial',p.amount_rial,'awaiting_activation',true));
    RETURN jsonb_build_object('status','paid','kind',p.kind,'awaiting_activation',true);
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

CREATE FUNCTION public.support_pending_subscriptions()
RETURNS TABLE(payment_id uuid, months integer, paid_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT p.id,p.months,p.paid_at FROM public.billing_payments p
 JOIN public.my_support_stores() s ON s.seller_id=p.seller_id
 WHERE p.seller_id=app.current_seller_id() AND app.current_seller_role()='support'
 AND p.awaiting_activation ORDER BY p.paid_at,p.id
$$;
CREATE FUNCTION public.support_activate_subscription(payment uuid)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); p public.billing_payments%ROWTYPE; term_end timestamptz; greatest_start timestamptz; previous_flag text:=current_setting('app.activating_subscription',true);
BEGIN
 IF app.current_seller_role() IS DISTINCT FROM 'support' OR NOT EXISTS
 (SELECT FROM public.my_support_stores() WHERE seller_id=sid) THEN
   RAISE EXCEPTION 'فعال‌سازی فقط برای پشتیبان همین فروشگاه مجاز است.' USING ERRCODE='42501';
 END IF;
 SELECT * INTO p FROM public.billing_payments WHERE id=payment AND seller_id=sid
 AND status='paid' AND kind='subscription' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'خرید تأییدشده پیدا نشد.'; END IF;
 IF NOT p.awaiting_activation THEN RETURN p.covers_until; END IF;
 SELECT greatest(now(),trial_ends_at,paid_until) INTO greatest_start FROM public.subscriptions WHERE seller_id=sid FOR UPDATE;
 PERFORM set_config('app.activating_subscription','on',true);
 UPDATE public.subscriptions SET plan_key=p.plan_key,updated_at=now(),
   paid_until=greatest_start+make_interval(months=>p.months)
 WHERE seller_id=sid RETURNING paid_until INTO term_end;
 IF NOT FOUND THEN RAISE EXCEPTION 'پرونده اشتراک فروشگاه پیدا نشد.'; END IF;
 UPDATE public.billing_payments SET awaiting_activation=false,
 covers_from=greatest_start, covers_until=term_end WHERE id=p.id;
 PERFORM set_config('app.activating_subscription',coalesce(previous_flag,''),true);
 PERFORM app.audit_append(sid,'billing.activated','billing_payment',p.id,NULL,
   jsonb_build_object('user',app.current_user_id(),'paid_until',term_end));
 RETURN term_end;
END $$;
REVOKE ALL ON FUNCTION public.support_pending_subscriptions(),public.support_activate_subscription(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.support_pending_subscriptions(),public.support_activate_subscription(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  -- Only UPDATE statements executed as the activation procedure's owner inside its guarded section.
  IF TG_OP='UPDATE' AND TG_TABLE_SCHEMA='public' AND TG_TABLE_NAME IN ('subscriptions','billing_payments')
     AND current_setting('app.activating_subscription',true)='on'
     AND current_user=pg_get_userbyid((SELECT proowner FROM pg_proc WHERE oid='public.support_activate_subscription(uuid)'::regprocedure))
  THEN RETURN NULL; END IF;
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

DO $$ BEGIN IF EXISTS(SELECT FROM public.billing_payments WHERE awaiting_activation) THEN
 RAISE EXCEPTION 'Activate pending purchases before reverting'; END IF; END $$;
DROP FUNCTION public.support_activate_subscription(uuid),public.support_pending_subscriptions();
ALTER TABLE public.billing_payments DROP COLUMN awaiting_activation;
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
