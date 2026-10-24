-- =============================================================================
-- 20261005000115_local_auth
-- Email one-time-code login without Supabase Auth (AUTH_PROVIDER=local), for a
-- host that only has PostgreSQL and an SMTP server (an Iranian cloud). The app
-- keeps one login flow; only where users, codes and sessions live changes.
-- - public.local_users: an email per person (lower case, unique); disabled_at.
-- - public.local_login_requests: every code request (hashed email and IP) for
--   rate limits, kept 2 days; nothing about whether the email exists.
-- - public.local_login_codes: one-time codes as an HMAC (the app holds the
--   key, so a stolen table cannot be brute-forced), 10 minutes, 5 tries.
-- - public.local_sessions: refresh tokens as sha256, rotated on every use;
--   a reused (already rotated) token revokes its whole family.
-- - Login (no tenant claim yet; run as the system owner, like
--   custom_access_token_hook; executable only by app_public_actions):
--   local_auth_request_code(email_hash, email, code_hmac, ip_hash) → 'send' |
--   'quiet' (unknown or disabled: the page says the same) | 'rate';
--   local_auth_verify_code(email, code_hmac, refresh_hash) → user and claims;
--   local_auth_refresh(old_hash, new_hash) → user and claims (membership read
--   again, so a revoked member is out at the next refresh; a token rotated in
--   the last 10 seconds answers 'busy' instead of ending the session, for
--   parallel requests of one browser); local_auth_logout.
--   Claims come from custom_access_token_hook itself: one membership rule.
-- - The owner's team (0115, local provider): team_members(), team_invite(email,
--   role), team_set_status(user, active|revoked): the owner of the claimed
--   store only; the owner cannot revoke themself; audited.
-- Down: the functions and tables are dropped (refused while local users exist,
-- unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.local_users (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email       text NOT NULL UNIQUE CONSTRAINT local_users_email_check
                CHECK (email = lower(btrim(email)) AND email ~ '^[^[:space:]@]{1,64}@[^[:space:]@]{1,255}\.[^[:space:]@]{2,}$'),
  created_at  timestamptz NOT NULL DEFAULT now(),
  disabled_at timestamptz
);
COMMENT ON TABLE public.local_users IS 'people who log in with an email code when AUTH_PROVIDER=local (0115); system owner only';

CREATE TABLE public.local_login_requests (
  id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  email_hash text NOT NULL CHECK (email_hash ~ '^[0-9a-f]{64}$'),
  ip_hash    text CHECK (ip_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_local_login_requests_email ON public.local_login_requests (email_hash, created_at);
CREATE INDEX idx_local_login_requests_ip ON public.local_login_requests (ip_hash, created_at);

CREATE TABLE public.local_login_codes (
  id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  user_id     uuid NOT NULL REFERENCES public.local_users (id) ON DELETE CASCADE,
  code_hmac   text NOT NULL CHECK (code_hmac ~ '^[0-9a-f]{64}$'),
  expires_at  timestamptz NOT NULL,
  attempts    integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 5),
  consumed_at timestamptz,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_local_login_codes_user ON public.local_login_codes (user_id, created_at DESC);

CREATE TABLE public.local_sessions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id     uuid NOT NULL REFERENCES public.local_users (id) ON DELETE CASCADE,
  family      uuid NOT NULL,
  token_hash  text NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  expires_at  timestamptz NOT NULL,
  revoked_at  timestamptz,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_local_sessions_user ON public.local_sessions (user_id, created_at);
CREATE INDEX idx_local_sessions_family ON public.local_sessions (family);

-- no application role reads or writes these tables: only the login functions below (system owner)
ALTER TABLE public.local_users ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.local_login_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.local_login_codes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.local_sessions ENABLE ROW LEVEL SECURITY;
CREATE POLICY local_users_none ON public.local_users FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
CREATE POLICY local_login_requests_none ON public.local_login_requests FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
CREATE POLICY local_login_codes_none ON public.local_login_codes FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
CREATE POLICY local_sessions_none ON public.local_sessions FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
REVOKE ALL ON public.local_users, public.local_login_requests, public.local_login_codes, public.local_sessions FROM PUBLIC, anon, authenticated;

-- the claims of a user, by the same rule Supabase uses (custom_access_token_hook)
CREATE OR REPLACE FUNCTION app.local_claims(p_user uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT public.custom_access_token_hook(jsonb_build_object('user_id', p_user, 'claims', jsonb_build_object('sub', p_user, 'role', 'authenticated'))) -> 'claims'
$function$;
REVOKE ALL ON FUNCTION app.local_claims(uuid) FROM PUBLIC;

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

CREATE OR REPLACE FUNCTION public.local_auth_verify_code(p_email text, p_code_hmac text, p_refresh_hash text, p_refresh_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid; c public.local_login_codes%ROWTYPE;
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
  INSERT INTO public.local_sessions (user_id, family, token_hash, expires_at)
  VALUES (v_user, gen_random_uuid(), p_refresh_hash, now() + make_interval(days => least(greatest(p_refresh_days, 1), 30)));
  RETURN jsonb_build_object('ok', true, 'user_id', v_user, 'claims', app.local_claims(v_user));
END
$function$;

CREATE OR REPLACE FUNCTION public.local_auth_refresh(p_old_hash text, p_new_hash text, p_refresh_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE s public.local_sessions%ROWTYPE;
BEGIN
  IF p_old_hash !~ '^[0-9a-f]{64}$' OR p_new_hash !~ '^[0-9a-f]{64}$' THEN RETURN jsonb_build_object('ok', false); END IF;
  SELECT * INTO s FROM public.local_sessions WHERE token_hash = p_old_hash FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false); END IF;
  IF s.revoked_at IS NOT NULL THEN
    -- two requests of the same browser at the same moment (parallel page loads) both send the old token: the
    -- one that lost the race within 10 seconds of the rotation is only told to wait, the session stays
    IF s.revoked_at > now() - interval '10 seconds' AND EXISTS (
         SELECT 1 FROM public.local_sessions n WHERE n.family = s.family AND n.created_at >= s.revoked_at AND n.revoked_at IS NULL) THEN
      RETURN jsonb_build_object('ok', false, 'busy', true);
    END IF;
    -- a rotated token used again later: someone else holds a copy; the whole session ends
    UPDATE public.local_sessions SET revoked_at = coalesce(revoked_at, now()) WHERE family = s.family;
    RETURN jsonb_build_object('ok', false, 'reused', true);
  END IF;
  IF s.expires_at <= now() OR EXISTS (SELECT 1 FROM public.local_users u WHERE u.id = s.user_id AND u.disabled_at IS NOT NULL) THEN
    UPDATE public.local_sessions SET revoked_at = now() WHERE id = s.id;
    RETURN jsonb_build_object('ok', false);
  END IF;
  UPDATE public.local_sessions SET revoked_at = now() WHERE id = s.id;
  INSERT INTO public.local_sessions (user_id, family, token_hash, expires_at)
  VALUES (s.user_id, s.family, p_new_hash, now() + make_interval(days => least(greatest(p_refresh_days, 1), 30)));
  DELETE FROM public.local_sessions WHERE expires_at < now() - interval '30 days';
  RETURN jsonb_build_object('ok', true, 'user_id', s.user_id, 'claims', app.local_claims(s.user_id));
END
$function$;

CREATE OR REPLACE FUNCTION public.local_auth_logout(p_hash text)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  UPDATE public.local_sessions SET revoked_at = now()
   WHERE family = (SELECT family FROM public.local_sessions WHERE token_hash = p_hash) AND revoked_at IS NULL
$function$;

REVOKE ALL ON FUNCTION public.local_auth_request_code(text, text, text, text), public.local_auth_verify_code(text, text, text, integer),
  public.local_auth_refresh(text, text, integer), public.local_auth_logout(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.local_auth_request_code(text, text, text, text), public.local_auth_verify_code(text, text, text, integer),
  public.local_auth_refresh(text, text, integer), public.local_auth_logout(text) TO app_public_actions;

-- the owner's team (local provider): who may log in to this store, and as what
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

REVOKE ALL ON FUNCTION public.team_members(), public.team_invite(text, text), public.team_set_status(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.team_members(), public.team_invite(text, text), public.team_set_status(uuid, text) TO authenticated;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.local_users) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'local users exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.team_set_status(uuid, text);
DROP FUNCTION IF EXISTS public.team_invite(text, text);
DROP FUNCTION IF EXISTS public.team_members();
DROP FUNCTION IF EXISTS public.local_auth_logout(text);
DROP FUNCTION IF EXISTS public.local_auth_refresh(text, text, integer);
DROP FUNCTION IF EXISTS public.local_auth_verify_code(text, text, text, integer);
DROP FUNCTION IF EXISTS public.local_auth_request_code(text, text, text, text);
DROP FUNCTION IF EXISTS app.local_claims(uuid);
DROP TABLE IF EXISTS public.local_sessions;
DROP TABLE IF EXISTS public.local_login_codes;
DROP TABLE IF EXISTS public.local_login_requests;
DROP TABLE IF EXISTS public.local_users;
