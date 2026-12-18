-- +migrate Up
-- Local authentication only; no changes to store permissions, POS, or Supabase Auth.
CREATE TABLE app.password_credentials (
 user_id uuid PRIMARY KEY REFERENCES public.local_users(id) ON DELETE CASCADE,
 verifier text NOT NULL CHECK (verifier ~ '^scrypt[$]131072[$]8[$]1[$][a-f0-9]{32}[$][a-f0-9]{64}$'),
 changed_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE app.password_devices (
 user_id uuid REFERENCES public.local_users(id) ON DELETE CASCADE,
 token_hash text NOT NULL CHECK(token_hash ~ '^[a-f0-9]{64}$'),
 expires_at timestamptz NOT NULL, PRIMARY KEY(user_id,token_hash)
);
CREATE TABLE app.password_challenges (
 token_hash text PRIMARY KEY CHECK(token_hash ~ '^[a-f0-9]{64}$'),
 user_id uuid NOT NULL REFERENCES public.local_users(id) ON DELETE CASCADE,
 verifier text NOT NULL, code_hash text NOT NULL, destination text NOT NULL,
 device_hash text, expires_at timestamptz NOT NULL, attempts int NOT NULL DEFAULT 0
);
CREATE TABLE app.password_attempts (
 account_key text NOT NULL, ip_key text, created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX password_attempt_account_idx ON app.password_attempts(account_key,created_at);
CREATE INDEX password_attempt_ip_idx ON app.password_attempts(ip_key,created_at);
ALTER TABLE app.password_credentials ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.password_devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.password_challenges ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.password_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.password_credentials,app.password_devices,app.password_challenges,app.password_attempts FROM PUBLIC,anon,authenticated,app_public_actions,app_definer;
ALTER TABLE public.local_sessions ADD COLUMN password_until timestamptz;
-- Old access tokens do not contain a password session family. Existing local sessions must sign in again.
UPDATE public.local_sessions SET revoked_at=now() WHERE revoked_at IS NULL;
UPDATE public.local_login_codes SET consumed_at=now() WHERE consumed_at IS NULL;

CREATE FUNCTION app.password_privileged(u uuid) RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM public.platform_operators WHERE user_id=u) OR EXISTS(SELECT FROM app.support_leads WHERE user_id=u)
 OR EXISTS(SELECT FROM app.kimia_team WHERE user_id=u AND kind='lead')
$$;
CREATE FUNCTION app.password_active(u uuid) RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM public.local_users WHERE id=u AND disabled_at IS NULL)
 AND NOT EXISTS(SELECT FROM app.kimia_team WHERE user_id=u AND NOT enabled)
 AND (app.local_claims(u) ? 'seller_id' OR coalesce((app.local_claims(u)->>'kimia_team')::boolean,false))
$$;
CREATE FUNCTION app.password_primary(u uuid) RETURNS text LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(phone,email) FROM public.local_users WHERE id=u AND disabled_at IS NULL
$$;
CREATE FUNCTION app.password_session(u uuid, h text) RETURNS jsonb LANGUAGE plpgsql SET search_path='' AS $$
DECLARE f uuid:=gen_random_uuid(); deadline timestamptz:=now()+CASE WHEN app.password_privileged(u) THEN interval '12 hours' ELSE interval '24 hours' END;
BEGIN
 IF h IS NULL OR h !~ '^[a-f0-9]{64}$' OR NOT app.password_active(u) THEN RETURN jsonb_build_object('ok',false); END IF;
 INSERT INTO public.local_sessions(user_id,family,token_hash,expires_at,password_until) VALUES(u,f,h,deadline,deadline);
 RETURN jsonb_build_object('ok',true,'user_id',u,'claims',app.local_claims(u),'family',f);
END $$;
REVOKE ALL ON FUNCTION app.password_privileged(uuid),app.password_active(uuid),app.password_primary(uuid),app.password_session(uuid,text) FROM PUBLIC,anon,authenticated,app_public_actions;

