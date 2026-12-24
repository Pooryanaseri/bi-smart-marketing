-- +migrate Up
ALTER TABLE public.subscriptions ADD COLUMN term_months integer CHECK(term_months IN (3,6,12)),
 ADD COLUMN term_periods tstzrange[] NOT NULL DEFAULT '{}';

-- The existing expiry is the concurrency token. Two submissions of one form cannot stack.
CREATE OR REPLACE FUNCTION public.operator_apply_term(p_seller uuid,p_months integer,p_expected timestamptz)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE previous_end timestamptz; new_end timestamptz;
BEGIN
 IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر اپ می‌تواند اشتراک را ثبت کند.' USING ERRCODE='42501'; END IF;
 IF p_months IS NULL OR p_months NOT IN (3,6,12) THEN RAISE EXCEPTION 'مدت اشتراک نامعتبر است.' USING ERRCODE='22023'; END IF;
 PERFORM 1 FROM public.sellers WHERE id=p_seller AND status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال پیدا نشد.' USING ERRCODE='22023'; END IF;
 SELECT greatest(trial_ends_at,paid_until) INTO previous_end FROM public.subscriptions WHERE seller_id=p_seller FOR UPDATE;
 IF previous_end IS DISTINCT FROM p_expected THEN
   RAISE EXCEPTION 'وضعیت اشتراک تغییر کرده است. صفحه را تازه کنید و تاریخ پایان را بررسی کنید.' USING ERRCODE='22023';
 END IF;
 new_end:=((greatest(now(),previous_end) AT TIME ZONE 'Asia/Tehran')+make_interval(months=>p_months)) AT TIME ZONE 'Asia/Tehran';
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at,paid_until,term_months,term_periods)
 VALUES(p_seller,'standard',now(),new_end,p_months,ARRAY[tstzrange(greatest(now(),previous_end),new_end,'[)')])
 ON CONFLICT(seller_id) DO UPDATE SET paid_until=new_end,term_months=p_months,
   term_periods=public.subscriptions.term_periods || excluded.term_periods,plan_key='standard',updated_at=now();
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(app.current_user_id(),'store.term',
   jsonb_build_object('seller_id',p_seller,'months',p_months,'starts_at',greatest(now(),previous_end),'previous_end',previous_end,'ends_at',new_end));
 RETURN new_end;
