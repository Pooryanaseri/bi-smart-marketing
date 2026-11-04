-- =============================================================================
-- 20261005000101_bale_channel
-- An SMS costs money for every part and an advertising line is blocked for
-- many numbers. Bale (a domestic messenger with an official bot API) costs
-- nothing per message and has no length limit, but a bot may message only
-- people who started it.
-- - customers.bale_link_code: a per-customer code for the invite link
--   https://ble.ir/<bot>?start=<code>. A customer who opens it and presses
--   start links their Bale chat to this store and gives consent for Bale
--   (consent_bale, bale_linked_at; audited). Sending «لغو» or /stop to the bot
--   withdraws it at once (for every store the chat was linked to).
-- - messaging_settings.bale_preferred (off by default; owner; audited): a
--   campaign message to a customer linked on Bale goes there instead of SMS,
--   falling back to SMS when Bale fails. Same campaign, same text and opt-out
--   link, so measurement does not change. Only customers who already receive
--   the campaign (SMS consent) are reached; Bale is a cheaper route, not a
--   way around consent.
-- - public.bale_link / bale_unlink: the bot webhook (app_public_actions, no
--   seller claim; by the code, or by the chat for an opt-out).
-- - public.message_bale_targets(log_ids): the worker's chat ids (its store).
-- - Nobody using the app can set or change a link (guard trigger); an erased
--   customer's Bale link is removed with the rest.
-- - The platform's kill switch BALE_ENABLED and the bot token are env only.
-- Down: the columns and functions are dropped (links are lost; messages go by
-- SMS as before).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.customers
  ADD COLUMN bale_link_code text NOT NULL DEFAULT app.random_code10(),
  ADD COLUMN bale_chat_id text CONSTRAINT customers_bale_chat_id_check CHECK (bale_chat_id ~ '^-?[0-9]{1,20}$'),
  ADD COLUMN bale_linked_at timestamptz,
  ADD COLUMN consent_bale boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT customers_bale_consent_needs_chat CHECK (NOT consent_bale OR bale_chat_id IS NOT NULL);
CREATE UNIQUE INDEX uq_customers_bale_link_code ON public.customers (bale_link_code);
CREATE UNIQUE INDEX uq_customers_seller_bale_chat ON public.customers (seller_id, bale_chat_id) WHERE bale_chat_id IS NOT NULL;
CREATE INDEX idx_customers_bale_chat ON public.customers (bale_chat_id) WHERE bale_chat_id IS NOT NULL;
COMMENT ON COLUMN public.customers.consent_bale IS 'the customer started the store''s Bale link (0101): Bale messages allowed';
GRANT UPDATE (bale_chat_id, bale_linked_at, consent_bale) ON public.customers TO app_definer;
CREATE TRIGGER customers_audit_bale AFTER UPDATE OF consent_bale ON public.customers
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('customer', 'seller_id', 'consent_bale,bale_linked_at');

-- the Bale link comes only from the customer's own start in the bot (bale_link) and leaves with «لغو» or erasure: a
-- user of the app can never set it; erasure removes it (fires before the erasure guard)
CREATE OR REPLACE FUNCTION app.guard_bale_link()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon')
     AND (CASE WHEN TG_OP = 'INSERT' THEN NEW.consent_bale OR NEW.bale_chat_id IS NOT NULL
               ELSE NEW.consent_bale IS DISTINCT FROM OLD.consent_bale OR NEW.bale_chat_id IS DISTINCT FROM OLD.bale_chat_id
                    OR NEW.bale_link_code IS DISTINCT FROM OLD.bale_link_code END) THEN
    RAISE EXCEPTION 'the Bale link is set only by the customer in the bot' USING ERRCODE = '42501';
  END IF;
  IF NEW.erased_at IS NOT NULL THEN
    NEW.bale_chat_id := NULL; NEW.bale_linked_at := NULL; NEW.consent_bale := false;
  END IF;
  RETURN NEW;
END
$function$;
CREATE TRIGGER customers_bale_guard BEFORE INSERT OR UPDATE ON public.customers
  FOR EACH ROW EXECUTE FUNCTION app.guard_bale_link();

