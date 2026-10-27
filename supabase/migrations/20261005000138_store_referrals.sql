-- =============================================================================
-- 20261005000138_store_referrals
-- Stores bring stores: «ساخته‌شده با …» on every public page, and a store's own
-- invitation link; when a store that came that way pays for the first time,
-- both stores get one free month.
-- - sellers.ref_code: the store's own invitation code (/join?k=s&c=<code>).
-- - store_referrals (seller_id = the referrer; referred_seller_id unique): one
--   per new store. public.record_store_referral(kind, code) is called by the new
--   store's owner right after signup: kind s = a store's code, g / i / p / m / f =
--   the code of the public page (gift, receipt, pre-order, customer page,
--   feedback) the visitor came from. Refused when the store is older than 2 days,
--   already referred or already paid, refers itself, or shares an owner.
-- - app.reward_store_referral(): AFTER UPDATE of billing_payments to 'paid'; on
--   the referred store's first payment both subscriptions get one month on top of
--   what they already have (trial or paid), once (rewarded_at), audited on both
--   stores. billing_confirm then adds the paid months on top of that.
-- - public.store_referral_status(): the referrer's code and counts (no names of
--   other stores).
-- Down: refused while referrals exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.sellers ADD COLUMN ref_code text NOT NULL DEFAULT app.random_code10();
CREATE UNIQUE INDEX uq_sellers_ref_code ON public.sellers (ref_code);

CREATE TABLE public.store_referrals (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id          uuid NOT NULL REFERENCES public.sellers (id),
  referred_seller_id uuid NOT NULL REFERENCES public.sellers (id),
  source             text NOT NULL CONSTRAINT store_referrals_source_check CHECK (source IN ('s', 'g', 'i', 'p', 'm', 'f')),
  created_at         timestamptz NOT NULL DEFAULT now(),
  rewarded_at        timestamptz,
  CONSTRAINT store_referrals_one_per_store UNIQUE (referred_seller_id),
  CONSTRAINT store_referrals_not_self CHECK (seller_id <> referred_seller_id)
);
COMMENT ON TABLE public.store_referrals IS 'which store brought which store (0138); seller_id is the referrer';
CREATE INDEX idx_store_referrals_seller ON public.store_referrals (seller_id, created_at);
ALTER TABLE public.store_referrals ENABLE ROW LEVEL SECURITY;
CREATE POLICY store_referrals_tenant_select ON public.store_referrals FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.store_referrals FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.store_referrals TO authenticated;