END $$;
REVOKE ALL ON FUNCTION public.operator_apply_term(uuid,integer,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.operator_apply_term(uuid,integer,timestamptz) TO authenticated;
CREATE OR REPLACE FUNCTION public.operator_create_store(p jsonb)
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
  v_self boolean := coalesce(p->>'self_owner','false')='true';
  v_term int := (p->>'term_months')::int;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF v_key IS NULL OR length(v_key) NOT BETWEEN 8 AND 100 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_key, 9024));
  SELECT seller_id INTO v_seller FROM public.operator_store_creations WHERE idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('seller_id', v_seller, 'created', false); END IF;
  IF length(v_name) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF v_industry IS NOT NULL AND v_industry !~ '^[a-z_]{2,40}$' THEN RAISE EXCEPTION 'صنف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_city IS NOT NULL AND length(v_city) > 60 THEN RAISE EXCEPTION 'نام شهر طولانی است.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'owner_phone', '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_email IS NOT NULL AND v_email !~ '^[^[:space:]@]{1,64}@[^[:space:]@]{1,255}\.[^[:space:]@]{2,}$' THEN RAISE EXCEPTION 'ایمیل مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_self THEN
    IF v_phone IS NOT NULL OR v_email IS NOT NULL OR p->>'owner_password_verifier' IS NOT NULL THEN
      RAISE EXCEPTION 'برای مالکیت خودتان اطلاعات حساب دیگری را وارد نکنید.' USING ERRCODE='22023';
    END IF;
    SELECT id,phone,email INTO v_owner,v_phone,v_email FROM public.local_users
      WHERE id=app.current_user_id() AND disabled_at IS NULL AND NOT self_registered_unverified;
    IF NOT FOUND THEN RAISE EXCEPTION 'حساب مدیر برای مالکیت فروشگاه تأیید نشده است.' USING ERRCODE='22023'; END IF;
  END IF;
  IF v_phone IS NULL AND v_email IS NULL THEN RAISE EXCEPTION 'شماره همراه یا ایمیل مالک را وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'support_phone', '')), '') IS NOT NULL AND v_support IS NULL THEN RAISE EXCEPTION 'شماره همراه پشتیبان درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_support IS NOT NULL AND v_support = v_phone THEN RAISE EXCEPTION 'مالک نمی‌تواند پشتیبان فروشگاه خودش باشد.' USING ERRCODE = '22023'; END IF;
  IF v_billing NOT IN ('trial', 'managed') THEN RAISE EXCEPTION 'نوع اشتراک نامعتبر است.' USING ERRCODE = '22023'; END IF;
  v_days := CASE WHEN v_billing = 'trial' THEN coalesce((p ->> 'trial_days')::integer, extract(day FROM app.trial_length())::integer) END;
  IF v_billing = 'trial' AND v_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'دوره رایگان ۱ تا ۹۰ روز است.' USING ERRCODE = '22023'; END IF;

  INSERT INTO public.sellers (name, industry, city) VALUES (v_name, v_industry, v_city) RETURNING id INTO v_seller;
  IF NOT v_self THEN
    BEGIN
      v_owner := app.operator_login_for(v_phone, v_email);
    EXCEPTION WHEN invalid_parameter_value THEN
      RAISE EXCEPTION 'اطلاعات مالک با حساب قبلی یکسان نیست یا هویت او تأیید نشده است. برای حساب خودتان گزینه مالکیت مدیر را انتخاب کنید.' USING ERRCODE='22023';
    END;
  END IF;
  IF v_term IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_owner::text || lower(v_name), 9025));
    IF EXISTS(SELECT FROM public.seller_members m JOIN public.sellers s ON s.id=m.seller_id
        WHERE m.user_id=v_owner AND m.role='owner' AND m.status='active' AND lower(s.name)=lower(v_name) AND s.status='active') THEN
      RAISE EXCEPTION 'فروشگاهی با همین نام برای این مالک وجود دارد. برای تمدید از فهرست فروشگاه‌ها استفاده کنید.' USING ERRCODE='22023';
    END IF;
    IF v_billing<>'managed' THEN RAISE EXCEPTION 'دوره را مدیر تعیین می‌کند.' USING ERRCODE='22023'; END IF;
    PERFORM public.operator_apply_term(v_seller,v_term,NULL);
    IF p->>'owner_password_verifier' IS NOT NULL AND EXISTS (SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN
      RAISE EXCEPTION 'مالک حساب دارد. پس از بررسی شناسه، گزینه حساب دارای رمز را فعال کنید.' USING ERRCODE='22023';
    END IF;
  END IF;
  PERFORM app.password_provision(v_owner,p->>'owner_password_verifier');
  IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN RAISE EXCEPTION 'مالک هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
  IF v_self THEN
    IF v_term IS NULL THEN RAISE EXCEPTION 'دوره را انتخاب کنید.' USING ERRCODE='22023'; END IF;
    INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  ELSIF v_term IS NOT NULL AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=v_owner) THEN
    RAISE EXCEPTION 'برای مالکیت مدیر از گزینه خودم مالک این کسب‌وکار هستم استفاده کنید.' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_owner, 'owner', 'active', NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_owner AND x.status = 'active' AND x.is_default));
  IF v_billing = 'trial' THEN
    INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES (v_seller, 'standard', now() + make_interval(days => v_days));
  END IF;
  IF v_term IS NOT NULL AND v_support IS NOT NULL AND EXISTS(SELECT FROM public.local_users WHERE phone=v_support AND self_registered_unverified) THEN
    RAISE EXCEPTION 'هویت حساب پشتیبان تأیید نشده است. پشتیبان را بعد از بررسی تخصیص دهید.' USING ERRCODE='22023';
  END IF;
  SELECT u.id INTO v_sup FROM public.local_users u JOIN app.kimia_team t ON u.id=t.user_id
    WHERE u.phone=v_support AND t.kind='agent' AND t.enabled AND u.disabled_at IS NULL;
  IF v_sup IS NOT NULL THEN
    PERFORM public.kimia_team_change('assign',jsonb_build_object('person',v_sup,'store',v_seller));
  ELSE
    v_sup := app.operator_support_member(v_seller, v_support);
  END IF;
  IF v_sup IS NOT NULL THEN
   IF v_term IS NOT NULL AND p->>'support_password_verifier' IS NOT NULL AND EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN
     RAISE EXCEPTION 'پشتیبان حساب دارد. پس از بررسی شماره، گزینه حساب دارای رمز پشتیبان را فعال کنید.' USING ERRCODE='22023';
   END IF;
   PERFORM app.password_provision(v_sup,p->>'support_password_verifier');
   IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN RAISE EXCEPTION 'پشتیبان هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
  END IF;
  IF NOT v_self THEN
    INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  END IF;
  PERFORM app.audit_append(v_seller, 'store.created_by_operator', 'seller', v_seller, NULL,
    jsonb_build_object('billing', v_billing, 'trial_days', v_days, 'industry', v_industry, 'support', v_sup IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.create', jsonb_build_object('seller_id', v_seller, 'name', v_name, 'billing', v_billing, 'trial_days', v_days, 'industry', v_industry));
  RETURN jsonb_build_object('seller_id', v_seller, 'created', true, 'owner_login', coalesce(v_phone, v_email));
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها نامعتبر است.' USING ERRCODE = '22023';
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_stores(p_query text)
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
    SELECT s.id, EXISTS (SELECT FROM public.seller_members m WHERE m.seller_id=s.id AND m.user_id=app.current_user_id()
       AND m.role='owner' AND m.status='active') AS own_store, (SELECT term_months FROM public.subscriptions WHERE seller_id=s.id) AS term_months, s.name, s.industry, s.city, s.status, s.created_at, s.is_demo,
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

CREATE OR REPLACE FUNCTION app.subscription_state(p_seller uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN s.seller_id IS NULL THEN jsonb_build_object('state', 'unmanaged')
    ELSE jsonb_build_object(
      'state', CASE WHEN s.paid_until > now() THEN 'active'
                    WHEN s.trial_ends_at > now() THEN 'trial'
                    WHEN greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) + app.billing_grace() > now() THEN 'grace'
                    ELSE 'expired' END,
      'term_months', s.term_months, 'plan', s.plan_key, 'trial_ends_at', s.trial_ends_at, 'paid_until', s.paid_until,
      'ends_at', greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)),
      'stops_at', greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) + app.billing_grace())
  END
  FROM (SELECT 1) one LEFT JOIN public.subscriptions s ON s.seller_id = p_seller
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_support_password(p_seller uuid,p_phone text,p_verifier text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 PERFORM public.operator_set_support(p_seller,p_phone);
 IF nullif(btrim(p_phone),'') IS NOT NULL THEN
  u:=app.local_user_by(app.normalize_phone(p_phone));
  PERFORM app.password_provision(u,p_verifier);
  IF NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN RAISE EXCEPTION 'پشتیبان هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
 END IF;
END $$;

CREATE OR REPLACE FUNCTION public.operator_select_owned(p_seller uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NOT app.is_operator() THEN RAISE EXCEPTION 'دسترسی مدیریت لازم است.' USING ERRCODE='42501'; END IF;
 PERFORM 1 FROM public.seller_members WHERE seller_id=p_seller AND user_id=app.current_user_id()
  AND role='owner' AND status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'شما مالک این فروشگاه نیستید.' USING ERRCODE='42501'; END IF;
 PERFORM public.switch_store(p_seller);
END $$;
REVOKE ALL ON FUNCTION public.operator_select_owned(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.operator_select_owned(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION app.kimia_member_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='active' AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=NEW.user_id)
   AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=NEW.user_id)
   AND NOT (TG_OP='INSERT' AND NEW.role='owner' AND NEW.user_id IS NOT DISTINCT FROM app.current_user_id()
     AND EXISTS (SELECT FROM public.operator_store_creations c WHERE c.seller_id=NEW.seller_id AND c.created_by=NEW.user_id)) THEN
   RAISE EXCEPTION 'حساب مستقل مدیر را نمی‌توان عضو فروشگاه کرد' USING ERRCODE='42501';
 END IF;
 IF NEW.status='active' AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=NEW.user_id)
   AND (NEW.role<>'support' OR NOT EXISTS(
     SELECT FROM app.kimia_team t JOIN app.kimia_assignments a ON a.person=t.user_id
      WHERE t.user_id=NEW.user_id AND t.enabled AND t.kind='agent' AND a.store=NEW.seller_id AND a.assigned AND NOT a.paused
   )) THEN RAISE EXCEPTION 'تخصیص فعال پشتیبان لازم است' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION public.service_review_period()
RETURNS TABLE(lo timestamptz, hi timestamptz, contract boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH periods AS (
    SELECT lower(period) AS covers_from,upper(period) AS covers_until
    FROM public.subscriptions s CROSS JOIN LATERAL unnest(s.term_periods) AS period
    WHERE s.seller_id=app.current_seller_id()
    UNION ALL
    SELECT covers_from, covers_until FROM public.billing_payments
    WHERE seller_id = app.current_seller_id() AND status='paid' AND kind='subscription'
      AND months=3 AND covers_from <= now()
  ), term AS (
    SELECT * FROM periods WHERE covers_from <= now() ORDER BY covers_from DESC LIMIT 1
  ) SELECT coalesce((SELECT covers_from FROM term), now()-interval '90 days'),
    least(coalesce((SELECT covers_until FROM term),now()),now()), EXISTS (SELECT 1 FROM term)
    WHERE app.sees_owner_views()
$$;

CREATE OR REPLACE FUNCTION public.store_support_level()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT CASE WHEN s.term_months IS NOT NULL THEN 'standard' ELSE p.support END FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key
   WHERE s.seller_id = app.current_seller_id()
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.store_support_level()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT p.support FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key
   WHERE s.seller_id = app.current_seller_id()
$function$;


CREATE OR REPLACE FUNCTION public.service_review_period()
RETURNS TABLE(lo timestamptz, hi timestamptz, contract boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  WITH term AS (
    SELECT covers_from, covers_until FROM public.billing_payments
    WHERE seller_id = app.current_seller_id() AND status='paid' AND kind='subscription'
      AND months=3 AND covers_from <= now()
    ORDER BY covers_from DESC LIMIT 1
  ) SELECT coalesce((SELECT covers_from FROM term), now()-interval '90 days'),
    least(coalesce((SELECT covers_until FROM term),now()),now()), EXISTS (SELECT 1 FROM term)
    WHERE app.sees_owner_views()
$$;


CREATE OR REPLACE FUNCTION app.kimia_member_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='active' AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=NEW.user_id)
   AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=NEW.user_id) THEN
   RAISE EXCEPTION 'حساب مستقل مدیر را نمی‌توان عضو فروشگاه کرد' USING ERRCODE='42501';
 END IF;
 IF NEW.status='active' AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=NEW.user_id)
   AND (NEW.role<>'support' OR NOT EXISTS(
     SELECT FROM app.kimia_team t JOIN app.kimia_assignments a ON a.person=t.user_id
      WHERE t.user_id=NEW.user_id AND t.enabled AND t.kind='agent' AND a.store=NEW.seller_id AND a.assigned AND NOT a.paused
   )) THEN RAISE EXCEPTION 'تخصیص فعال پشتیبان لازم است' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;


