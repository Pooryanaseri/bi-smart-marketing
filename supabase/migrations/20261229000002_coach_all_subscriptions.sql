-- +migrate Up
-- Preserve prices, durations and sale status. Keep the legacy plan keys valid.
UPDATE public.billing_plans SET support='standard' WHERE support='monitor';
UPDATE public.billing_plans SET name_fa='اشتراک همراه مربی' WHERE key='assisted_quarter' AND name_fa='پایه با پشتیبانی اجرایی';
ALTER TABLE public.billing_plans ALTER COLUMN support SET DEFAULT 'standard',
 ADD CONSTRAINT billing_coach_required CHECK (support IN ('standard','dedicated'));

-- The only self-approval sandbox is an unsubscribed demo store with no coach.
CREATE OR REPLACE FUNCTION app.review_authority() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN EXISTS(SELECT FROM public.sellers s WHERE s.id=app.current_seller_id() AND s.is_demo)
 AND NOT EXISTS(SELECT FROM public.subscriptions WHERE seller_id=app.current_seller_id())
 AND NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=app.current_seller_id() AND role='support' AND status='active')
 THEN 'owner' ELSE 'support' END
$$;

CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  -- Only subscription creation and payment/term updates executed as the activation procedure's owner inside its guarded section.
  IF TG_TABLE_SCHEMA='public' AND ((TG_OP='UPDATE' AND TG_TABLE_NAME IN ('subscriptions','billing_payments')) OR (TG_OP='INSERT' AND TG_TABLE_NAME='subscriptions'))
     AND current_setting('app.activating_subscription',true)='on'
     AND current_user=pg_get_userbyid((SELECT proowner FROM pg_proc WHERE oid='public.support_activate_subscription(uuid)'::regprocedure))
  THEN RETURN NULL; END IF;
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'برای ورود داده، مربی به اجازه مالک فروشگاه نیاز دارد.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

CREATE OR REPLACE FUNCTION app.review_live(person uuid,authority text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT authority=app.review_authority() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id()
 AND m.role=authority AND m.user_id=person AND m.status='active' AND (authority='owner' OR (m.support_data AND NOT (m.support_blocks && ARRAY['tasks','assistant']) AND
 NOT (m.support_blocks && ARRAY['customers','marketing','products','settings','finance','accounting','goal','reports','sales']))))
$$;

-- +migrate Down
CREATE OR REPLACE FUNCTION app.review_live(person uuid,authority text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT authority=app.review_authority() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id()
 AND m.role=authority AND m.user_id=person AND m.status='active' AND (authority='owner' OR (m.support_data AND
 NOT (m.support_blocks && ARRAY['customers','marketing','products','settings','finance','accounting','goal','reports','sales']))))
$$;

ALTER TABLE public.billing_plans DROP CONSTRAINT billing_coach_required,
 ALTER COLUMN support SET DEFAULT 'monitor';
UPDATE public.billing_plans SET support='monitor' WHERE key IN ('base','standard') AND support='standard';
UPDATE public.billing_plans SET name_fa='پایه با پشتیبانی اجرایی' WHERE key='assisted_quarter' AND name_fa='اشتراک همراه مربی';
CREATE OR REPLACE FUNCTION app.review_authority() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN coalesce((SELECT p.support IS DISTINCT FROM 'monitor' FROM public.subscriptions s LEFT JOIN public.billing_plans p ON p.key=s.plan_key WHERE s.seller_id=app.current_seller_id()),
 EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.role='support' AND m.status='active'))
 THEN 'support' ELSE 'owner' END
$$;

CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  -- Only subscription creation and payment/term updates executed as the activation procedure's owner inside its guarded section.
  IF TG_TABLE_SCHEMA='public' AND ((TG_OP='UPDATE' AND TG_TABLE_NAME IN ('subscriptions','billing_payments')) OR (TG_OP='INSERT' AND TG_TABLE_NAME='subscriptions'))
     AND current_setting('app.activating_subscription',true)='on'
     AND current_user=pg_get_userbyid((SELECT proowner FROM pg_proc WHERE oid='public.support_activate_subscription(uuid)'::regprocedure))
  THEN RETURN NULL; END IF;
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'مربی این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;