-- Existing OTP provisioning/signup logic, callable only by the owner of these security-definer functions.
CREATE OR REPLACE FUNCTION app.password_enroll_code(p_email text, p_code_hmac text, p_refresh_hash text, p_refresh_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY INVOKER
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
  RETURN jsonb_build_object('ok', true, 'user_id', v_user, 'claims', app.local_claims(v_user), 'new_store', v_seller IS NOT NULL);
END
$function$;

REVOKE ALL ON FUNCTION app.password_enroll_code(text,text,text,integer) FROM PUBLIC,anon,authenticated,app_public_actions;
-- Keep the original database interface for legacy fixtures/integrations, but password accounts cannot use it.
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

-- No legacy login is accepted by the web app; only sessions with a live password family are accepted.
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
  IF s.expires_at <= now() OR s.password_until IS NOT NULL AND (s.password_until <= now() OR NOT app.password_active(s.user_id)) OR EXISTS (SELECT 1 FROM public.local_users u WHERE u.id = s.user_id AND u.disabled_at IS NOT NULL) THEN
    UPDATE public.local_sessions SET revoked_at = now() WHERE id = s.id;
    RETURN jsonb_build_object('ok', false);
  END IF;
  UPDATE public.local_sessions SET revoked_at = now() WHERE id = s.id;
  INSERT INTO public.local_sessions (user_id, family, token_hash, expires_at, password_until)
  VALUES (s.user_id, s.family, p_new_hash, least(now() + make_interval(days => least(greatest(p_refresh_days, 1), 30)), coalesce(s.password_until, 'infinity'::timestamptz)), s.password_until);
  DELETE FROM public.local_sessions WHERE expires_at < now() - interval '30 days';
  RETURN jsonb_build_object('ok', true, 'user_id', s.user_id, 'claims', app.local_claims(s.user_id), 'family', CASE WHEN s.password_until IS NOT NULL THEN s.family END);
END
$function$;


CREATE FUNCTION public.local_password_request(k text, ident text, digest text, ip text) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.local_user_by(ident); dest text:=app.password_primary(u);
BEGIN
 IF k IS NULL OR k !~ '^[0-9a-f]{64}$' OR digest IS NULL OR digest !~ '^[0-9a-f]{64}$' OR (ip IS NOT NULL AND ip !~ '^[0-9a-f]{64}$') THEN RETURN 'rate'; END IF;
 PERFORM pg_advisory_xact_lock(1263095105,3);
 DELETE FROM public.local_login_requests WHERE created_at < now()-interval '2 days';
 IF (SELECT count(*) FROM public.local_login_requests WHERE email_hash=k AND created_at>now()-interval '1 hour')>=5
 OR (ip IS NOT NULL AND (SELECT count(*) FROM public.local_login_requests WHERE ip_hash=ip AND created_at>now()-interval '1 hour')>=30) THEN RETURN 'rate'; END IF;
 INSERT INTO public.local_login_requests(email_hash,ip_hash) VALUES(k,ip);
 IF u IS NULL OR dest IS DISTINCT FROM ident OR (app.password_privileged(u) AND EXISTS(SELECT FROM app.password_credentials WHERE user_id=u))
 OR EXISTS(SELECT FROM app.kimia_team WHERE user_id=u AND NOT enabled) THEN RETURN 'quiet'; END IF;
 PERFORM 1 FROM public.local_users WHERE id=u FOR UPDATE;
 IF app.password_primary(u) IS DISTINCT FROM ident OR (app.password_privileged(u) AND EXISTS(SELECT FROM app.password_credentials WHERE user_id=u)) THEN RETURN 'quiet'; END IF;
 UPDATE public.local_login_codes SET consumed_at=now() WHERE user_id=u AND consumed_at IS NULL;
 INSERT INTO public.local_login_codes(user_id,code_hmac,expires_at) VALUES(u,digest,now()+interval '10 minutes');
 DELETE FROM public.local_login_codes WHERE created_at<now()-interval '2 days';
 RETURN 'send';
END $$;
CREATE FUNCTION public.local_password_set(ident text, digest text, p_verifier text, h text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.local_user_by(ident); r jsonb;
BEGIN
 IF u IS NULL OR digest IS NULL OR digest !~ '^[a-f0-9]{64}$' OR h IS NULL OR h !~ '^[a-f0-9]{64}$' OR p_verifier IS NULL OR p_verifier !~ '^scrypt[$]131072[$]8[$]1[$][a-f0-9]{32}[$][a-f0-9]{64}$' OR app.password_primary(u) IS DISTINCT FROM ident THEN RETURN jsonb_build_object('ok',false); END IF;
 PERFORM 1 FROM public.local_users WHERE id=u FOR UPDATE;
 IF app.password_primary(u) IS DISTINCT FROM ident OR EXISTS(SELECT FROM app.kimia_team WHERE user_id=u AND NOT enabled) OR
    (app.password_privileged(u) AND EXISTS(SELECT FROM app.password_credentials WHERE user_id=u)) THEN RETURN jsonb_build_object('ok',false); END IF;
 -- The internal routine consumes the code and completes signup atomically, without issuing a session.
 r:=app.password_enroll_code(ident,digest,h,1);
 IF NOT coalesce((r->>'ok')::boolean,false) THEN RETURN r; END IF;
 IF NOT app.password_active(u) THEN RETURN jsonb_build_object('ok',false); END IF;
 INSERT INTO app.password_credentials(user_id,verifier) VALUES(u,p_verifier) ON CONFLICT(user_id) DO UPDATE SET verifier=excluded.verifier,changed_at=now();
 UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=u AND revoked_at IS NULL;
 DELETE FROM app.password_devices WHERE user_id=u;
 DELETE FROM app.password_challenges WHERE user_id=u;
 -- Enrollment/reset never grants an authenticated session: fresh password + OTP login follows.
 RETURN jsonb_build_object('ok',true,'user_id',u,'new_store',coalesce((r->>'new_store')::boolean,false));
END $$;

CREATE FUNCTION public.local_password_lookup(ident text, k text, ip text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.local_user_by(ident); ak text:=coalesce(u::text,k); v text;
BEGIN
 IF k IS NULL OR k !~ '^[a-f0-9]{64}$' OR (ip IS NOT NULL AND ip !~ '^[a-f0-9]{64}$') THEN RETURN jsonb_build_object('rate',true); END IF;
 -- Serialize per account and per IP; aliases share one account bucket. Global cap limits hash DoS.
 PERFORM pg_advisory_xact_lock(1263095105,2);
 DELETE FROM app.password_attempts WHERE created_at<now()-interval '1 hour';
 IF (SELECT count(*) FROM app.password_attempts WHERE account_key=ak AND created_at>now()-interval '15 minutes')>=8
 OR (ip IS NOT NULL AND (SELECT count(*) FROM app.password_attempts WHERE ip_key=ip AND created_at>now()-interval '15 minutes')>=40)
 OR (SELECT count(*) FROM app.password_attempts WHERE created_at>now()-interval '1 minute')>=120 THEN RETURN jsonb_build_object('rate',true); END IF;
 INSERT INTO app.password_attempts(account_key,ip_key) VALUES(ak,ip);
 IF app.password_active(u) THEN SELECT verifier INTO v FROM app.password_credentials WHERE user_id=u; END IF;
 RETURN jsonb_build_object('verifier',v,'user_id',CASE WHEN v IS NOT NULL THEN u END);
END $$;
CREATE FUNCTION public.local_password_start(u uuid, v text, refresh_hash text, challenge_hash text, code_hash text, existing_device text, new_device text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE dest text;
BEGIN
 PERFORM 1 FROM public.local_users WHERE id=u FOR UPDATE;
 IF NOT app.password_active(u) OR NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u AND verifier=v) THEN RETURN jsonb_build_object('ok',false); END IF;
 IF NOT app.password_privileged(u) AND EXISTS(SELECT FROM app.password_devices WHERE user_id=u AND token_hash=existing_device AND expires_at>now()) THEN
   RETURN app.password_session(u,refresh_hash);
 END IF;
 dest:=app.password_primary(u);
 IF dest IS NULL OR challenge_hash IS NULL OR code_hash IS NULL OR challenge_hash !~ '^[a-f0-9]{64}$' OR code_hash !~ '^[a-f0-9]{64}$' OR (new_device IS NOT NULL AND new_device !~ '^[a-f0-9]{64}$') THEN RETURN jsonb_build_object('ok',false); END IF;
 DELETE FROM app.password_challenges WHERE expires_at<=now();
 IF (SELECT count(*) FROM app.password_challenges WHERE user_id=u AND expires_at>now())>=3 THEN RETURN jsonb_build_object('rate',true); END IF;
 INSERT INTO app.password_challenges(token_hash,user_id,verifier,code_hash,destination,device_hash,expires_at)
 VALUES(challenge_hash,u,v,code_hash,dest,CASE WHEN app.password_privileged(u) THEN NULL ELSE new_device END,now()+interval '10 minutes');
 RETURN jsonb_build_object('mfa',true,'destination',dest);
END $$;
CREATE FUNCTION public.local_password_confirm(challenge_hash text, digest text, refresh_hash text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE c app.password_challenges%ROWTYPE; r jsonb; u uuid;
BEGIN
 SELECT user_id INTO u FROM app.password_challenges WHERE token_hash=challenge_hash;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false); END IF;
 PERFORM 1 FROM public.local_users WHERE id=u FOR UPDATE;
 SELECT * INTO c FROM app.password_challenges WHERE token_hash=challenge_hash AND user_id=u FOR UPDATE;
 IF NOT FOUND OR c.expires_at<=now() OR c.attempts>=5 THEN RETURN jsonb_build_object('ok',false); END IF;
 IF c.code_hash IS DISTINCT FROM digest THEN
   UPDATE app.password_challenges SET attempts=attempts+1 WHERE token_hash=challenge_hash;
   RETURN jsonb_build_object('ok',false);
 END IF;
 -- Account lock is already held. A reset or disable invalidates the challenge.
 IF NOT app.password_active(c.user_id) OR app.password_primary(c.user_id) IS DISTINCT FROM c.destination
 OR NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=c.user_id AND verifier=c.verifier) THEN RETURN jsonb_build_object('ok',false); END IF;
 DELETE FROM app.password_challenges WHERE token_hash=challenge_hash;
 r:=app.password_session(c.user_id,refresh_hash);
 IF coalesce((r->>'ok')::boolean,false) AND c.device_hash IS NOT NULL AND NOT app.password_privileged(c.user_id) THEN
   DELETE FROM app.password_devices WHERE user_id=c.user_id AND expires_at<=now();
   INSERT INTO app.password_devices(user_id,token_hash,expires_at) VALUES(c.user_id,c.device_hash,now()+interval '30 days') ON CONFLICT DO NOTHING;
   RETURN r || jsonb_build_object('remember',true);
 END IF;
 RETURN r;
END $$;
CREATE FUNCTION public.local_password_session_live(u uuid, f uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT app.password_active(u) AND EXISTS(SELECT FROM public.local_sessions WHERE user_id=u AND family=f AND revoked_at IS NULL AND expires_at>now() AND password_until>now())
$$;
REVOKE ALL ON FUNCTION public.local_password_request(text,text,text,text),public.local_password_set(text,text,text,text),public.local_password_lookup(text,text,text),public.local_password_start(uuid,text,text,text,text,text,text),public.local_password_confirm(text,text,text),public.local_password_session_live(uuid,uuid) FROM PUBLIC,anon,authenticated,app_definer;
GRANT EXECUTE ON FUNCTION public.local_password_request(text,text,text,text),public.local_password_set(text,text,text,text),public.local_password_lookup(text,text,text),public.local_password_start(uuid,text,text,text,text,text,text),public.local_password_confirm(text,text,text),public.local_password_session_live(uuid,uuid) TO app_public_actions;

-- Disable/re-enable or contact changes must not silently revive trusted devices.
CREATE FUNCTION app.password_revoke_on_user_change() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 IF TG_TABLE_NAME='local_users' THEN
   IF NEW.disabled_at IS NOT DISTINCT FROM OLD.disabled_at AND NEW.phone IS NOT DISTINCT FROM OLD.phone AND NEW.email IS NOT DISTINCT FROM OLD.email THEN RETURN NEW; END IF;
   u:=NEW.id;
 ELSE
   IF NEW.enabled IS NOT DISTINCT FROM OLD.enabled THEN RETURN NEW; END IF;
   u:=NEW.user_id;
 END IF;
 UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=u AND revoked_at IS NULL;
 DELETE FROM app.password_devices WHERE user_id=u;
 DELETE FROM app.password_challenges WHERE user_id=u;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.password_revoke_on_user_change() FROM PUBLIC,anon,authenticated,app_public_actions;
CREATE TRIGGER password_revoke_contact AFTER UPDATE OF phone,email,disabled_at ON public.local_users FOR EACH ROW EXECUTE FUNCTION app.password_revoke_on_user_change();
CREATE TRIGGER password_revoke_team AFTER UPDATE OF enabled ON app.kimia_team FOR EACH ROW EXECUTE FUNCTION app.password_revoke_on_user_change();

-- +migrate Down
-- Intentional fail closed: downgrade must not silently re-enable OTP-only login.
DO $$ BEGIN RAISE EXCEPTION 'Restore the pre-password backup and rotate session secrets for an intentional rollback'; END $$;
