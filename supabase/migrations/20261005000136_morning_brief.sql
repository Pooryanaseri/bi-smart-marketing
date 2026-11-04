-- =============================================================================
-- 20261005000136_morning_brief
-- «خلاصه صبح در بله»: the owner gets, every morning, yesterday's sales and net
-- profit, today's calls and the decisions waiting; on Bale when linked, else SMS.
-- - messaging_settings.owner_brief_enabled (off by default; the owner's choice,
--   audited); owner_bale_code (the owner's own /start code for the store's bot),
--   owner_bale_chat_id / owner_bale_linked_at (set by the bot).
-- - bale_link: the owner's code links the owner's chat; bale_unlink («لغو») also
--   unlinks it. Customers' linking is unchanged.
-- - claim_owner_digest: also returns the owner's Bale chat; with the brief on,
--   a digest goes out every day (valid invoices only, GR-08) even with nothing
--   to decide; the brief sits in summary.brief. Same once-a-day idempotency.
-- - the rule «notifications need a number» also accepts a linked Bale chat.
-- Down: restores the three functions and the rule (a Bale-only owner's
--   notifications are switched off) and drops the columns.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.messaging_settings
  ADD COLUMN owner_brief_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN owner_bale_code text NOT NULL DEFAULT app.random_code10(),
  ADD COLUMN owner_bale_chat_id text CONSTRAINT messaging_settings_owner_bale_chat_id_check CHECK (owner_bale_chat_id ~ '^-?[0-9]{1,20}$'),
  ADD COLUMN owner_bale_linked_at timestamptz;
CREATE UNIQUE INDEX uq_messaging_settings_owner_bale_code ON public.messaging_settings (owner_bale_code);
-- notifications need somewhere to go: the owner's number or the owner's Bale chat
ALTER TABLE public.messaging_settings DROP CONSTRAINT messaging_settings_owner_notify_needs_phone,
  ADD CONSTRAINT messaging_settings_owner_notify_needs_phone CHECK (NOT owner_notify_enabled OR owner_notify_phone IS NOT NULL OR owner_bale_chat_id IS NOT NULL);
GRANT UPDATE (owner_brief_enabled) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled,owner_brief_enabled,owner_bale_chat_id');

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

