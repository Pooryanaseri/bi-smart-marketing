-- =============================================================================
-- 20261005000116_signup_billing
-- A seller can start alone (AUTH_PROVIDER=local, SIGNUP_ENABLED=true) and pay
-- for the app through an Iranian gateway.
-- - public.local_signups: a pending store (name) per email until the email
--   code is proven; local_auth_verify_code then creates the store, its owner
--   and a 14-day trial (audited 'store.signed_up'). An existing member who
--   "signs up" again just logs in: the page never tells which.
--   local_signup_request: the same limits as the login, plus 5 new stores a
--   day per address.
-- - public.billing_plans: what the operator sells (monthly price in toman,
--   set by the operator; inactive until priced). Global, read-only to users.
-- - public.subscriptions: one per store created by signup (stores created by
--   the operator have none and are not billed). app.subscription_state →
--   trial | active | grace (7 days after the end) | expired | unmanaged.
-- - public.billing_payments: one row per payment attempt; the amount is
--   computed here from the plan, never taken from the browser; idempotent per
--   key; paid only after the gateway's verify (billing_confirm, server only).
-- - job_active_sellers skips expired stores: the worker stops analysing and
--   messaging for them; nothing is deleted and the owner can still log in and pay.
-- Down: restores 0115's verify and the old job_active_sellers; refuses while
-- signups, subscriptions or payments exist (unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE OR REPLACE FUNCTION app.trial_length() RETURNS interval LANGUAGE sql IMMUTABLE SET search_path TO '' AS $function$ SELECT interval '14 days' $function$;
CREATE OR REPLACE FUNCTION app.billing_grace() RETURNS interval LANGUAGE sql IMMUTABLE SET search_path TO '' AS $function$ SELECT interval '7 days' $function$;

CREATE TABLE public.local_signups (
  user_id     uuid PRIMARY KEY REFERENCES public.local_users (id) ON DELETE CASCADE,
  store_name  text NOT NULL CHECK (length(btrim(store_name)) BETWEEN 2 AND 80),
  ip_hash     text CHECK (ip_hash ~ '^[0-9a-f]{64}$'),
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_local_signups_ip ON public.local_signups (ip_hash, created_at);
COMMENT ON TABLE public.local_signups IS 'a store waiting for its owner to prove the email (0116); system owner only';
ALTER TABLE public.local_signups ENABLE ROW LEVEL SECURITY;
CREATE POLICY local_signups_none ON public.local_signups FOR ALL TO authenticated, anon USING (false) WITH CHECK (false);
REVOKE ALL ON public.local_signups FROM PUBLIC, anon, authenticated;

CREATE TABLE public.billing_plans (
  key            text PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]{1,30}$'),
  name_fa        text NOT NULL,
  monthly_toman  bigint CHECK (monthly_toman > 0),
  active         boolean NOT NULL DEFAULT false,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT billing_plans_priced CHECK (NOT active OR monthly_toman IS NOT NULL)
);
COMMENT ON TABLE public.billing_plans IS 'what the operator sells (0116): not tenant data; the price is set by the operator';
INSERT INTO public.billing_plans (key, name_fa) VALUES ('standard', 'اشتراک کامل');
ALTER TABLE public.billing_plans ENABLE ROW LEVEL SECURITY;
-- a price list, the same for everyone: users read the plans on sale, nothing else
CREATE POLICY billing_plans_on_sale ON public.billing_plans FOR SELECT TO authenticated USING (active);
REVOKE ALL ON public.billing_plans FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_plans TO authenticated;

CREATE TABLE public.subscriptions (
  seller_id      uuid PRIMARY KEY REFERENCES public.sellers (id),
  plan_key       text NOT NULL REFERENCES public.billing_plans (key),
  trial_ends_at  timestamptz NOT NULL,
  paid_until     timestamptz,
  created_at     timestamptz NOT NULL DEFAULT now(),
  updated_at     timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.subscriptions IS 'the store''s subscription (0116); only stores created by signup have one';
CREATE INDEX idx_subscriptions_created ON public.subscriptions (created_at);
ALTER TABLE public.subscriptions ENABLE ROW LEVEL SECURITY;
CREATE POLICY subscriptions_tenant_select ON public.subscriptions FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY subscriptions_definer_tenant ON public.subscriptions FOR SELECT TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.subscriptions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.subscriptions TO authenticated, app_definer;

CREATE TABLE public.billing_payments (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id        uuid NOT NULL REFERENCES public.sellers (id),
  plan_key         text NOT NULL REFERENCES public.billing_plans (key),
  months           integer NOT NULL CHECK (months IN (1, 3, 12)),
  amount_rial      bigint NOT NULL CHECK (amount_rial > 0),
  gateway          text NOT NULL CHECK (gateway IN ('zarinpal', 'sandbox')),
  authority        text UNIQUE CHECK (authority ~ '^[A-Za-z0-9_-]{8,64}$'),
  ref_id           text,
  status           text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'paid', 'failed')),
  idempotency_key  text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 100),
  created_by       uuid,
  created_at       timestamptz NOT NULL DEFAULT now(),
  paid_at          timestamptz,
  CONSTRAINT billing_payments_key UNIQUE (seller_id, idempotency_key),
  CONSTRAINT billing_payments_paid CHECK (status <> 'paid' OR (paid_at IS NOT NULL AND ref_id IS NOT NULL))
);
COMMENT ON TABLE public.billing_payments IS 'payment attempts for the subscription (0116); paid only after the gateway verified';
CREATE INDEX idx_billing_payments_seller_created ON public.billing_payments (seller_id, created_at);
ALTER TABLE public.billing_payments ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_payments_owner_select ON public.billing_payments FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY billing_payments_definer_tenant ON public.billing_payments FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.billing_payments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_payments TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.billing_payments TO app_definer;
GRANT SELECT ON public.billing_plans TO app_definer;
CREATE POLICY billing_plans_definer ON public.billing_plans FOR SELECT TO app_definer USING (active);
CREATE TRIGGER billing_payments_enforce_seller_id BEFORE INSERT OR UPDATE ON public.billing_payments
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