CREATE OR REPLACE FUNCTION public.record_store_referral(p_kind text, p_code text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_user uuid := app.current_user_id(); v_ref uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RETURN 'not_owner'; END IF;
  IF p_kind NOT IN ('s', 'g', 'i', 'p', 'm', 'f') OR p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' THEN RETURN 'invalid'; END IF;
  IF (SELECT created_at FROM public.sellers WHERE id = v_seller) < now() - interval '2 days' THEN RETURN 'too_late'; END IF;
  IF EXISTS (SELECT 1 FROM public.store_referrals WHERE referred_seller_id = v_seller) THEN RETURN 'already'; END IF;
  IF EXISTS (SELECT 1 FROM public.billing_payments WHERE seller_id = v_seller AND status = 'paid') THEN RETURN 'too_late'; END IF;
  v_ref := CASE p_kind
    WHEN 's' THEN (SELECT id FROM public.sellers WHERE ref_code = p_code)
    WHEN 'g' THEN (SELECT seller_id FROM public.gift_links WHERE code = p_code)
    WHEN 'i' THEN (SELECT seller_id FROM public.receipt_requests WHERE code = p_code)
    WHEN 'p' THEN (SELECT seller_id FROM public.preorders WHERE code = p_code)
    WHEN 'm' THEN (SELECT seller_id FROM public.customers WHERE page_code = p_code)
    WHEN 'f' THEN (SELECT seller_id FROM public.feedback_requests WHERE code = p_code) END;
  IF v_ref IS NULL THEN RETURN 'unknown'; END IF;
  IF v_ref = v_seller THEN RETURN 'self'; END IF;
  -- the same person on both sides (an owner opening a second store) is not a referral
  IF EXISTS (SELECT 1 FROM public.seller_members a JOIN public.seller_members b ON b.user_id = a.user_id
              WHERE a.seller_id = v_ref AND b.seller_id = v_seller AND a.role = 'owner') OR
     EXISTS (SELECT 1 FROM public.seller_members m WHERE m.seller_id = v_ref AND m.user_id = v_user) THEN
    RETURN 'self';
  END IF;
  INSERT INTO public.store_referrals (seller_id, referred_seller_id, source) VALUES (v_ref, v_seller, p_kind)
  ON CONFLICT (referred_seller_id) DO NOTHING;
  PERFORM app.audit_append(v_seller, 'store.referred', 'seller', v_seller, NULL, jsonb_build_object('source', p_kind));
  RETURN 'recorded';
END
$function$;
REVOKE ALL ON FUNCTION public.record_store_referral(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_store_referral(text, text) TO authenticated;

CREATE OR REPLACE FUNCTION app.reward_store_referral()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE r public.store_referrals%ROWTYPE; s uuid;
BEGIN
  SELECT * INTO r FROM public.store_referrals WHERE referred_seller_id = NEW.seller_id AND rewarded_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  -- the first payment only
  IF EXISTS (SELECT 1 FROM public.billing_payments WHERE seller_id = NEW.seller_id AND status = 'paid' AND id <> NEW.id) THEN RETURN NULL; END IF;
  FOREACH s IN ARRAY ARRAY[r.seller_id, r.referred_seller_id] LOOP
    INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until)
    VALUES (s, NEW.plan_key, now(), now() + interval '1 month')
    ON CONFLICT (seller_id) DO UPDATE SET updated_at = now(),
      paid_until = greatest(now(), public.subscriptions.trial_ends_at, coalesce(public.subscriptions.paid_until, now())) + interval '1 month';
    PERFORM app.audit_append(s, 'billing.referral_month', 'store_referral', r.id, NULL,
      jsonb_build_object('role', CASE WHEN s = r.seller_id THEN 'referrer' ELSE 'referred' END, 'months', 1));
  END LOOP;
  UPDATE public.store_referrals SET rewarded_at = now() WHERE id = r.id;
  RETURN NULL;
END
$function$;
REVOKE ALL ON FUNCTION app.reward_store_referral() FROM PUBLIC;
CREATE TRIGGER billing_payments_store_referral AFTER UPDATE OF status ON public.billing_payments
  FOR EACH ROW WHEN (NEW.status = 'paid' AND OLD.status IS DISTINCT FROM 'paid') EXECUTE FUNCTION app.reward_store_referral();

CREATE OR REPLACE FUNCTION public.store_referral_status()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('ref_code', s.ref_code,
    'joined', (SELECT count(*) FROM public.store_referrals r WHERE r.seller_id = s.id),
    'rewarded', (SELECT count(*) FROM public.store_referrals r WHERE r.seller_id = s.id AND r.rewarded_at IS NOT NULL))
  FROM public.sellers s WHERE s.id = app.require_seller() AND app.current_seller_role() = 'owner'
$function$;
REVOKE ALL ON FUNCTION public.store_referral_status() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.store_referral_status() TO authenticated;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.store_referrals) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'store referrals exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.store_referral_status();
DROP TRIGGER IF EXISTS billing_payments_store_referral ON public.billing_payments;
DROP FUNCTION IF EXISTS app.reward_store_referral();
DROP FUNCTION IF EXISTS public.record_store_referral(text, text);
DROP TABLE IF EXISTS public.store_referrals;
DROP INDEX IF EXISTS public.uq_sellers_ref_code;
ALTER TABLE public.sellers DROP COLUMN IF EXISTS ref_code;
