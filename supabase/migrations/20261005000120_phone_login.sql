-- =============================================================================
-- 20261005000120_phone_login
-- Log in and sign up with a mobile number (the code by SMS), an email, or both.
-- - local_users.phone (+98… as app.normalize_phone writes it, unique); email
--   is optional now; a user has at least one of the two.
-- - app.local_user_by(identifier): an email (has "@") or a mobile number.
-- - local_auth_request_code / local_auth_verify_code take either (the same
--   limits: 5 codes an hour per number or email, 30 per address).
-- - local_signup_request_v2(key, phone, email, store, code, ip): the account
--   is found or made by the phone if given, else the email; the other one is
--   added when free. The code goes to the phone when there is one.
-- - team_invite takes an email or a mobile number; team_members shows either.
-- Down: restores the 0115/0116 functions; refused while a user has no email
-- (unless --allow-data-loss, which deletes those users).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.local_users ALTER COLUMN email DROP NOT NULL;
ALTER TABLE public.local_users
  ADD COLUMN phone text CONSTRAINT local_users_phone_check CHECK (phone ~ '^\+989[0-9]{9}$'),
  ADD CONSTRAINT local_users_phone_key UNIQUE (phone),
  ADD CONSTRAINT local_users_has_login CHECK (email IS NOT NULL OR phone IS NOT NULL);
COMMENT ON COLUMN public.local_users.phone IS 'mobile number for SMS login codes, +989xxxxxxxxx (0120)';

CREATE OR REPLACE FUNCTION app.local_user_by(p_identifier text)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT u.id FROM public.local_users u
   WHERE CASE WHEN position('@' IN coalesce(p_identifier, '')) > 0 THEN u.email = lower(btrim(p_identifier))
              ELSE u.phone = app.normalize_phone(p_identifier) END
$function$;
REVOKE ALL ON FUNCTION app.local_user_by(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.local_auth_request_code(p_email_hash text, p_email text, p_code_hmac text, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid;
BEGIN
  IF p_email_hash !~ '^[0-9a-f]{64}$' OR p_code_hmac !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  DELETE FROM public.local_login_requests WHERE created_at < now() - interval '2 days';
  -- 5 codes an hour per email and 30 per address, known emails or not (no account probing by the limit)
  IF (SELECT count(*) FROM public.local_login_requests WHERE email_hash = p_email_hash AND created_at > now() - interval '1 hour') >= 5
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.local_login_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 30) THEN
    RETURN 'rate';
  END IF;
  INSERT INTO public.local_login_requests (email_hash, ip_hash) VALUES (p_email_hash, p_ip_hash);
  SELECT u.id INTO v_user FROM public.local_users u WHERE u.id = app.local_user_by(p_email) AND u.disabled_at IS NULL;
  IF v_user IS NULL THEN RETURN 'quiet'; END IF;
  -- a new code replaces the earlier ones
  UPDATE public.local_login_codes SET consumed_at = now() WHERE user_id = v_user AND consumed_at IS NULL;
  INSERT INTO public.local_login_codes (user_id, code_hmac, expires_at) VALUES (v_user, p_code_hmac, now() + interval '10 minutes');
  DELETE FROM public.local_login_codes WHERE created_at < now() - interval '2 days';
  RETURN 'send';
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

CREATE OR REPLACE FUNCTION public.local_signup_request_v2(p_key_hash text, p_phone text, p_email text, p_store_name text, p_code_hmac text, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_phone text := app.normalize_phone(nullif(btrim(p_phone), '')); v_email text := nullif(lower(btrim(p_email)), '');
  v_name text := btrim(p_store_name); v_user uuid; v_disabled timestamptz;
BEGIN
  IF p_key_hash !~ '^[0-9a-f]{64}$' OR p_code_hmac !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  IF v_name IS NULL OR length(v_name) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(p_phone), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).' USING ERRCODE = '22023'; END IF;
  IF v_email IS NOT NULL AND v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' THEN RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_phone IS NULL AND v_email IS NULL THEN RAISE EXCEPTION 'شماره همراه یا ایمیل را وارد کنید.' USING ERRCODE = '22023'; END IF;
  DELETE FROM public.local_login_requests WHERE created_at < now() - interval '2 days';
  IF (SELECT count(*) FROM public.local_login_requests WHERE email_hash = p_key_hash AND created_at > now() - interval '1 hour') >= 5
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.local_login_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 30)
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.local_signups WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 day') >= 5) THEN
    RETURN 'rate';
  END IF;
  INSERT INTO public.local_login_requests (email_hash, ip_hash) VALUES (p_key_hash, p_ip_hash);
  -- the phone decides the account when there is one; the email is added only when nobody else has it
  IF v_phone IS NOT NULL THEN
    INSERT INTO public.local_users (phone) VALUES (v_phone) ON CONFLICT (phone) DO NOTHING;
    SELECT id, disabled_at INTO v_user, v_disabled FROM public.local_users WHERE phone = v_phone;
    IF v_email IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.local_users WHERE email = v_email) THEN
      UPDATE public.local_users SET email = v_email WHERE id = v_user AND email IS NULL;
    END IF;
  ELSE
    INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
    SELECT id, disabled_at INTO v_user, v_disabled FROM public.local_users WHERE email = v_email;
  END IF;
  IF v_disabled IS NOT NULL THEN RETURN 'quiet'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.seller_members m WHERE m.user_id = v_user AND m.status = 'active') THEN
    INSERT INTO public.local_signups (user_id, store_name, ip_hash) VALUES (v_user, v_name, p_ip_hash)
    ON CONFLICT (user_id) DO UPDATE SET store_name = EXCLUDED.store_name, created_at = now();
  END IF;
  UPDATE public.local_login_codes SET consumed_at = now() WHERE user_id = v_user AND consumed_at IS NULL;
  INSERT INTO public.local_login_codes (user_id, code_hmac, expires_at) VALUES (v_user, p_code_hmac, now() + interval '10 minutes');
  DELETE FROM public.local_signups WHERE created_at < now() - interval '2 days';
  RETURN 'send';
