-- =============================================================================
-- 20261005000184_support_duties
-- Every tier has a supporter (sellers often do not follow through); what the
-- supporter may do depends on the store's tier and the owner:
-- - «پایه» (billing_plans.support = 'monitor', was 'none'): the supporter
--   watches and follows up — reads the owner's analysis (0183) and enters
--   nothing;
-- - «همراه» / «ویژه» ('standard' / 'dedicated'), and stores the operator runs
--   without a subscription: with the owner's permission
--   (seller_members.support_data) the supporter also enters data like a staff
--   member — customers, sales and invoices, imports, follow-ups; decisions stay
--   the owner's (every owner check is unchanged).
-- - app.support_may_enter_data(): the claimed member is a supporter with the
--   owner's permission and the tier allows it.
-- - app.guard_support_write(): a statement trigger on every table of a store
--   (each public table with seller_id, present and future via the migration
--   loop): a supporter who may not enter data is refused any write, whatever
--   the path (the app, a function running as app_definer, the API), except the
--   caches reading pages keep (goal_levers_cache, basket_stats_cache).
-- - public.can_enter_data(): for the pages (a supervising supporter sees a
--   notice instead of forms that would be refused).
-- - public.team_set_support_data(user, on) (owner; audited; refused on «پایه»);
--   public.team_support_access(): the owner's view of it.
-- Down: triggers, functions and the column dropped; 'monitor' back to 'none'.
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.billing_plans DROP CONSTRAINT billing_plans_support_check;
UPDATE public.billing_plans SET support = 'monitor' WHERE support = 'none';
ALTER TABLE public.billing_plans ALTER COLUMN support SET DEFAULT 'monitor';
ALTER TABLE public.billing_plans ADD CONSTRAINT billing_plans_support_check CHECK (support IN ('monitor', 'standard', 'dedicated'));

-- the owner's functions here read the store's plan even when it is no longer on sale (a price list, not tenant data)
CREATE POLICY billing_plans_definer_all ON public.billing_plans FOR SELECT TO app_definer USING (true);

ALTER TABLE public.seller_members ADD COLUMN support_data boolean NOT NULL DEFAULT false;
-- team_set_support_data runs as app_definer, which may change only named columns of seller_members
GRANT UPDATE (support_data) ON public.seller_members TO app_definer;
COMMENT ON COLUMN public.seller_members.support_data IS 'a supporter may enter data (customers, sales, …) with the owner''s permission, from «همراه» up (0184)';

CREATE FUNCTION app.support_may_enter_data()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT coalesce((
    SELECT m.support_data
           AND coalesce((SELECT p.support IN ('standard', 'dedicated') FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key
                          WHERE s.seller_id = m.seller_id), true)          -- no subscription: a store the operator runs
      FROM public.seller_members m
     WHERE m.seller_id = nullif(app.current_claims() ->> 'seller_id', '')::uuid AND m.user_id = app.current_user_id()
       AND m.role = 'support' AND m.status = 'active'), false)
$function$;
REVOKE ALL ON FUNCTION app.support_may_enter_data() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.support_may_enter_data() TO authenticated, app_definer, app_worker, app_public_actions;

-- for the pages: may the signed-in member enter data here (everyone but a supporter without the owner's permission)
CREATE FUNCTION public.can_enter_data()
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$ SELECT coalesce(app.current_seller_role(), '') <> 'support' OR app.support_may_enter_data() $function$;
REVOKE ALL ON FUNCTION public.can_enter_data() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_enter_data() TO authenticated;

CREATE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;
COMMENT ON FUNCTION app.guard_support_write() IS 'refuses writes of a supporter who may not enter data (0184)';

DO $$
DECLARE t text;
BEGIN
  FOR t IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = 'public' AND c.relkind = 'r'
              AND EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'seller_id' AND NOT a.attisdropped)
  LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON public.%I FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write()',
                   'zz_' || t || '_support_guard', t);
  END LOOP;
END $$;

CREATE FUNCTION public.team_set_support_data(p_user uuid, p_on boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_tier text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اجازه پشتیبان را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  IF p_on AND v_tier IS NOT NULL AND v_tier NOT IN ('standard', 'dedicated') THEN
    RAISE EXCEPTION 'در سطح «پایه» پشتیبان ناظر است؛ برای ورود داده به سطح «همراه» بروید.' USING ERRCODE = '22023';
  END IF;
  UPDATE public.seller_members SET support_data = p_on WHERE seller_id = v_seller AND user_id = p_user AND role = 'support';
  IF NOT FOUND THEN RAISE EXCEPTION 'این شخص پشتیبان این فروشگاه نیست.' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, CASE WHEN p_on THEN 'team.support_data_on' ELSE 'team.support_data_off' END, 'team', p_user, NULL, NULL);
END
$function$;
ALTER FUNCTION public.team_set_support_data(uuid, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.team_set_support_data(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.team_set_support_data(uuid, boolean) TO authenticated;

CREATE FUNCTION public.team_support_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_tier text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  RETURN jsonb_build_object('tier_support', v_tier, 'data_allowed', v_tier IS NULL OR v_tier IN ('standard', 'dedicated'),
    'members', (SELECT coalesce(jsonb_object_agg(m.user_id, m.support_data), '{}') FROM public.seller_members m
                 WHERE m.seller_id = v_seller AND m.role = 'support'));
END
$function$;
ALTER FUNCTION public.team_support_access() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.team_support_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.team_support_access() TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DROP FUNCTION IF EXISTS public.team_support_access();
DROP POLICY IF EXISTS billing_plans_definer_all ON public.billing_plans;
DROP FUNCTION IF EXISTS public.team_set_support_data(uuid, boolean);
DROP FUNCTION IF EXISTS public.can_enter_data();
DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT t.tgname, c.relname FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_proc p ON p.oid = t.tgfoid
            JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'app' AND p.proname = 'guard_support_write'
  LOOP
    EXECUTE format('DROP TRIGGER %I ON public.%I', r.tgname, r.relname);
  END LOOP;
END $$;
DROP FUNCTION IF EXISTS app.guard_support_write();
DROP FUNCTION IF EXISTS app.support_may_enter_data();
ALTER TABLE public.seller_members DROP COLUMN IF EXISTS support_data;
ALTER TABLE public.billing_plans DROP CONSTRAINT billing_plans_support_check;
UPDATE public.billing_plans SET support = 'none' WHERE support = 'monitor';
ALTER TABLE public.billing_plans ALTER COLUMN support SET DEFAULT 'none';
ALTER TABLE public.billing_plans ADD CONSTRAINT billing_plans_support_check CHECK (support IN ('none', 'standard', 'dedicated'));
