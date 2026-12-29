-- +migrate Up
-- Do not turn a pending verification from the former enrolment route into a shop.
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
  RETURN jsonb_build_object('ok', true, 'user_id', v_user, 'claims', app.local_claims(v_user), 'new_store', v_seller IS NOT NULL);
END
$function$;

ALTER TABLE public.coach_reviews ADD CONSTRAINT resolved_plan_cost CHECK (
 kind<>'plan' OR state NOT IN ('ready','consent') OR body->>'costUnknown' IS DISTINCT FROM 'true'
);
-- +migrate Down
ALTER TABLE public.coach_reviews DROP CONSTRAINT resolved_plan_cost;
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