END
$function$;
REVOKE ALL ON FUNCTION public.local_signup_request_v2(text, text, text, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.local_signup_request_v2(text, text, text, text, text, text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff') THEN RAISE EXCEPTION 'نقش باید «مالک» یا «کارمند» باشد.' USING ERRCODE = '22023'; END IF;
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

CREATE OR REPLACE FUNCTION public.team_members()
 RETURNS TABLE (user_id uuid, email text, role text, status text, created_at timestamptz, is_me boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT m.user_id, coalesce(u.email, u.phone), m.role, m.status, m.created_at, m.user_id = app.current_user_id()
  FROM public.seller_members m LEFT JOIN public.local_users u ON u.id = m.user_id
  WHERE m.seller_id = v_seller ORDER BY m.status, m.role DESC, m.created_at;
END
$function$;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.local_users WHERE email IS NULL) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'users without an email exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.team_members()
 RETURNS TABLE (user_id uuid, email text, role text, status text, created_at timestamptz, is_me boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  RETURN QUERY
  SELECT m.user_id, u.email, m.role, m.status, m.created_at, m.user_id = app.current_user_id()
  FROM public.seller_members m LEFT JOIN public.local_users u ON u.id = m.user_id
  WHERE m.seller_id = v_seller ORDER BY m.status, m.role DESC, m.created_at;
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
  IF p_role NOT IN ('owner', 'staff') THEN RAISE EXCEPTION 'نقش باید «مالک» یا «کارمند» باشد.' USING ERRCODE = '22023'; END IF;
  IF v_email IS NULL OR v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' OR length(v_email) > 254 THEN
    RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.local_users WHERE email = v_email AND id = app.current_user_id()) THEN
    RAISE EXCEPTION 'نقش خودتان را از اینجا نمی‌توانید تغییر دهید.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  SELECT id INTO v_user FROM public.local_users WHERE email = v_email;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_user, p_role, 'active',
          NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
  ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active';
  PERFORM app.audit_append(v_seller, 'team.invited', 'team', v_user, NULL, jsonb_build_object('role', p_role));
  RETURN v_user;
END
$function$;
DROP FUNCTION IF EXISTS public.local_signup_request_v2(text, text, text, text, text, text);
CREATE OR REPLACE FUNCTION public.local_auth_verify_code(p_email text, p_code_hmac text, p_refresh_hash text, p_refresh_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid; c public.local_login_codes%ROWTYPE; v_signup public.local_signups%ROWTYPE; v_seller uuid;
BEGIN
  IF p_refresh_hash !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  SELECT u.id INTO v_user FROM public.local_users u WHERE u.email = lower(btrim(p_email)) AND u.disabled_at IS NULL;
  IF v_user IS NULL THEN RETURN jsonb_build_object('ok', false); END IF;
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
CREATE OR REPLACE FUNCTION public.local_auth_request_code(p_email_hash text, p_email text, p_code_hmac text, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid;
BEGIN
  IF p_email_hash !~ '^[0-9a-f]{64}$' OR p_code_hmac !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  DELETE FROM public.local_login_requests WHERE created_at < now() - interval '2 days';
  -- 5 codes an hour per email and 30 per address, known emails or not (no account probing by the limit)
  IF (SELECT count(*) FROM public.local_login_requests WHERE email_hash = p_email_hash AND created_at > now() - interval '1 hour') >= 5
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.local_login_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 30) THEN
    RETURN 'rate';
  END IF;
  INSERT INTO public.local_login_requests (email_hash, ip_hash) VALUES (p_email_hash, p_ip_hash);
  SELECT u.id INTO v_user FROM public.local_users u WHERE u.email = lower(btrim(p_email)) AND u.disabled_at IS NULL;
  IF v_user IS NULL THEN RETURN 'quiet'; END IF;
  -- a new code replaces the earlier ones
  UPDATE public.local_login_codes SET consumed_at = now() WHERE user_id = v_user AND consumed_at IS NULL;
  INSERT INTO public.local_login_codes (user_id, code_hmac, expires_at) VALUES (v_user, p_code_hmac, now() + interval '10 minutes');
  DELETE FROM public.local_login_codes WHERE created_at < now() - interval '2 days';
  RETURN 'send';
END
$function$;
DROP FUNCTION IF EXISTS app.local_user_by(text);
DELETE FROM public.local_users WHERE email IS NULL;
ALTER TABLE public.local_users DROP CONSTRAINT local_users_has_login, DROP CONSTRAINT local_users_phone_key, DROP COLUMN phone;
ALTER TABLE public.local_users ALTER COLUMN email SET NOT NULL;
