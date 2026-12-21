-- +migrate Up
-- Local PostgreSQL password-only authentication. Old login codes cannot be used.
ALTER TABLE app.password_credentials ADD COLUMN must_change boolean NOT NULL DEFAULT false;
ALTER TABLE public.local_users ADD COLUMN self_registered_unverified boolean NOT NULL DEFAULT false;
UPDATE public.local_login_codes SET consumed_at=now() WHERE consumed_at IS NULL;
DELETE FROM app.password_challenges;
DELETE FROM app.password_devices;
UPDATE public.local_sessions SET revoked_at=now() WHERE revoked_at IS NULL;
REVOKE ALL ON FUNCTION public.local_password_request(text,text,text,text),public.local_password_set(text,text,text,text),
 public.local_password_confirm(text,text,text),public.local_auth_request_code(text,text,text,text),
 public.local_auth_verify_code(text,text,text,integer),public.local_signup_request(text,text,text,text,text),
 public.local_signup_request_v2(text,text,text,text,text,text) FROM PUBLIC,anon,authenticated,app_public_actions,app_definer;

-- Only trusted provisioning functions (or the DB installer) may install an initial verifier.
CREATE FUNCTION app.password_provision(u uuid, v text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF v IS NULL OR v='' THEN RETURN; END IF;
 IF v !~ '^scrypt[$]131072[$]8[$]1[$][a-f0-9]{32}[$][a-f0-9]{64}$' THEN RAISE EXCEPTION 'رمز اولیه نامعتبر است' USING ERRCODE='22023'; END IF;
 PERFORM 1 FROM public.local_users WHERE id=u AND disabled_at IS NULL FOR UPDATE;
 IF NOT FOUND OR EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN
  RAISE EXCEPTION 'حساب از قبل رمز دارد؛ رمز قبلی تغییر نکرد.' USING ERRCODE='22023';
 END IF;
 INSERT INTO app.password_credentials(user_id,verifier,must_change) VALUES(u,v,true);
 UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=u AND revoked_at IS NULL;
END $$;
REVOKE ALL ON FUNCTION app.password_provision(uuid,text) FROM PUBLIC,anon,authenticated,app_public_actions;
GRANT EXECUTE ON FUNCTION app.password_provision(uuid,text) TO app_definer;

CREATE OR REPLACE FUNCTION public.local_password_start(u uuid, v text, refresh_hash text, challenge_hash text, code_hash text, existing_device text, new_device text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE pending boolean;
BEGIN
 PERFORM 1 FROM public.local_users WHERE id=u FOR UPDATE;
 IF NOT app.password_active(u) THEN RETURN jsonb_build_object('ok',false); END IF;
 SELECT must_change INTO pending FROM app.password_credentials WHERE user_id=u AND verifier=v;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false); END IF;
 IF pending THEN RETURN jsonb_build_object('change',true); END IF;
 RETURN app.password_session(u,refresh_hash);
END $$;

CREATE FUNCTION public.local_password_change(u uuid, old_v text, new_v text) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF new_v IS NULL OR new_v=old_v OR new_v !~ '^scrypt[$]131072[$]8[$]1[$][a-f0-9]{32}[$][a-f0-9]{64}$' THEN RETURN false; END IF;
 PERFORM 1 FROM public.local_users WHERE id=u FOR UPDATE;
 IF NOT app.password_active(u) THEN RETURN false; END IF;
 UPDATE app.password_credentials SET verifier=new_v,must_change=false,changed_at=now() WHERE user_id=u AND verifier=old_v;
 IF NOT FOUND THEN RETURN false; END IF;
 UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=u AND revoked_at IS NULL;
 RETURN true;
END $$;
REVOKE ALL ON FUNCTION public.local_password_change(uuid,text,text) FROM PUBLIC,anon,authenticated,app_definer;
GRANT EXECUTE ON FUNCTION public.local_password_change(uuid,text,text) TO app_public_actions;

-- Fresh self signup with a self-selected password, never attaches to an existing identity.
CREATE FUNCTION public.local_password_signup(p_phone text,p_email text,p_name text,p_industry text,p_verifier text,p_key text,p_ip text)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid; s uuid; phone text:=app.normalize_phone(p_phone); mail text:=nullif(lower(btrim(p_email)),'');
BEGIN
 IF p_key IS NULL OR p_key !~ '^[a-f0-9]{64}$' OR (p_ip IS NOT NULL AND p_ip !~ '^[a-f0-9]{64}$')
 OR p_verifier IS NULL OR p_verifier !~ '^scrypt[$]131072[$]8[$]1[$][a-f0-9]{32}[$][a-f0-9]{64}$'
 OR p_name IS NULL OR length(btrim(p_name)) NOT BETWEEN 2 AND 80
 OR p_industry IS NULL OR p_industry !~ '^[a-z_]{2,40}$'
 OR (p_phone IS NOT NULL AND phone IS NULL) OR (mail IS NOT NULL AND (length(mail)>254 OR mail !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]{2,}$'))
 OR (phone IS NULL AND mail IS NULL) THEN RETURN 'invalid'; END IF;
 PERFORM pg_advisory_xact_lock(1263095105,3);
 DELETE FROM public.local_login_requests WHERE created_at<now()-interval '2 days';
 IF (SELECT count(*) FROM public.local_login_requests WHERE email_hash=p_key AND created_at>now()-interval '1 hour')>=5
 OR (p_ip IS NOT NULL AND (SELECT count(*) FROM public.local_login_requests WHERE ip_hash=p_ip AND created_at>now()-interval '1 hour')>=10)
 OR (SELECT count(*) FROM public.local_login_requests WHERE created_at>now()-interval '1 minute')>=60 THEN RETURN 'rate'; END IF;
 INSERT INTO public.local_login_requests(email_hash,ip_hash) VALUES(p_key,p_ip);
 BEGIN
  INSERT INTO public.local_users(phone,email,self_registered_unverified) VALUES(phone,mail,true) RETURNING id INTO u;
 EXCEPTION WHEN unique_violation THEN RETURN 'conflict'; END;
 INSERT INTO public.sellers(name,industry) VALUES(btrim(p_name),p_industry) RETURNING id INTO s;
 INSERT INTO public.seller_members(seller_id,user_id,role,status,is_default) VALUES(s,u,'owner','active',true);
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at) VALUES(s,'standard',now()+app.trial_length());
 INSERT INTO app.password_credentials(user_id,verifier) VALUES(u,p_verifier);
 PERFORM app.audit_append(s,'store.signed_up','seller',s,NULL,jsonb_build_object('contact_unverified',true));
 RETURN 'ok';
END $$;
REVOKE ALL ON FUNCTION public.local_password_signup(text,text,text,text,text,text,text) FROM PUBLIC,anon,authenticated,app_definer;
GRANT EXECUTE ON FUNCTION public.local_password_signup(text,text,text,text,text,text,text) TO app_public_actions;

CREATE OR REPLACE FUNCTION app.password_session(u uuid, h text) RETURNS jsonb LANGUAGE plpgsql SET search_path='' AS $$
DECLARE f uuid:=gen_random_uuid(); deadline timestamptz:=now()+CASE WHEN app.password_privileged(u) THEN interval '12 hours' ELSE interval '24 hours' END;
BEGIN
 IF h IS NULL OR h !~ '^[a-f0-9]{64}$' OR NOT app.password_active(u) OR EXISTS(SELECT FROM app.password_credentials WHERE user_id=u AND must_change) THEN RETURN jsonb_build_object('ok',false); END IF;
 INSERT INTO public.local_sessions(user_id,family,token_hash,expires_at,password_until) VALUES(u,f,h,deadline,deadline);
 RETURN jsonb_build_object('ok',true,'user_id',u,'claims',app.local_claims(u),'family',f);
END $$;
CREATE OR REPLACE FUNCTION app.operator_login_for(p_phone text, p_email text)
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
    IF EXISTS(SELECT FROM public.local_users WHERE id=v_user AND (self_registered_unverified OR (p_phone IS NOT NULL AND phone IS DISTINCT FROM p_phone) OR (p_email IS NOT NULL AND email IS DISTINCT FROM p_email))) THEN
      RAISE EXCEPTION 'حساب موجود یا اطلاعات تماس آن نیاز به بررسی هویت توسط مدیر دارد' USING ERRCODE='22023';
    END IF;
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
CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff', 'support') THEN RAISE EXCEPTION 'نقش باید «مالک»، «کارمند» یا «پشتیبان» باشد.' USING ERRCODE = '22023'; END IF;
  -- an email or a mobile number (0120)
  IF position('@' IN coalesce(v_email, '')) > 0 THEN
    IF v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' OR length(v_email) > 254 THEN
      RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  ELSIF app.normalize_phone(v_email) IS NOT NULL THEN
    INSERT INTO public.local_users (phone) VALUES (app.normalize_phone(v_email)) ON CONFLICT (phone) DO NOTHING;
  ELSE
    RAISE EXCEPTION 'ایمیل یا شماره همراه درست نیست.' USING ERRCODE = '22023';
  END IF;
  v_user := app.local_user_by(v_email);
  IF EXISTS(SELECT FROM public.local_users WHERE id=v_user AND self_registered_unverified) THEN
    RAISE EXCEPTION 'حساب ثبت‌نام مستقل نیاز به احراز هویت توسط مدیر دارد' USING ERRCODE='22023';
  END IF;
  IF v_user = app.current_user_id() THEN
    RAISE EXCEPTION 'نقش خودتان را از اینجا نمی‌توانید تغییر دهید.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_user, p_role, 'active',
          NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
  ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active';
  PERFORM app.audit_append(v_seller, 'team.invited', 'team', v_user, NULL, jsonb_build_object('role', p_role));
  RETURN v_user;
END
$function$;

CREATE FUNCTION public.team_invite_password(p_email text,p_role text,p_verifier text) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 u:=public.team_invite(p_email,p_role);
 PERFORM app.password_provision(u,p_verifier);
 IF NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN RAISE EXCEPTION 'برای حساب جدید رمز اولیه تعیین کنید' USING ERRCODE='22023'; END IF;
 RETURN u;
END $$;
REVOKE ALL ON FUNCTION public.team_invite_password(text,text,text) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.team_invite_password(text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.kimia_team_change(op text, p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=app.current_user_id(); lvl text:=public.support_role_live(); person uuid:=(p->>'person')::uuid;
 store_id uuid:=(p->>'store')::uuid; mobile text:=app.normalize_phone(p->>'phone'); k text:=p->>'kind';
 target_lead uuid:=nullif(p->>'supervisor','')::uuid;
 t app.kimia_team%ROWTYPE; a app.kimia_assignments%ROWTYPE;
BEGIN
 IF coalesce(lvl,'') NOT IN ('admin','lead') OR actor IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF lvl='lead' THEN
   IF op='transfer' OR (target_lead IS NOT NULL AND target_lead<>actor) THEN
     RAISE EXCEPTION 'انتقال پشتیبان فقط با مدیر اپ است' USING ERRCODE='42501';
   END IF;
   target_lead:=actor;
 END IF;
 IF op IN ('transfer','create') AND target_lead IS NOT NULL THEN
   PERFORM 1 FROM app.support_leads l WHERE l.user_id=target_lead FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION 'سرپرست فعال انتخاب کنید' USING ERRCODE='22023'; END IF;
 END IF;
 IF op='create' THEN
   IF k IS NULL OR k NOT IN ('agent','lead') OR (k='lead' AND lvl<>'admin') THEN RAISE EXCEPTION 'فقط مدیر می‌تواند سرپرست ایجاد کند' USING ERRCODE='42501'; END IF;
   IF coalesce(length(btrim(p->>'name')),0) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام معتبر وارد کنید' USING ERRCODE='22023'; END IF;
   IF k='lead' AND target_lead IS NOT NULL THEN RAISE EXCEPTION 'سرپرست مستقیماً زیر نظر مدیر است' USING ERRCODE='22023'; END IF;
   person:=app.kimia_identity(mobile,(p->>'external')::uuid,p->>'email');
   INSERT INTO app.kimia_team(user_id,label,phone,email,kind,created_by,supervisor_id) VALUES(person,btrim(p->>'name'),mobile,nullif(lower(btrim(p->>'email')),''),k,actor,target_lead);
   IF k='lead' THEN INSERT INTO app.support_leads(user_id,appointed_by) VALUES(person,actor); END IF;
   IF p->>'external' IS NULL THEN PERFORM app.password_provision(person,p->>'password_verifier'); END IF;
 ELSE
   SELECT * INTO t FROM app.kimia_team WHERE user_id=person FOR UPDATE;
   IF NOT FOUND OR person=actor OR (lvl='lead' AND (t.kind<>'agent' OR t.supervisor_id IS DISTINCT FROM actor)) OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
     THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='transfer' AND lvl='admin' AND t.kind='agent' THEN
     UPDATE app.kimia_team SET supervisor_id=target_lead WHERE user_id=person;
   ELSIF op IN ('pause','resume') THEN
     IF t.enabled=(op='resume') THEN RETURN person; END IF;
     UPDATE app.kimia_team SET enabled=(op='resume') WHERE user_id=person;
     IF op='pause' THEN
       DELETE FROM app.support_leads WHERE user_id=person;
       UPDATE app.kimia_assignments x SET paused=true WHERE x.person=t.user_id AND assigned AND EXISTS(
         SELECT FROM public.seller_members m WHERE m.user_id=t.user_id AND m.seller_id=x.store AND m.status='active' AND m.role='support');
       UPDATE public.seller_members SET status='revoked' WHERE user_id=person AND role='support' AND status='active';
       UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=person AND revoked_at IS NULL;
       UPDATE public.local_login_codes SET consumed_at=now() WHERE user_id=person AND consumed_at IS NULL;
     ELSIF t.kind='lead' THEN
       INSERT INTO app.support_leads(user_id,appointed_by) VALUES(person,actor);
     ELSE
       WITH restored AS (UPDATE app.kimia_assignments x SET paused=false WHERE x.person=t.user_id AND assigned AND paused RETURNING store)
       UPDATE public.seller_members SET status='active' WHERE user_id=person AND role='support' AND seller_id IN (SELECT store FROM restored);
     END IF;
   ELSIF op IN ('assign','detach') AND t.kind='agent' AND t.enabled THEN
     IF NOT EXISTS(SELECT FROM public.sellers WHERE id=store_id AND status='active') THEN RAISE EXCEPTION 'فروشگاه فعال نیست'; END IF;
     SELECT * INTO a FROM app.kimia_assignments x WHERE x.person=t.user_id AND store=store_id;
     IF op='assign' THEN
       IF EXISTS(SELECT FROM public.seller_members m WHERE m.user_id=person AND m.seller_id=store_id AND
         (m.role<>'support' OR (m.status='revoked' AND a.assigned IS DISTINCT FROM false))) THEN
         RAISE EXCEPTION 'عضویت مسدود است. ابتدا مالک فروشگاه باید آن را فعال کند' USING ERRCODE='42501'; END IF;
       INSERT INTO app.kimia_assignments VALUES(person,store_id,true,false)
         ON CONFLICT ON CONSTRAINT kimia_assignments_pkey DO UPDATE SET assigned=true, paused=false;
       INSERT INTO public.seller_members(user_id,seller_id,role,display_name) VALUES(person,store_id,'support',t.label)
         ON CONFLICT ON CONSTRAINT seller_members_seller_user_key DO UPDATE SET status='active' WHERE seller_members.role='support';
     ELSE
       UPDATE public.seller_members SET status='revoked',is_default=false WHERE user_id=person AND seller_id=store_id AND role='support' AND status='active';
       IF NOT FOUND THEN RAISE EXCEPTION 'عضویت فعال نیست'; END IF;
       UPDATE app.kimia_assignments x SET assigned=false,paused=false WHERE x.person=t.user_id AND store=store_id;
     END IF;
   ELSE RAISE EXCEPTION 'عملیات مجاز نیست' USING ERRCODE='42501'; END IF;
 END IF;
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(actor,'team.'||op,jsonb_build_object('person',person,'store',store_id,
   'from_supervisor',t.supervisor_id,'to_supervisor',CASE WHEN op IN ('create','transfer') THEN target_lead ELSE t.supervisor_id END));
 RETURN person;
END $$;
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

CREATE FUNCTION public.operator_set_support_password(p_seller uuid,p_phone text,p_verifier text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 PERFORM public.operator_set_support(p_seller,p_phone);
 IF nullif(btrim(p_phone),'') IS NOT NULL THEN
  u:=app.local_user_by(app.normalize_phone(p_phone));
  PERFORM app.password_provision(u,p_verifier);
  IF NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN RAISE EXCEPTION 'برای پشتیبان جدید رمز اولیه تعیین کنید' USING ERRCODE='22023'; END IF;
 END IF;
END $$;
REVOKE ALL ON FUNCTION public.operator_set_support_password(uuid,text,text) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.operator_set_support_password(uuid,text,text) TO authenticated;


CREATE TABLE app.password_admin_events(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,user_id uuid NOT NULL REFERENCES public.local_users(id),
 actor uuid, db_actor name NOT NULL DEFAULT current_user, event text NOT NULL, created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE app.password_admin_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.password_admin_events FROM PUBLIC,anon,authenticated,app_public_actions,app_definer;

CREATE FUNCTION public.reset_managed_password(u uuid,v text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=app.current_user_id(); lvl text:=public.support_role_live(); seller uuid;
BEGIN
 IF actor IS NULL OR actor=u OR v IS NULL OR v !~ '^scrypt[$]131072[$]8[$]1[$][a-f0-9]{32}[$][a-f0-9]{64}$' THEN RAISE EXCEPTION 'درخواست نامعتبر' USING ERRCODE='42501'; END IF;
 PERFORM 1 FROM public.local_users WHERE id=u AND disabled_at IS NULL FOR UPDATE;
 IF NOT FOUND OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=u) THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF coalesce(lvl,'') IN ('admin','lead') AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=u AND enabled AND (lvl='admin' OR (kind='agent' AND supervisor_id=actor))) THEN
  NULL;
 ELSIF app.current_seller_role()='owner' AND NOT EXISTS(SELECT FROM app.kimia_team WHERE user_id=u) AND NOT EXISTS(SELECT FROM app.support_leads WHERE user_id=u) THEN
  seller:=app.current_seller_id();
  IF NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=u AND seller_id=seller AND role='staff' AND status='active')
     OR EXISTS(SELECT FROM public.seller_members WHERE user_id=u AND (seller_id<>seller OR role<>'staff')) THEN
    RAISE EXCEPTION 'فقط رمز کارمند اختصاصی همین فروشگاه قابل بازنشانی است' USING ERRCODE='42501';
  END IF;
 ELSE RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 INSERT INTO app.password_credentials(user_id,verifier,must_change) VALUES(u,v,true)
 ON CONFLICT(user_id) DO UPDATE SET verifier=excluded.verifier,must_change=true,changed_at=now();
 UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=u AND revoked_at IS NULL;
 INSERT INTO app.password_admin_events(user_id,actor,event) VALUES(u,actor,'managed_reset');
END $$;
REVOKE ALL ON FUNCTION public.reset_managed_password(uuid,text) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.reset_managed_password(uuid,text) TO authenticated;

-- +migrate Down
DO $$ BEGIN RAISE EXCEPTION 'Restore backup and rotate session secrets for intentional rollback'; END $$;
