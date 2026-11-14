-- =============================================================================
-- 20261005000198_operator_stores
-- The service's operator makes stores from /admin (until now only the
-- command line could: npm run users:add). Each call is the operator's
-- (app.is_operator), audited in operator_audit and in the store's own log.
-- - public.operator_create_store(p jsonb): name, industry (kept on the store;
--   its starting profile is applied at the owner's first login, as a signup's
--   is), city; the owner by mobile and/or email (an existing login is reused);
--   billing «trial» (N days, then the owner pays, as a signup) or «managed»
--   (no subscription: the operator runs and bills it outside the app, as
--   users:add stores); an optional supporter by mobile. Idempotent by key: the
--   same form sent twice makes one store (operator_store_creations).
-- - public.operator_stores(query): the stores with their state, owner,
--   supporter and activity (30 days), searched by name or contact.
-- - public.operator_set_support(store, mobile | null): one supporter per store
--   (0183): a new one replaces the old, null removes it.
-- - public.operator_extend_trial(store, days): a store on trial gets days more.
-- Down: refused while operator-made stores are recorded (allow_data_loss).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.operator_store_creations (
  idempotency_key text PRIMARY KEY CHECK (length(idempotency_key) BETWEEN 8 AND 100),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  created_by      uuid NOT NULL,
  billing         text NOT NULL CHECK (billing IN ('trial', 'managed')),
  created_at      timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.operator_store_creations IS 'stores the operator made from /admin (0198), one per form key; no app role reads it directly';
CREATE INDEX idx_operator_store_creations_seller ON public.operator_store_creations (seller_id);
ALTER TABLE public.operator_store_creations ENABLE ROW LEVEL SECURITY;
-- no app role has a grant on it: the operator's functions write and read it. The policy still keeps it to the caller's
-- own store, should a grant ever be added (tenant isolation, as every store table)
CREATE POLICY operator_store_creations_tenant_select ON public.operator_store_creations FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.operator_store_creations FROM PUBLIC, anon, authenticated;
-- every table of a store carries the supporter's write guard (0184); no app role writes this one directly anyway
CREATE TRIGGER zz_operator_store_creations_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.operator_store_creations
  FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();

-- a login by mobile or email: the existing one, else a new one (both kept when both are given and free)
CREATE FUNCTION app.operator_login_for(p_phone text, p_email text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_user uuid;
BEGIN
  IF p_phone IS NOT NULL THEN SELECT id INTO v_user FROM public.local_users WHERE phone = p_phone; END IF;
  IF v_user IS NULL AND p_email IS NOT NULL THEN SELECT id INTO v_user FROM public.local_users WHERE email = p_email; END IF;
  IF v_user IS NULL THEN
    INSERT INTO public.local_users (phone, email) VALUES (p_phone, p_email) RETURNING id INTO v_user;
  ELSE
    UPDATE public.local_users SET phone = coalesce(phone, p_phone) WHERE id = v_user AND p_phone IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.local_users x WHERE x.phone = p_phone);
    UPDATE public.local_users SET email = coalesce(email, p_email) WHERE id = v_user AND p_email IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.local_users x WHERE x.email = p_email);
  END IF;
  IF EXISTS (SELECT 1 FROM public.local_users WHERE id = v_user AND disabled_at IS NOT NULL) THEN
    RAISE EXCEPTION 'این حساب کاربری غیرفعال شده است.' USING ERRCODE = '22023';
  END IF;
  RETURN v_user;
END
$function$;
REVOKE ALL ON FUNCTION app.operator_login_for(text, text) FROM PUBLIC;

