-- +migrate Up
REVOKE EXECUTE ON FUNCTION public.local_password_signup(text,text,text,text,text,text,text),public.local_signup_request(text,text,text,text,text),public.local_signup_request_v2(text,text,text,text,text,text) FROM app_public_actions, public, authenticated, anon;
CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role='support' THEN RAISE EXCEPTION 'تخصیص مربی با مدیر یا سرپرست است.' USING ERRCODE='42501'; END IF;
  IF p_role NOT IN ('owner', 'staff', 'support') THEN RAISE EXCEPTION 'نقش باید «مالک»، «کارمند» یا «مربی» باشد.' USING ERRCODE = '22023'; END IF;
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
  IF EXISTS(SELECT FROM public.seller_members WHERE seller_id=v_seller AND user_id=v_user AND role='support') THEN
    RAISE EXCEPTION 'تغییر نقش مربی با مدیر یا سرپرست است.' USING ERRCODE='42501';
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
CREATE OR REPLACE FUNCTION public.team_set_status(p_user uuid, p_status text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_status NOT IN ('active', 'revoked') THEN RAISE EXCEPTION 'وضعیت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF p_user = app.current_user_id() THEN RAISE EXCEPTION 'مالک نمی‌تواند دسترسی خودش را بردارد.' USING ERRCODE = '22023'; END IF;
  IF p_status='active' AND EXISTS(SELECT FROM public.seller_members WHERE seller_id=v_seller AND user_id=p_user AND role='support') THEN
    RAISE EXCEPTION 'تخصیص مجدد با مدیر یا سرپرست است.' USING ERRCODE='42501';
  END IF;
  UPDATE public.seller_members SET status = p_status,
         is_default = CASE WHEN p_status = 'revoked' THEN false ELSE is_default END
   WHERE seller_id = v_seller AND user_id = p_user;
  IF NOT FOUND THEN RAISE EXCEPTION 'این شخص عضو این فروشگاه نیست.' USING ERRCODE = 'P0002'; END IF;
  -- a removed member's sessions end now, not at the next refresh
  IF p_status = 'revoked' THEN
    UPDATE public.local_sessions SET revoked_at = now() WHERE user_id = p_user AND revoked_at IS NULL;
  END IF;
  PERFORM app.audit_append(v_seller, 'team.' || p_status, 'team', p_user, NULL, NULL);
END
$function$;
CREATE OR REPLACE FUNCTION public.local_auth_verify_code(p_email text, p_code_hmac text, p_refresh_hash text, p_refresh_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid; c public.local_login_codes%ROWTYPE; v_signup public.local_signups%ROWTYPE; v_seller uuid;
BEGIN
  IF p_refresh_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  SELECT u.id INTO v_user FROM public.local_users u WHERE u.id = app.local_user_by(p_email) AND u.disabled_at IS NULL;
  IF v_user IS NULL THEN RETURN jsonb_build_object('ok', false); END IF;
  IF EXISTS (SELECT FROM app.password_credentials WHERE user_id=v_user) THEN RETURN jsonb_build_object('ok', false); END IF;
  SELECT * INTO c FROM public.local_login_codes
   WHERE user_id = v_user AND consumed_at IS NULL AND expires_at > now() AND attempts < 5
   ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false); END IF;
  IF c.code_hmac <> p_code_hmac THEN
    UPDATE public.local_login_codes SET attempts = attempts + 1 WHERE id = c.id;
    RETURN jsonb_build_object('ok', false);
  END IF;
  UPDATE public.local_login_codes SET consumed_at = now() WHERE id = c.id;
  INSERT INTO public.local_sessions (user_id, family, token_hash, expires_at)
  VALUES (v_user, gen_random_uuid(), p_refresh_hash, now() + make_interval(days => least(greatest(p_refresh_days, 1), 30)));
  RETURN jsonb_build_object('ok', true, 'user_id', v_user, 'claims', app.local_claims(v_user), 'new_store', v_seller IS NOT NULL);
END
$function$;

-- +migrate Down
GRANT EXECUTE ON FUNCTION public.local_password_signup(text,text,text,text,text,text,text) TO app_public_actions;
CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff', 'support') THEN RAISE EXCEPTION 'نقش باید «مالک»، «کارمند» یا «مربی» باشد.' USING ERRCODE = '22023'; END IF;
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
CREATE OR REPLACE FUNCTION public.team_set_status(p_user uuid, p_status text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_status NOT IN ('active', 'revoked') THEN RAISE EXCEPTION 'وضعیت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF p_user = app.current_user_id() THEN RAISE EXCEPTION 'مالک نمی‌تواند دسترسی خودش را بردارد.' USING ERRCODE = '22023'; END IF;
  UPDATE public.seller_members SET status = p_status,
         is_default = CASE WHEN p_status = 'revoked' THEN false ELSE is_default END
   WHERE seller_id = v_seller AND user_id = p_user;
  IF NOT FOUND THEN RAISE EXCEPTION 'این شخص عضو این فروشگاه نیست.' USING ERRCODE = 'P0002'; END IF;
  -- a removed member's sessions end now, not at the next refresh
  IF p_status = 'revoked' THEN
    UPDATE public.local_sessions SET revoked_at = now() WHERE user_id = p_user AND revoked_at IS NULL;
  END IF;
  PERFORM app.audit_append(v_seller, 'team.' || p_status, 'team', p_user, NULL, NULL);
END
$function$;
CREATE OR REPLACE FUNCTION public.local_auth_verify_code(p_email text, p_code_hmac text, p_refresh_hash text, p_refresh_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid; c public.local_login_codes%ROWTYPE; v_signup public.local_signups%ROWTYPE; v_seller uuid;
BEGIN
  IF p_refresh_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  SELECT u.id INTO v_user FROM public.local_users u WHERE u.id = app.local_user_by(p_email) AND u.disabled_at IS NULL;
  IF v_user IS NULL THEN RETURN jsonb_build_object('ok', false); END IF;
  IF EXISTS (SELECT FROM app.password_credentials WHERE user_id=v_user) THEN RETURN jsonb_build_object('ok', false); END IF;
  SELECT * INTO c FROM public.local_login_codes
   WHERE user_id = v_user AND consumed_at IS NULL AND expires_at > now() AND attempts < 5
   ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false); END IF;
  IF c.code_hmac <> p_code_hmac THEN
    UPDATE public.local_login_codes SET attempts = attempts + 1 WHERE id = c.id;
    RETURN jsonb_build_object('ok', false);
  END IF;
  UPDATE public.local_login_codes SET consumed_at = now() WHERE id = c.id;
  -- a signup (0116) becomes a store only now, when the email is proven: the store, its owner, a trial
  SELECT * INTO v_signup FROM public.local_signups WHERE user_id = v_user FOR UPDATE;
  IF FOUND THEN
    IF NOT EXISTS (SELECT 1 FROM public.seller_members m WHERE m.user_id = v_user AND m.status = 'active') THEN
      INSERT INTO public.sellers (name) VALUES (v_signup.store_name) RETURNING id INTO v_seller;
      INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default) VALUES (v_seller, v_user, 'owner', 'active', true);
      INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES (v_seller, 'standard', now() + app.trial_length());
      PERFORM app.audit_append(v_seller, 'store.signed_up', 'seller', v_seller, NULL, jsonb_build_object('trial_days', extract(day FROM app.trial_length())));
    END IF;
    DELETE FROM public.local_signups WHERE user_id = v_user;
  END IF;
  INSERT INTO public.local_sessions (user_id, family, token_hash, expires_at)
  VALUES (v_user, gen_random_uuid(), p_refresh_hash, now() + make_interval(days => least(greatest(p_refresh_days, 1), 30)));
  RETURN jsonb_build_object('ok', true, 'user_id', v_user, 'claims', app.local_claims(v_user), 'new_store', v_seller IS NOT NULL);
END
$function$;