DROP FUNCTION public.operator_select_owned(uuid);
CREATE OR REPLACE FUNCTION public.operator_create_store(p jsonb)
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
  PERFORM app.password_provision(v_owner,p->>'owner_password_verifier');
  IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN RAISE EXCEPTION 'برای مالک جدید رمز اولیه تعیین کنید' USING ERRCODE='22023'; END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_owner, 'owner', 'active', NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_owner AND x.status = 'active' AND x.is_default));
  IF v_billing = 'trial' THEN
    INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES (v_seller, 'standard', now() + make_interval(days => v_days));
  END IF;
  v_sup := app.operator_support_member(v_seller, v_support);
  IF v_sup IS NOT NULL THEN
   PERFORM app.password_provision(v_sup,p->>'support_password_verifier');
   IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN RAISE EXCEPTION 'برای پشتیبان جدید رمز اولیه تعیین کنید' USING ERRCODE='22023'; END IF;
  END IF;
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

CREATE OR REPLACE FUNCTION public.operator_stores(p_query text)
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

CREATE OR REPLACE FUNCTION app.subscription_state(p_seller uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN s.seller_id IS NULL THEN jsonb_build_object('state', 'unmanaged')
    ELSE jsonb_build_object(
      'state', CASE WHEN s.paid_until > now() THEN 'active'
                    WHEN s.trial_ends_at > now() THEN 'trial'
                    WHEN greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) + app.billing_grace() > now() THEN 'grace'
                    ELSE 'expired' END,
      'plan', s.plan_key, 'trial_ends_at', s.trial_ends_at, 'paid_until', s.paid_until,
      'ends_at', greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)),
      'stops_at', greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) + app.billing_grace())
  END
  FROM (SELECT 1) one LEFT JOIN public.subscriptions s ON s.seller_id = p_seller
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_support_password(p_seller uuid,p_phone text,p_verifier text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 PERFORM public.operator_set_support(p_seller,p_phone);
 IF nullif(btrim(p_phone),'') IS NOT NULL THEN
  u:=app.local_user_by(app.normalize_phone(p_phone));
  PERFORM app.password_provision(u,p_verifier);
  IF NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN RAISE EXCEPTION 'برای پشتیبان جدید رمز اولیه تعیین کنید' USING ERRCODE='22023'; END IF;
 END IF;
END $$;

DROP FUNCTION public.operator_apply_term(uuid,integer,timestamptz);
ALTER TABLE public.subscriptions DROP COLUMN term_months, DROP COLUMN term_periods;