ALTER TABLE public.messaging_settings ADD COLUMN bale_preferred boolean NOT NULL DEFAULT false;
GRANT UPDATE (bale_preferred) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred');

-- the bot webhook: /start <code> links the chat (system path: no seller claim; the code finds one customer)
CREATE OR REPLACE FUNCTION public.bale_link(p_code text, p_chat_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE c record;
BEGIN
  IF p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' OR p_chat_id IS NULL OR p_chat_id !~ '^-?[0-9]{1,20}$' THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  SELECT cu.id, cu.seller_id, s.name AS store INTO c
    FROM public.customers cu JOIN public.sellers s ON s.id = cu.seller_id
   WHERE cu.bale_link_code = p_code AND cu.erased_at IS NULL;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'unknown'); END IF;
  -- one chat per customer of a store: a chat linked to another customer of the same store moves here
  UPDATE public.customers SET bale_chat_id = NULL, bale_linked_at = NULL, consent_bale = false
   WHERE seller_id = c.seller_id AND bale_chat_id = p_chat_id AND id <> c.id;
  UPDATE public.customers SET bale_chat_id = p_chat_id, bale_linked_at = now(), consent_bale = true
   WHERE seller_id = c.seller_id AND id = c.id;
  RETURN jsonb_build_object('status', 'linked', 'store', c.store);
END
$function$;
REVOKE ALL ON FUNCTION public.bale_link(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bale_link(text, text) TO app_public_actions;

-- «لغو» or /stop: consent withdrawn everywhere the chat is linked
CREATE OR REPLACE FUNCTION public.bale_unlink(p_chat_id text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n integer;
BEGIN
  IF p_chat_id IS NULL OR p_chat_id !~ '^-?[0-9]{1,20}$' THEN RETURN 0; END IF;
  UPDATE public.customers SET consent_bale = false, bale_chat_id = NULL, bale_linked_at = NULL WHERE bale_chat_id = p_chat_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$function$;
REVOKE ALL ON FUNCTION public.bale_unlink(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bale_unlink(text) TO app_public_actions;

-- the worker: which of the messages it claimed can go by Bale (its own store, by RLS and the claim)
CREATE OR REPLACE FUNCTION public.message_bale_targets(p_log_ids uuid[])
 RETURNS TABLE (log_id uuid, chat_id text)
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT g.id, cu.bale_chat_id
  FROM public.campaign_logs g
  JOIN public.customers cu ON cu.seller_id = g.seller_id AND cu.id = g.customer_id
  JOIN public.messaging_settings m ON m.seller_id = g.seller_id
  WHERE g.id = ANY (p_log_ids) AND g.seller_id = app.require_seller()
    AND m.bale_preferred AND cu.consent_bale AND cu.bale_chat_id IS NOT NULL AND cu.erased_at IS NULL AND NOT cu.archived_for_marketing
$function$;
ALTER FUNCTION public.message_bale_targets(uuid[]) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.message_bale_targets(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.message_bale_targets(uuid[]) TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.message_bale_targets(uuid[]);
DROP FUNCTION IF EXISTS public.bale_unlink(text);
DROP FUNCTION IF EXISTS public.bale_link(text, text);
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days');
REVOKE UPDATE (bale_preferred) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS bale_preferred;
DROP TRIGGER IF EXISTS customers_bale_guard ON public.customers;
DROP FUNCTION IF EXISTS app.guard_bale_link();
DROP TRIGGER IF EXISTS customers_audit_bale ON public.customers;
REVOKE UPDATE (bale_chat_id, bale_linked_at, consent_bale) ON public.customers FROM app_definer;
DROP INDEX IF EXISTS public.idx_customers_bale_chat;
DROP INDEX IF EXISTS public.uq_customers_seller_bale_chat;
DROP INDEX IF EXISTS public.uq_customers_bale_link_code;
ALTER TABLE public.customers DROP CONSTRAINT IF EXISTS customers_bale_consent_needs_chat,
  DROP COLUMN IF EXISTS consent_bale, DROP COLUMN IF EXISTS bale_linked_at, DROP COLUMN IF EXISTS bale_chat_id, DROP COLUMN IF EXISTS bale_link_code;