-- where a store stands; no row = a store the operator manages (never stopped for billing)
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
REVOKE ALL ON FUNCTION app.subscription_state(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.subscription_state(uuid) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION public.job_active_sellers()
 RETURNS TABLE(id uuid, name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT s.id, s.name FROM public.sellers s WHERE s.status = 'active'
    -- a store whose subscription ran out (0116) rests: no analysis, no message; its data stays
    AND app.subscription_state(s.id) ->> 'state' <> 'expired'
  ORDER BY s.name
$function$;

-- signup: the store waits for the proven email; the code goes out as for a login
CREATE OR REPLACE FUNCTION public.local_signup_request(p_email_hash text, p_email text, p_store_name text, p_code_hmac text, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_email text := lower(btrim(p_email)); v_name text := btrim(p_store_name); v_user uuid; v_disabled timestamptz;
BEGIN
  IF p_email_hash !~ '^[0-9a-f]{64}$' OR p_code_hmac !~ '^[0-9a-f]{64}$' THEN RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023'; END IF;
  IF v_name IS NULL OR length(v_name) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  DELETE FROM public.local_login_requests WHERE created_at < now() - interval '2 days';
  IF (SELECT count(*) FROM public.local_login_requests WHERE email_hash = p_email_hash AND created_at > now() - interval '1 hour') >= 5
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.local_login_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 30)
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.local_signups WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 day') >= 5) THEN
    RETURN 'rate';
  END IF;
  INSERT INTO public.local_login_requests (email_hash, ip_hash) VALUES (p_email_hash, p_ip_hash);
  INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  SELECT id, disabled_at INTO v_user, v_disabled FROM public.local_users WHERE email = v_email;
  IF v_disabled IS NOT NULL THEN RETURN 'quiet'; END IF;
  -- already a member somewhere: the code just logs them in (no second store, and the page says the same)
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
REVOKE ALL ON FUNCTION public.local_signup_request(text, text, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.local_signup_request(text, text, text, text, text) TO app_public_actions;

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

-- the store's subscription and the plans on sale, for the frame and /billing
CREATE OR REPLACE FUNCTION public.subscription_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT app.subscription_state(app.require_seller())
$function$;
ALTER FUNCTION public.subscription_status() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.subscription_status() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.subscription_status() TO authenticated;

-- the owner starts a payment: the amount comes from the plan, here; the same key returns the same attempt
CREATE OR REPLACE FUNCTION public.billing_start(p_plan text, p_months integer, p_gateway text, p_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_price bigint; r public.billing_payments%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اشتراک را پرداخت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_months NOT IN (1, 3, 12) THEN RAISE EXCEPTION 'مدت اشتراک باید ۱، ۳ یا ۱۲ ماه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT monthly_toman INTO v_price FROM public.billing_plans WHERE key = p_plan AND active;
  IF v_price IS NULL THEN RAISE EXCEPTION 'این اشتراک فعلاً فروخته نمی‌شود.' USING ERRCODE = '22023'; END IF;
  SELECT * INTO r FROM public.billing_payments WHERE seller_id = v_seller AND idempotency_key = p_key;
  IF NOT FOUND THEN
    INSERT INTO public.billing_payments (seller_id, plan_key, months, amount_rial, gateway, idempotency_key, created_by)
    VALUES (v_seller, p_plan, p_months, v_price * p_months * 10, p_gateway, p_key, app.current_user_id())
    RETURNING * INTO r;
  END IF;
  RETURN jsonb_build_object('id', r.id, 'amount_rial', r.amount_rial, 'status', r.status, 'authority', r.authority, 'months', r.months);
END
$function$;
ALTER FUNCTION public.billing_start(text, integer, text, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.billing_start(text, integer, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.billing_start(text, integer, text, text) TO authenticated;

-- the gateway's ticket for the attempt (or NULL: the gateway refused, the attempt failed)
CREATE OR REPLACE FUNCTION public.billing_set_authority(p_id uuid, p_authority text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اشتراک را پرداخت می‌کند.' USING ERRCODE = '42501'; END IF;
  UPDATE public.billing_payments SET authority = p_authority, status = CASE WHEN p_authority IS NULL THEN 'failed' ELSE status END
   WHERE id = p_id AND seller_id = app.require_seller() AND status = 'pending' AND authority IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'payment not pending' USING ERRCODE = 'P0002'; END IF;
END
$function$;
ALTER FUNCTION public.billing_set_authority(uuid, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.billing_set_authority(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.billing_set_authority(uuid, text) TO authenticated;

-- the gateway sends the payer back with the ticket only (no session needed): the server looks up the amount
-- here, asks the gateway to verify that amount, and only then confirms
CREATE OR REPLACE FUNCTION public.billing_payment_by_authority(p_authority text)
 RETURNS TABLE (id uuid, amount_rial bigint, gateway text, status text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT p.id, p.amount_rial, p.gateway, p.status FROM public.billing_payments p WHERE p.authority = p_authority
$function$;
REVOKE ALL ON FUNCTION public.billing_payment_by_authority(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.billing_payment_by_authority(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.billing_confirm(p_authority text, p_ref_id text, p_ok boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE p public.billing_payments%ROWTYPE; v_until timestamptz;
BEGIN
  SELECT * INTO p FROM public.billing_payments WHERE authority = p_authority FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown'); END IF;
  IF p.status <> 'pending' THEN   -- the gateway may send the payer back twice: once is enough
    RETURN jsonb_build_object('status', p.status, 'paid_until', (SELECT paid_until FROM public.subscriptions WHERE seller_id = p.seller_id));
  END IF;
  IF NOT p_ok OR p_ref_id IS NULL OR btrim(p_ref_id) = '' THEN
    UPDATE public.billing_payments SET status = 'failed' WHERE id = p.id;
    RETURN jsonb_build_object('status', 'failed');
  END IF;
  UPDATE public.billing_payments SET status = 'paid', ref_id = p_ref_id, paid_at = now() WHERE id = p.id;
  -- paid time starts after what is already covered (the trial or an earlier payment), so nothing is lost
  INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until)
  VALUES (p.seller_id, p.plan_key, now(), now() + make_interval(months => p.months))
  ON CONFLICT (seller_id) DO UPDATE SET plan_key = EXCLUDED.plan_key, updated_at = now(),
    paid_until = greatest(now(), public.subscriptions.trial_ends_at, coalesce(public.subscriptions.paid_until, now())) + make_interval(months => p.months)
  RETURNING paid_until INTO v_until;
  PERFORM app.audit_append(p.seller_id, 'billing.paid', 'billing_payment', p.id, NULL,
    jsonb_build_object('months', p.months, 'amount_rial', p.amount_rial, 'ref_id', p_ref_id, 'paid_until', v_until));
  RETURN jsonb_build_object('status', 'paid', 'paid_until', v_until);
END
$function$;
REVOKE ALL ON FUNCTION public.billing_confirm(text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.billing_confirm(text, text, boolean) TO app_public_actions;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.billing_payments) OR EXISTS (SELECT 1 FROM public.subscriptions) OR EXISTS (SELECT 1 FROM public.local_signups))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'subscriptions, payments or signups exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.billing_confirm(text, text, boolean);
DROP FUNCTION IF EXISTS public.billing_payment_by_authority(text);
DROP FUNCTION IF EXISTS public.billing_set_authority(uuid, text);
DROP FUNCTION IF EXISTS public.billing_start(text, integer, text, text);
DROP FUNCTION IF EXISTS public.subscription_status();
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
DROP FUNCTION IF EXISTS public.local_signup_request(text, text, text, text, text);
CREATE OR REPLACE FUNCTION public.job_active_sellers()
 RETURNS TABLE(id uuid, name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT s.id, s.name FROM public.sellers s WHERE s.status = 'active' ORDER BY s.name
$function$;
DROP FUNCTION IF EXISTS app.subscription_state(uuid);
DROP TABLE IF EXISTS public.billing_payments;
DROP TABLE IF EXISTS public.subscriptions;
DROP TABLE IF EXISTS public.billing_plans;
DROP TABLE IF EXISTS public.local_signups;
DROP FUNCTION IF EXISTS app.billing_grace();
DROP FUNCTION IF EXISTS app.trial_length();