-- the digest counts today's calls (0131)
GRANT EXECUTE ON FUNCTION public.call_list(date, integer) TO app_definer;
DROP FUNCTION public.claim_owner_digest(date);
CREATE FUNCTION public.claim_owner_digest(p_day date)
 RETURNS TABLE(notification_id uuid, phone text, summary jsonb, idempotency_key text, bale_chat_id text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  -- 0069: + what the books need from the owner (cheques falling due, bookings that failed)
  v_sum    jsonb := public.pending_decisions_summary() || app.acc_digest_items(app.require_seller(), p_day);
  v_total  integer;
  v_brief  jsonb;
  v_key    text := 'owner-digest:' || p_day;
  v_id     uuid;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- 0136: SMS to the owner's number, or Bale to the owner's linked chat
  IF NOT FOUND OR NOT s.owner_notify_enabled OR (s.owner_notify_phone IS NULL AND s.owner_bale_chat_id IS NULL) THEN RETURN; END IF;
  SELECT sum(value::integer) INTO v_total FROM jsonb_each_text(v_sum);
  -- 0136: the morning brief (yesterday's valid sales and profit, today's calls) is sent every day when the owner asked for it
  IF s.owner_brief_enabled THEN
    SELECT jsonb_build_object('orders', count(*), 'revenue', coalesce(sum(i.total_amount), 0), 'net_profit', coalesce(sum(i.net_profit), 0),
                              'calls', (SELECT count(*) FROM public.call_list(p_day, 5)))
      INTO v_brief FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(p_day - 1) AND i.purchased_at < app.day_start(p_day);
  END IF;
  IF coalesce(v_total, 0) = 0 AND v_brief IS NULL THEN RETURN; END IF;
  v_sum := v_sum || CASE WHEN v_brief IS NOT NULL THEN jsonb_build_object('brief', v_brief) ELSE '{}'::jsonb END;
  INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
  VALUES (v_seller, p_day, 'daily_digest', v_sum, '', 'sending', v_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- already claimed today: sent = never twice; failed, or stuck after a crash for 30 minutes = try again,
    -- at most 3 attempts a day, with the same idempotency key (a panel that got it does not send it twice) (0059)
    UPDATE public.owner_notifications n
       SET status = 'sending', attempts = n.attempts + 1, claimed_at = now(), summary = v_sum, error = NULL
     WHERE n.seller_id = v_seller AND n.idempotency_key = v_key AND n.attempts < 3
       AND (n.status = 'failed' OR (n.status = 'sending' AND n.claimed_at < now() - interval '30 minutes'))
    RETURNING n.id INTO v_id;
    IF v_id IS NULL THEN RETURN; END IF;
  END IF;
  RETURN QUERY SELECT v_id, s.owner_notify_phone, v_sum, v_key, s.owner_bale_chat_id;
END
$function$;
ALTER FUNCTION public.claim_owner_digest(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_owner_digest(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_owner_digest(date) TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

-- app_definer owns functions in schema public again: CREATE while ownership moves, revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;   -- ownership moves back to app_definer (see Up)
DROP FUNCTION public.claim_owner_digest(date);
REVOKE EXECUTE ON FUNCTION public.call_list(date, integer) FROM app_definer;
CREATE FUNCTION public.claim_owner_digest(p_day date)
 RETURNS TABLE(notification_id uuid, phone text, summary jsonb, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  -- 0069: + what the books need from the owner (cheques falling due, bookings that failed)
  v_sum    jsonb := public.pending_decisions_summary() || app.acc_digest_items(app.require_seller(), p_day);
  v_total  integer;
  v_key    text := 'owner-digest:' || p_day;
  v_id     uuid;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.owner_notify_enabled OR s.owner_notify_phone IS NULL THEN RETURN; END IF;
  SELECT sum(value::integer) INTO v_total FROM jsonb_each_text(v_sum);
  IF coalesce(v_total, 0) = 0 THEN RETURN; END IF;
  INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
  VALUES (v_seller, p_day, 'daily_digest', v_sum, '', 'sending', v_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- already claimed today: sent = never twice; failed, or stuck after a crash for 30 minutes = try again,
    -- at most 3 attempts a day, with the same idempotency key (a panel that got it does not send it twice) (0059)
    UPDATE public.owner_notifications n
       SET status = 'sending', attempts = n.attempts + 1, claimed_at = now(), summary = v_sum, error = NULL
     WHERE n.seller_id = v_seller AND n.idempotency_key = v_key AND n.attempts < 3
       AND (n.status = 'failed' OR (n.status = 'sending' AND n.claimed_at < now() - interval '30 minutes'))
    RETURNING n.id INTO v_id;
    IF v_id IS NULL THEN RETURN; END IF;
  END IF;
  RETURN QUERY SELECT v_id, s.owner_notify_phone, v_sum, v_key;
END
$function$;
ALTER FUNCTION public.claim_owner_digest(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_owner_digest(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.claim_owner_digest(date) TO app_worker;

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

DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled');

REVOKE UPDATE (owner_brief_enabled) ON public.messaging_settings FROM authenticated;
-- a Bale-only owner goes back to no notifications (the old rule needs a number)
UPDATE public.messaging_settings SET owner_notify_enabled = false WHERE owner_notify_enabled AND owner_notify_phone IS NULL;
ALTER TABLE public.messaging_settings DROP CONSTRAINT messaging_settings_owner_notify_needs_phone,
  ADD CONSTRAINT messaging_settings_owner_notify_needs_phone CHECK (((NOT owner_notify_enabled) OR (owner_notify_phone IS NOT NULL)));
DROP INDEX IF EXISTS public.uq_messaging_settings_owner_bale_code;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS owner_bale_linked_at, DROP COLUMN IF EXISTS owner_bale_chat_id,
  DROP COLUMN IF EXISTS owner_bale_code, DROP COLUMN IF EXISTS owner_brief_enabled;

REVOKE CREATE ON SCHEMA public FROM app_definer;