-- one supporter per store (0183): the new one replaces the old; null removes it
CREATE FUNCTION app.operator_support_member(p_seller uuid, p_phone text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_user uuid;
BEGIN
  IF p_phone IS NOT NULL THEN
    v_user := app.operator_login_for(p_phone, NULL);
    IF EXISTS (SELECT 1 FROM public.seller_members WHERE seller_id = p_seller AND user_id = v_user AND role <> 'support' AND status = 'active') THEN
      RAISE EXCEPTION 'این شماره مالک یا کارمند همین فروشگاه است و نمی‌تواند پشتیبانش باشد.' USING ERRCODE = '22023';
    END IF;
  END IF;
  UPDATE public.seller_members SET status = 'revoked'
   WHERE seller_id = p_seller AND role = 'support' AND status = 'active' AND user_id IS DISTINCT FROM v_user;
  IF v_user IS NOT NULL THEN
    INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
    VALUES (p_seller, v_user, 'support', 'active',
            NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
    ON CONFLICT (seller_id, user_id) DO UPDATE SET role = 'support', status = 'active';
  END IF;
  RETURN v_user;
END
$function$;
REVOKE ALL ON FUNCTION app.operator_support_member(uuid, text) FROM PUBLIC;

CREATE FUNCTION public.operator_create_store(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_key text := p ->> 'idempotency_key'; v_name text := regexp_replace(btrim(coalesce(p ->> 'name', '')), '\s+', ' ', 'g');
  v_industry text := nullif(btrim(coalesce(p ->> 'industry', '')), ''); v_city text := nullif(btrim(coalesce(p ->> 'city', '')), '');
  v_phone text := app.normalize_phone(nullif(btrim(coalesce(p ->> 'owner_phone', '')), ''));
  v_email text := lower(nullif(btrim(coalesce(p ->> 'owner_email', '')), ''));
  v_support text := app.normalize_phone(nullif(btrim(coalesce(p ->> 'support_phone', '')), ''));
  v_billing text := coalesce(p ->> 'billing', 'trial'); v_days integer; v_seller uuid; v_owner uuid; v_sup uuid;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF v_key IS NULL OR length(v_key) NOT BETWEEN 8 AND 100 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  SELECT seller_id INTO v_seller FROM public.operator_store_creations WHERE idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('seller_id', v_seller, 'created', false); END IF;
  IF length(v_name) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF v_industry IS NOT NULL AND v_industry !~ '^[a-z_]{2,40}$' THEN RAISE EXCEPTION 'صنف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_city IS NOT NULL AND length(v_city) > 60 THEN RAISE EXCEPTION 'نام شهر طولانی است.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'owner_phone', '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_email IS NOT NULL AND v_email !~ '^[^[:space:]@]{1,64}@[^[:space:]@]{1,255}\.[^[:space:]@]{2,}$' THEN RAISE EXCEPTION 'ایمیل مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_phone IS NULL AND v_email IS NULL THEN RAISE EXCEPTION 'شماره همراه یا ایمیل مالک را وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'support_phone', '')), '') IS NOT NULL AND v_support IS NULL THEN RAISE EXCEPTION 'شماره همراه پشتیبان درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_support IS NOT NULL AND v_support = v_phone THEN RAISE EXCEPTION 'مالک نمی‌تواند پشتیبان فروشگاه خودش باشد.' USING ERRCODE = '22023'; END IF;
  IF v_billing NOT IN ('trial', 'managed') THEN RAISE EXCEPTION 'نوع اشتراک نامعتبر است.' USING ERRCODE = '22023'; END IF;
  v_days := CASE WHEN v_billing = 'trial' THEN coalesce((p ->> 'trial_days')::integer, extract(day FROM app.trial_length())::integer) END;
  IF v_billing = 'trial' AND v_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'دوره رایگان ۱ تا ۹۰ روز است.' USING ERRCODE = '22023'; END IF;

  INSERT INTO public.sellers (name, industry, city) VALUES (v_name, v_industry, v_city) RETURNING id INTO v_seller;
  v_owner := app.operator_login_for(v_phone, v_email);
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_owner, 'owner', 'active', NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_owner AND x.status = 'active' AND x.is_default));
  IF v_billing = 'trial' THEN
    INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES (v_seller, 'standard', now() + make_interval(days => v_days));
  END IF;
  v_sup := app.operator_support_member(v_seller, v_support);
  INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  PERFORM app.audit_append(v_seller, 'store.created_by_operator', 'seller', v_seller, NULL,
    jsonb_build_object('billing', v_billing, 'trial_days', v_days, 'industry', v_industry, 'support', v_sup IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.create', jsonb_build_object('seller_id', v_seller, 'name', v_name, 'billing', v_billing, 'trial_days', v_days, 'industry', v_industry));
  RETURN jsonb_build_object('seller_id', v_seller, 'created', true, 'owner_login', coalesce(v_phone, v_email));
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها نامعتبر است.' USING ERRCODE = '22023';
END
$function$;
REVOKE ALL ON FUNCTION public.operator_create_store(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_create_store(jsonb) TO authenticated;

CREATE FUNCTION public.operator_stores(p_query text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_q text := nullif(btrim(coalesce(p_query, '')), ''); v_phone text := app.normalize_phone(nullif(btrim(coalesce(p_query, '')), ''));
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT coalesce(jsonb_agg(x ORDER BY x.created_at DESC), '[]') FROM (
    SELECT s.id, s.name, s.industry, s.city, s.status, s.created_at, s.is_demo,
           app.subscription_state(s.id) ->> 'state' AS state, app.subscription_state(s.id) ->> 'ends_at' AS ends_at,
           (SELECT c.billing FROM public.operator_store_creations c WHERE c.seller_id = s.id LIMIT 1) AS made_by_operator,
           (SELECT jsonb_agg(jsonb_build_object('phone', u.phone, 'email', u.email)) FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
             WHERE m.seller_id = s.id AND m.role = 'owner' AND m.status = 'active') AS owners,
           (SELECT jsonb_build_object('phone', u.phone, 'name', m.display_name, 'enters_data', m.support_data) FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
             WHERE m.seller_id = s.id AND m.role = 'support' AND m.status = 'active' LIMIT 1) AS support,
           (SELECT count(*) FROM public.seller_members m WHERE m.seller_id = s.id AND m.status = 'active') AS members,
           (SELECT count(*) FROM public.invoices i WHERE i.seller_id = s.id AND i.purchased_at > now() - interval '30 days') AS invoices_30d,
           (SELECT max(i.purchased_at) FROM public.invoices i WHERE i.seller_id = s.id) AS last_invoice
      FROM public.sellers s
     WHERE v_q IS NULL OR s.name ILIKE '%' || v_q || '%'
        OR EXISTS (SELECT 1 FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
                    WHERE m.seller_id = s.id AND m.status = 'active' AND (u.phone = v_phone OR u.email = lower(v_q)))
     ORDER BY s.created_at DESC LIMIT 200) x);
END
$function$;
REVOKE ALL ON FUNCTION public.operator_stores(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_stores(text) TO authenticated;

CREATE FUNCTION public.operator_set_support(p_seller uuid, p_phone text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_phone text := app.normalize_phone(nullif(btrim(coalesce(p_phone, '')), '')); v_user uuid;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sellers WHERE id = p_seller) THEN RAISE EXCEPTION 'فروشگاه پیدا نشد.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p_phone, '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه پشتیبان درست نیست.' USING ERRCODE = '22023'; END IF;
  v_user := app.operator_support_member(p_seller, v_phone);
  PERFORM app.audit_append(p_seller, 'store.support_set_by_operator', 'seller', p_seller, NULL, jsonb_build_object('support', v_user IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.support', jsonb_build_object('seller_id', p_seller, 'removed', v_user IS NULL));
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_support(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_support(uuid, text) TO authenticated;

CREATE FUNCTION public.operator_extend_trial(p_seller uuid, p_days integer)
 RETURNS timestamptz
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_until timestamptz;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'بین ۱ تا ۹۰ روز.' USING ERRCODE = '22023'; END IF;
  UPDATE public.subscriptions SET trial_ends_at = greatest(now(), trial_ends_at) + make_interval(days => p_days), updated_at = now()
   WHERE seller_id = p_seller AND (paid_until IS NULL OR paid_until < now())
  RETURNING trial_ends_at INTO v_until;
  IF v_until IS NULL THEN RAISE EXCEPTION 'این فروشگاه دوره رایگان ندارد (اشتراک پرداخت‌شده یا بدون اشتراک).' USING ERRCODE = '22023'; END IF;
  PERFORM app.audit_append(p_seller, 'billing.trial_extended', 'seller', p_seller, NULL, jsonb_build_object('days', p_days, 'trial_ends_at', v_until));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.trial', jsonb_build_object('seller_id', p_seller, 'days', p_days, 'until', v_until));
  RETURN v_until;
END
$function$;
REVOKE ALL ON FUNCTION public.operator_extend_trial(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_extend_trial(uuid, integer) TO authenticated;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.operator_store_creations) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'stores made by the operator are recorded: rerun with --allow-data-loss to drop the record (the stores stay)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.operator_extend_trial(uuid, integer);
DROP FUNCTION IF EXISTS public.operator_set_support(uuid, text);
DROP FUNCTION IF EXISTS public.operator_stores(text);
DROP FUNCTION IF EXISTS public.operator_create_store(jsonb);
DROP FUNCTION IF EXISTS app.operator_support_member(uuid, text);
DROP FUNCTION IF EXISTS app.operator_login_for(text, text);
DROP TABLE IF EXISTS public.operator_store_creations;
