-- =============================================================================
-- 20261005000163_bale_sales
-- «ثبت فروش از بله»: a member of the store (owner or staff) links their own
-- Bale chat to the store's bot once, then writes a sale there in one sentence
-- («۲ شال نقد ۰۹۱۲…»); the bot answers with the draft and the member confirms.
-- The sale is the ordinary quick sale (0117), as that member, under RLS: the
-- same invoice, stock, ledger and idempotency key. Nothing is recorded without
-- the member's «ثبت».
-- - member_bale_links: per member, a /start code and the linked chat (one chat
--   per member, a chat for one member). RLS: a member reads their own row.
--   Written only by my_bale_sale_link (the member) and bale_link / bale_unlink
--   (the bot's webhook, app_public_actions).
-- - bale_sale_drafts: the draft waiting for «ثبت» (one per chat, 30 minutes).
--   RLS: a member reads and writes only their own drafts in their store.
-- - bale_member(chat): for the webhook, the active member and store behind a
--   chat (SECURITY DEFINER, app_public_actions only); the webhook then works as
--   that member (claims built on the server from this row, never from the chat).
-- - bale_link: a member's code links the member's chat ('member_linked');
--   bale_unlink («لغو») unlinks it too. Owner and customer linking unchanged.
-- - Evening reminder: messaging_settings.sale_reminder_enabled (on; the owner's
--   choice, audited). claim_sale_reminders(day) (app_worker): the linked chats
--   of a store that recorded no valid sale that day, once per member per day.
-- Down: restores bale_link / bale_unlink (0136), drops the rest (guarded: refused
--   while a member is linked, unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.member_bale_links (
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  user_id        uuid NOT NULL,
  code           text NOT NULL DEFAULT app.random_code10() CONSTRAINT member_bale_links_code_check CHECK (code ~ '^[0-9A-Za-z]{10}$'),
  chat_id        text CONSTRAINT member_bale_links_chat_id_check CHECK (chat_id ~ '^-?[0-9]{1,20}$'),
  linked_at      timestamptz,
  reminded_on    date,
  created_at     timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, user_id),
  CONSTRAINT member_bale_links_member_fk FOREIGN KEY (seller_id, user_id) REFERENCES public.seller_members (seller_id, user_id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX uq_member_bale_links_code ON public.member_bale_links (code);
CREATE UNIQUE INDEX uq_member_bale_links_chat ON public.member_bale_links (chat_id) WHERE chat_id IS NOT NULL;
CREATE INDEX idx_member_bale_links_seller_linked ON public.member_bale_links (seller_id, linked_at);
ALTER TABLE public.member_bale_links ENABLE ROW LEVEL SECURITY;
CREATE POLICY member_bale_links_own_select ON public.member_bale_links FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND user_id = (SELECT app.current_user_id()));
CREATE POLICY member_bale_links_definer_tenant ON public.member_bale_links FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.member_bale_links FROM anon, authenticated;
GRANT SELECT ON public.member_bale_links TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.member_bale_links TO app_definer;
COMMENT ON TABLE public.member_bale_links IS 'a member''s own Bale chat for recording sales by message (0163)';

CREATE TABLE public.bale_sale_drafts (
  chat_id     text PRIMARY KEY CONSTRAINT bale_sale_drafts_chat_id_check CHECK (chat_id ~ '^-?[0-9]{1,20}$'),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  user_id     uuid NOT NULL,
  message_id  text NOT NULL,
  payload     jsonb NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_bale_sale_drafts_seller_created ON public.bale_sale_drafts (seller_id, created_at);
ALTER TABLE public.bale_sale_drafts ENABLE ROW LEVEL SECURITY;
CREATE POLICY bale_sale_drafts_own ON public.bale_sale_drafts FOR ALL TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND user_id = (SELECT app.current_user_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND user_id = (SELECT app.current_user_id()));
REVOKE ALL ON public.bale_sale_drafts FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.bale_sale_drafts TO authenticated;
COMMENT ON TABLE public.bale_sale_drafts IS 'a sale written on Bale, waiting for the member''s «ثبت» (0163); 30 minutes';

ALTER TABLE public.messaging_settings ADD COLUMN sale_reminder_enabled boolean NOT NULL DEFAULT true;
GRANT UPDATE (sale_reminder_enabled) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled,owner_brief_enabled,owner_bale_chat_id,sale_reminder_enabled');

-- the member's own link: created on first ask, the same code after (owner or staff of the store in the claims)
CREATE OR REPLACE FUNCTION public.my_bale_sale_link()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_user uuid := app.current_user_id(); r public.member_bale_links%ROWTYPE;
BEGIN
  IF v_user IS NULL OR app.current_seller_role() IS NULL THEN RAISE EXCEPTION 'not a member of this store' USING ERRCODE = '42501'; END IF;
  INSERT INTO public.member_bale_links (seller_id, user_id) VALUES (v_seller, v_user) ON CONFLICT (seller_id, user_id) DO NOTHING;
  SELECT * INTO r FROM public.member_bale_links WHERE seller_id = v_seller AND user_id = v_user;
  RETURN jsonb_build_object('code', r.code, 'linked', r.chat_id IS NOT NULL, 'linked_at', r.linked_at);
END
$function$;
ALTER FUNCTION public.my_bale_sale_link() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.my_bale_sale_link() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_bale_sale_link() TO authenticated;

-- for the webhook: who is behind this chat (an active member of an active store), nothing else
CREATE OR REPLACE FUNCTION public.bale_member(p_chat_id text)
 RETURNS TABLE(seller_id uuid, user_id uuid, role text, store text)
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT l.seller_id, l.user_id, m.role, s.name
    FROM public.member_bale_links l
    JOIN public.seller_members m ON m.seller_id = l.seller_id AND m.user_id = l.user_id AND m.status = 'active'
    JOIN public.sellers s ON s.id = l.seller_id AND s.status = 'active'
   WHERE p_chat_id ~ '^-?[0-9]{1,20}$' AND l.chat_id = p_chat_id
$function$;
REVOKE ALL ON FUNCTION public.bale_member(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bale_member(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.bale_link(p_code text, p_chat_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE c record; o record; mb record;
BEGIN
  IF p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' OR p_chat_id IS NULL OR p_chat_id !~ '^-?[0-9]{1,20}$' THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  -- 0136: the owner's own code links the owner's chat (the morning brief), not a customer
  SELECT m.seller_id, s.name AS store INTO o
    FROM public.messaging_settings m JOIN public.sellers s ON s.id = m.seller_id WHERE m.owner_bale_code = p_code;
  IF FOUND THEN
    UPDATE public.messaging_settings SET owner_bale_chat_id = p_chat_id, owner_bale_linked_at = now() WHERE seller_id = o.seller_id;
    RETURN jsonb_build_object('status', 'owner_linked', 'store', o.store);
  END IF;
  -- 0163: a member's code links the member's chat for recording sales (a chat serves one member: it moves here)
  SELECT l.seller_id, l.user_id, s.name AS store INTO mb
    FROM public.member_bale_links l
    JOIN public.seller_members m ON m.seller_id = l.seller_id AND m.user_id = l.user_id AND m.status = 'active'
    JOIN public.sellers s ON s.id = l.seller_id AND s.status = 'active'
   WHERE l.code = p_code;
  IF FOUND THEN
    UPDATE public.member_bale_links SET chat_id = NULL, linked_at = NULL
     WHERE chat_id = p_chat_id AND NOT (seller_id = mb.seller_id AND user_id = mb.user_id);
    UPDATE public.member_bale_links SET chat_id = p_chat_id, linked_at = now() WHERE seller_id = mb.seller_id AND user_id = mb.user_id;
    RETURN jsonb_build_object('status', 'member_linked', 'store', mb.store);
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

CREATE OR REPLACE FUNCTION public.bale_unlink(p_chat_id text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n integer; m integer; k integer;
BEGIN
  IF p_chat_id IS NULL OR p_chat_id !~ '^-?[0-9]{1,20}$' THEN RETURN 0; END IF;
  UPDATE public.customers SET consent_bale = false, bale_chat_id = NULL, bale_linked_at = NULL WHERE bale_chat_id = p_chat_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  -- 0136: an owner who sends «لغو» stops the morning brief on Bale too
  -- (with no number to fall back on, notifications go off: there is nowhere left to send them)
  UPDATE public.messaging_settings SET owner_bale_chat_id = NULL, owner_bale_linked_at = NULL,
         owner_notify_enabled = owner_notify_enabled AND owner_notify_phone IS NOT NULL
   WHERE owner_bale_chat_id = p_chat_id;
  GET DIAGNOSTICS m = ROW_COUNT;
  -- 0163: a member's sales chat is unlinked too (and its waiting draft dropped)
  UPDATE public.member_bale_links SET chat_id = NULL, linked_at = NULL WHERE chat_id = p_chat_id;
  GET DIAGNOSTICS k = ROW_COUNT;
  DELETE FROM public.bale_sale_drafts WHERE chat_id = p_chat_id;
  RETURN n + m + k;
END
$function$;

-- the evening reminder: the linked members of the store in the claims, when it recorded no valid sale that day;
-- each member at most once a day (marked here, before sending: a failed send is not repeated the same evening)
CREATE OR REPLACE FUNCTION public.claim_sale_reminders(p_day date)
 RETURNS TABLE(chat_id text, store text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF p_day IS NULL THEN RAISE EXCEPTION 'p_day is required' USING ERRCODE = '22023'; END IF;
  IF NOT coalesce((SELECT ms.sale_reminder_enabled FROM public.messaging_settings ms WHERE ms.seller_id = v_seller), true) THEN RETURN; END IF;
  IF EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller
               AND i.purchased_at >= app.day_start(p_day) AND i.purchased_at < app.day_start(p_day + 1)) THEN RETURN; END IF;
  RETURN QUERY
    UPDATE public.member_bale_links l SET reminded_on = p_day
      FROM public.seller_members m, public.sellers s
     WHERE l.seller_id = v_seller AND l.chat_id IS NOT NULL AND l.reminded_on IS DISTINCT FROM p_day
       AND m.seller_id = l.seller_id AND m.user_id = l.user_id AND m.status = 'active'
       AND s.id = l.seller_id AND s.status = 'active'
    RETURNING l.chat_id, s.name;
END
$function$;
ALTER FUNCTION public.claim_sale_reminders(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_sale_reminders(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_sale_reminders(date) TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.member_bale_links WHERE chat_id IS NOT NULL) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'members have linked their Bale chats for sales; revert with --allow-data-loss to drop the links';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.bale_unlink(p_chat_id text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n integer; m integer;
BEGIN
  IF p_chat_id IS NULL OR p_chat_id !~ '^-?[0-9]{1,20}$' THEN RETURN 0; END IF;
  UPDATE public.customers SET consent_bale = false, bale_chat_id = NULL, bale_linked_at = NULL WHERE bale_chat_id = p_chat_id;
  GET DIAGNOSTICS n = ROW_COUNT;
  -- 0136: an owner who sends «لغو» stops the morning brief on Bale too
  -- (with no number to fall back on, notifications go off: there is nowhere left to send them)
  UPDATE public.messaging_settings SET owner_bale_chat_id = NULL, owner_bale_linked_at = NULL,
         owner_notify_enabled = owner_notify_enabled AND owner_notify_phone IS NOT NULL
   WHERE owner_bale_chat_id = p_chat_id;
  GET DIAGNOSTICS m = ROW_COUNT;
  RETURN n + m;
END
$function$;

CREATE OR REPLACE FUNCTION public.bale_link(p_code text, p_chat_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE c record; o record;
BEGIN
  IF p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' OR p_chat_id IS NULL OR p_chat_id !~ '^-?[0-9]{1,20}$' THEN
    RETURN jsonb_build_object('status', 'invalid');
  END IF;
  -- 0136: the owner's own code links the owner's chat (the morning brief), not a customer
  SELECT m.seller_id, s.name AS store INTO o
    FROM public.messaging_settings m JOIN public.sellers s ON s.id = m.seller_id WHERE m.owner_bale_code = p_code;
  IF FOUND THEN
    UPDATE public.messaging_settings SET owner_bale_chat_id = p_chat_id, owner_bale_linked_at = now() WHERE seller_id = o.seller_id;
    RETURN jsonb_build_object('status', 'owner_linked', 'store', o.store);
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

DROP FUNCTION IF EXISTS public.claim_sale_reminders(date);
DROP FUNCTION IF EXISTS public.bale_member(text);
DROP FUNCTION IF EXISTS public.my_bale_sale_link();
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled,owner_brief_enabled,owner_bale_chat_id');
REVOKE UPDATE (sale_reminder_enabled) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS sale_reminder_enabled;
DROP TABLE IF EXISTS public.bale_sale_drafts;
DROP TABLE IF EXISTS public.member_bale_links;
