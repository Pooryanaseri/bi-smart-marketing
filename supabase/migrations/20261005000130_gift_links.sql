-- =============================================================================
-- 20261005000130_gift_links
-- Customers who bring customers: a digital receipt with a gift for a friend, and
-- trackable story gift links.
-- - gift_links: one public 10-character code per link. 'friend': a customer's
--   own link (from the digital receipt; the friend's gift is the referral
--   program's referee reward and the existing referral rules apply, fraud
--   scoring included). 'story': the owner's link for a story or a post, with its
--   own gift amount and validity; created only when the profit gate allows it.
-- - app.gift_gate(seller, amount): GR-06. A first-purchase gift is allowed only
--   while it is smaller than the net profit of an average first order (365 days,
--   at least 10 of them; else of an average order, at least 10; else no gift).
--   The figures are returned as evidence (GR-09).
-- - /g/<code>: the visitor proves their mobile with a 6-digit SMS code
--   (gift_codes: HMAC only, 10 minutes, 5 tries; at most 3 codes an hour per
--   number, 10 per address, 500 a day per link), ticks consent only if they want
--   (never pre-checked), and claim_gift creates the customer (or uses one who
--   has not bought yet), records the claim (one gift per person per store) and
--   credits the gift to the wallet. Someone who already bought gets no gift.
-- - Digital receipt: messaging_settings.receipt_enabled (off by default). The
--   outbox queues one receipt per valid completed invoice of a consenting
--   customer (queue_receipts, idempotency_key receipt:<invoice>) and sends it
--   under the kill switch, quiet hours and daily cap (claim_receipt_batch /
--   report_receipt_send). The friend gift is decided at queue time (the
--   referrer must be eligible under the referral program and the gate must
--   allow it); the page /i/<code> shows the invoice and, when allowed, the share
--   buttons. Opening the page records nothing; opt-out is one button.
-- - gift_report(days): per link, who claimed, who bought, revenue and net profit
--   (after the gift used, 0026), with the gift spent.
-- - app.register_referral_for: register_referral's body for a given seller (the
--   public function is unchanged in behaviour).
-- Down: refused while claims exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.messaging_settings ADD COLUMN receipt_enabled boolean NOT NULL DEFAULT false;
GRANT UPDATE (receipt_enabled) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled');

CREATE TABLE public.gift_links (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id           uuid NOT NULL REFERENCES public.sellers (id),
  code                text NOT NULL DEFAULT app.random_code10(),
  kind                text NOT NULL CONSTRAINT gift_links_kind_check CHECK (kind IN ('friend', 'story')),
  customer_id         uuid,
  title               text CONSTRAINT gift_links_title_check CHECK (char_length(btrim(title)) BETWEEN 2 AND 80),
  channel             text NOT NULL DEFAULT 'instagram' CONSTRAINT gift_links_channel_check CHECK (channel IN ('instagram', 'telegram', 'referral', 'other')),
  gift_amount         numeric(14, 2) CONSTRAINT gift_links_gift_amount_check CHECK (gift_amount > 0),
  gift_days           smallint CONSTRAINT gift_links_gift_days_check CHECK (gift_days BETWEEN 1 AND 90),
  active              boolean NOT NULL DEFAULT true,
  gate                jsonb,
  eligible_checked_at timestamptz,
  created_by          uuid,
  created_at          timestamptz NOT NULL DEFAULT now(),
  idempotency_key     text NOT NULL,
  CONSTRAINT gift_links_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT gift_links_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT gift_links_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT gift_links_friend_has_customer CHECK ((kind = 'friend') = (customer_id IS NOT NULL)),
  CONSTRAINT gift_links_story_complete CHECK (kind = 'friend' OR (title IS NOT NULL AND gift_amount IS NOT NULL AND gift_days IS NOT NULL))
);
COMMENT ON TABLE public.gift_links IS 'public gift links (0130): a customer''s link for friends, or the owner''s link for a story';
CREATE UNIQUE INDEX uq_gift_links_code ON public.gift_links (code);
CREATE INDEX idx_gift_links_seller_created ON public.gift_links (seller_id, created_at);

CREATE TABLE public.gift_claims (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  link_id         uuid NOT NULL,
  customer_id     uuid NOT NULL,
  status          text NOT NULL CONSTRAINT gift_claims_status_check CHECK (status IN ('gifted', 'review', 'rejected')),
  gift_amount     numeric(14, 2) CONSTRAINT gift_claims_gift_amount_check CHECK (gift_amount > 0),
  referral_id     uuid,
  new_customer    boolean NOT NULL,
  consent         boolean NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now(),
  idempotency_key text NOT NULL,
  CONSTRAINT gift_claims_link_fk FOREIGN KEY (seller_id, link_id) REFERENCES public.gift_links (seller_id, id),
  CONSTRAINT gift_claims_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT gift_claims_one_per_customer UNIQUE (seller_id, customer_id),
  CONSTRAINT gift_claims_idempotency UNIQUE (seller_id, idempotency_key)
);
COMMENT ON TABLE public.gift_claims IS 'who claimed a gift link (0130): one per person per store';
CREATE INDEX idx_gift_claims_seller_link ON public.gift_claims (seller_id, link_id, created_at);
CREATE INDEX idx_gift_claims_seller_created ON public.gift_claims (seller_id, created_at);

CREATE TABLE public.gift_codes (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  link_id     uuid NOT NULL,
  phone_key   text NOT NULL CONSTRAINT gift_codes_phone_key_check CHECK (phone_key ~ '^[0-9a-f]{64}$'),
  code_hmac   text NOT NULL CONSTRAINT gift_codes_code_hmac_check CHECK (code_hmac ~ '^[0-9a-f]{64}$'),
  ip_hash     text CONSTRAINT gift_codes_ip_hash_check CHECK (ip_hash ~ '^[0-9a-f]{64}$'),
  attempts    smallint NOT NULL DEFAULT 0,
  expires_at  timestamptz NOT NULL,
  consumed_at timestamptz,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT gift_codes_link_fk FOREIGN KEY (seller_id, link_id) REFERENCES public.gift_links (seller_id, id) ON DELETE CASCADE
);
COMMENT ON TABLE public.gift_codes IS 'one-time SMS codes for a gift claim (0130); only the HMAC is stored, kept 2 days';
CREATE INDEX idx_gift_codes_phone ON public.gift_codes (phone_key, created_at);
CREATE INDEX idx_gift_codes_ip ON public.gift_codes (ip_hash, created_at) WHERE ip_hash IS NOT NULL;
CREATE INDEX idx_gift_codes_seller_link ON public.gift_codes (seller_id, link_id, created_at);

CREATE TABLE public.receipt_requests (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id           uuid NOT NULL REFERENCES public.sellers (id),
  customer_id         uuid NOT NULL,
  invoice_id          uuid NOT NULL,
  code                text NOT NULL DEFAULT app.random_code10(),
  gift_link_id        uuid,
  gift_amount         numeric(14, 2),
  gift_days           smallint,
  status              text NOT NULL DEFAULT 'queued'
    CONSTRAINT receipt_requests_status_check CHECK (status IN ('queued', 'sending', 'sent', 'failed', 'skipped')),
  skip_reason         text,
  queued_at           timestamptz NOT NULL DEFAULT now(),
  next_attempt_at     timestamptz,
  attempts            smallint NOT NULL DEFAULT 0,
  sent_at             timestamptz,
  provider            text,
  provider_message_id text,
  last_error          text,
  idempotency_key     text NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT receipt_requests_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT receipt_requests_invoice_fk FOREIGN KEY (seller_id, invoice_id) REFERENCES public.invoices (seller_id, id),
  CONSTRAINT receipt_requests_link_fk FOREIGN KEY (seller_id, gift_link_id) REFERENCES public.gift_links (seller_id, id),
  CONSTRAINT receipt_requests_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT receipt_requests_gift CHECK ((gift_link_id IS NULL) = (gift_amount IS NULL) AND (gift_amount IS NULL) = (gift_days IS NULL))
);
COMMENT ON TABLE public.receipt_requests IS 'digital receipt SMS (0130): one per valid completed invoice of a consenting customer';
CREATE UNIQUE INDEX uq_receipt_requests_code ON public.receipt_requests (code);
CREATE INDEX idx_receipt_requests_seller_due ON public.receipt_requests (seller_id, status, next_attempt_at);
CREATE INDEX idx_receipt_requests_seller_created ON public.receipt_requests (seller_id, created_at);

DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['gift_links', 'gift_claims', 'gift_codes', 'receipt_requests'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()))', t || '_tenant_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR ALL TO app_definer USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()))', t || '_definer_tenant', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM PUBLIC, anon, authenticated', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id()', t || '_enforce_seller_id', t);
  END LOOP;
END $$;
-- the owner sees links, claims and receipts; nobody reads the codes' table but the definer functions
GRANT SELECT ON public.gift_links, public.gift_claims, public.receipt_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.gift_links, public.gift_claims, public.receipt_requests TO app_definer;

-- GR-06: a first-purchase gift only below the net profit of an average first order (evidence returned)
CREATE OR REPLACE FUNCTION app.gift_gate(p_seller uuid, p_amount numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE f record; o record; v_basis text; v_n integer; v_avg numeric;
BEGIN
  SELECT count(*) AS n, avg(x.net_profit) AS a INTO f FROM (
    SELECT DISTINCT ON (i.customer_id) i.purchased_at, i.net_profit FROM public.v_valid_invoices i
     WHERE i.seller_id = p_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
     ORDER BY i.customer_id, i.purchased_at) x
   WHERE x.purchased_at >= now() - interval '365 days';
  SELECT count(*) AS n, avg(i.net_profit) AS a INTO o FROM public.v_valid_invoices i
   WHERE i.seller_id = p_seller AND i.status = 'completed' AND i.purchased_at >= now() - interval '365 days';
  IF f.n >= 10 THEN v_basis := 'first_orders'; v_n := f.n; v_avg := round(f.a);
  ELSIF o.n >= 10 THEN v_basis := 'all_orders'; v_n := o.n; v_avg := round(o.a);
  ELSE v_basis := 'none'; v_n := greatest(f.n, o.n); v_avg := NULL; END IF;
  RETURN jsonb_build_object('ok', v_avg IS NOT NULL AND p_amount > 0 AND p_amount < v_avg, 'amount', p_amount,
    'avg_profit', v_avg, 'orders', v_n, 'basis', v_basis,
    'reason', CASE WHEN v_avg IS NULL THEN 'not_enough_data' WHEN p_amount >= v_avg THEN 'gift_above_profit' END);
END
$function$;
REVOKE ALL ON FUNCTION app.gift_gate(uuid, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.gift_gate(uuid, numeric) TO authenticated, app_definer;

-- register_referral for a given seller; p_referrer_eligible: NULL = check now (needs the seller's claim), else as given
CREATE OR REPLACE FUNCTION app.register_referral_for(p_seller uuid, p_referee_id uuid, p_code text, p_idempotency_key text, p_referrer_eligible boolean DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := p_seller;
  pg        public.referral_programs%ROWTYPE;
  ref       public.customers%ROWTYPE;
  ree       public.customers%ROWTYPE;
  prev      public.referral_logs%ROWTYPE;
  v_score   integer := 0;
  v_reasons jsonb := '[]'::jsonb;
  v_status  text;
  v_id      uuid;
  v_today   date := (now() AT TIME ZONE app.business_tz())::date;
BEGIN
  pg := app.referral_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the referral program is disabled' USING ERRCODE = '55000'; END IF;
  SELECT * INTO prev FROM public.referral_logs WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF prev.referee_id <> p_referee_id OR prev.referral_code <> upper(btrim(p_code)) THEN
      RAISE EXCEPTION 'idempotency key % was already used for a different referral', p_idempotency_key USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('referral_id', prev.id, 'status', prev.status, 'duplicate', true);
  END IF;
  SELECT * INTO ref FROM public.customers WHERE seller_id = v_seller AND referral_code = upper(btrim(p_code)) AND erased_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown referral code' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO ree FROM public.customers WHERE seller_id = v_seller AND id = p_referee_id AND erased_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002'; END IF;
  IF ree.id = ref.id THEN RAISE EXCEPTION 'a customer cannot refer themselves' USING ERRCODE = '23514'; END IF;
  IF ree.referred_by_customer_id IS NOT NULL OR EXISTS (SELECT 1 FROM public.referral_logs WHERE seller_id = v_seller AND referee_id = ree.id) THEN
    RAISE EXCEPTION 'this customer was already referred' USING ERRCODE = '23505';
  END IF;

  -- fraud signals (PDF §9): each adds to the score, with its reason
  IF ree.phone IS NOT NULL AND ree.phone = ref.phone THEN v_score := v_score + 100; v_reasons := v_reasons || '"same_phone_as_referrer"'; END IF;
  IF ree.email IS NOT NULL AND lower(ree.email) = lower(ref.email) THEN v_score := v_score + 100; v_reasons := v_reasons || '"same_email_as_referrer"'; END IF;
  IF ree.phone IS NOT NULL AND EXISTS (SELECT 1 FROM public.customers o WHERE o.seller_id = v_seller AND o.id NOT IN (ree.id, ref.id) AND o.phone = ree.phone) THEN
    v_score := v_score + 50; v_reasons := v_reasons || '"phone_shared_with_another_customer"'; END IF;
  IF EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = ree.id AND i.status = 'completed') THEN
    v_score := v_score + 100; v_reasons := v_reasons || '"referee_already_a_buyer"'; END IF;
  IF (SELECT count(*) FROM public.referral_logs r WHERE r.seller_id = v_seller AND r.referrer_id = ref.id AND r.created_at > now() - interval '7 days') >= 3 THEN
    v_score := v_score + 40; v_reasons := v_reasons || '"many_referrals_in_7_days"'; END IF;
  IF NOT coalesce(p_referrer_eligible, jsonb_array_length(app.referral_ineligibility(v_seller, ref.id, v_today)) = 0) THEN
    v_score := v_score + 40; v_reasons := v_reasons || '"referrer_not_eligible"'; END IF;
  v_score := least(v_score, 100);
  v_status := CASE WHEN v_score >= pg.fraud_block_score THEN 'rejected' WHEN v_score >= pg.fraud_review_score THEN 'review' ELSE 'registered' END;

  INSERT INTO public.referral_logs (seller_id, referrer_id, referee_id, referral_code, status, fraud_score, fraud_reasons,
    reward_for_referee, expires_at, approved_at, review_note, idempotency_key)
  VALUES (v_seller, ref.id, ree.id, ref.referral_code, v_status, v_score, v_reasons,
          CASE WHEN v_status = 'registered' AND pg.referee_reward > 0 THEN pg.referee_reward END,
          now() + make_interval(days => pg.registration_valid_days),
          CASE WHEN v_status = 'registered' THEN now() END,
          CASE WHEN v_status = 'rejected' THEN 'auto: fraud score' END, p_idempotency_key)
  RETURNING id INTO v_id;
  IF v_status <> 'rejected' THEN
    UPDATE public.customers SET referred_by_customer_id = ref.id WHERE seller_id = v_seller AND id = ree.id;
  END IF;
  IF v_status = 'registered' AND pg.referee_reward > 0 THEN
    PERFORM app.wallet_credit_at(v_seller, ree.id, pg.referee_reward, 'هدیه خرید اول (معرفی دوست)', 'referral', v_id,
                                 now() + make_interval(days => pg.referee_reward_days), 'referral:referee:' || v_id, now());
  END IF;
  RETURN jsonb_build_object('referral_id', v_id, 'status', v_status, 'fraud_score', v_score, 'fraud_reasons', v_reasons, 'duplicate', false);
END
$function$;
REVOKE ALL ON FUNCTION app.register_referral_for(uuid, uuid, text, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.register_referral_for(uuid, uuid, text, text, boolean) TO app_definer;

CREATE OR REPLACE FUNCTION public.register_referral(p_referee_id uuid, p_code text, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  RETURN app.register_referral_for(app.require_seller(), p_referee_id, p_code, p_idempotency_key, NULL);
END
$function$;

-- a customer's own friend link (the referral code is made as invite_referral makes it)
CREATE OR REPLACE FUNCTION app.ensure_friend_link(p_seller uuid, p_customer uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_code text; v_id uuid;
BEGIN
  SELECT referral_code INTO v_code FROM public.customers WHERE seller_id = p_seller AND id = p_customer FOR UPDATE;
  IF v_code IS NULL THEN
    UPDATE public.customers SET referral_code = 'R' || upper(substr(md5(p_seller::text || p_customer::text), 1, 7))
     WHERE seller_id = p_seller AND id = p_customer;
  END IF;
  INSERT INTO public.gift_links (seller_id, kind, customer_id, channel, idempotency_key, eligible_checked_at)
  VALUES (p_seller, 'friend', p_customer, 'referral', 'friend:' || p_customer, now())
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE SET eligible_checked_at = now()
  RETURNING id INTO v_id;
  RETURN v_id;
END
$function$;
REVOKE ALL ON FUNCTION app.ensure_friend_link(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.ensure_friend_link(uuid, uuid) TO app_definer;

-- outbox step (app_worker, the seller's claim): receipts for purchases of the last day; the friend gift decided now
CREATE OR REPLACE FUNCTION public.queue_receipts(p_now timestamptz DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; pg public.referral_programs%ROWTYPE;
  r record; v_gate jsonb; v_link uuid; v_today date; n integer := 0;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.receipt_enabled OR NOT s.messaging_enabled THEN RETURN 0; END IF;
  pg := app.referral_program(v_seller);
  v_today := (p_now AT TIME ZONE s.timezone)::date;
  v_gate := app.gift_gate(v_seller, pg.referee_reward);
  FOR r IN
    SELECT i.id, i.customer_id FROM public.v_valid_invoices i
    JOIN public.customers cu ON cu.seller_id = i.seller_id AND cu.id = i.customer_id
    WHERE i.seller_id = v_seller AND i.status = 'completed'
      AND i.purchased_at >= p_now - interval '1 day' AND i.purchased_at <= p_now AND i.created_at >= p_now - interval '1 day'
      AND cu.consent_sms AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
      AND cu.sms_undeliverable_at IS NULL AND NOT app.in_global_holdout(v_seller, cu.id)
      AND NOT EXISTS (SELECT 1 FROM public.receipt_requests q WHERE q.seller_id = v_seller AND q.idempotency_key = 'receipt:' || i.id)
    ORDER BY i.purchased_at
  LOOP
    v_link := NULL;
    IF pg.enabled AND pg.referee_reward > 0 AND (v_gate ->> 'ok')::boolean
       AND jsonb_array_length(app.referral_ineligibility(v_seller, r.customer_id, v_today + 1)) = 0 THEN
      v_link := app.ensure_friend_link(v_seller, r.customer_id);
    END IF;
    INSERT INTO public.receipt_requests (seller_id, customer_id, invoice_id, gift_link_id, gift_amount, gift_days, idempotency_key)
    VALUES (v_seller, r.customer_id, r.id, v_link, CASE WHEN v_link IS NOT NULL THEN pg.referee_reward END,
            CASE WHEN v_link IS NOT NULL THEN pg.referee_reward_days END, 'receipt:' || r.id)
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
    n := n + 1;
  END LOOP;
  RETURN n;
END
$function$;
ALTER FUNCTION public.queue_receipts(timestamptz) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.queue_receipts(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.queue_receipts(timestamptz) TO app_worker;

CREATE OR REPLACE FUNCTION public.claim_receipt_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(request_id uuid, phone text, message text, code text, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_store  text;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled OR NOT s.receipt_enabled THEN RETURN; END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: sent in the morning
  END IF;
  UPDATE public.receipt_requests f SET status = 'failed', last_error = concat_ws(' | ', f.last_error, 'lease expired after max attempts')
   WHERE f.seller_id = v_seller AND f.status = 'sending' AND f.next_attempt_at <= p_now AND f.attempts >= 3;
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'stale'
   WHERE f.seller_id = v_seller AND f.status = 'queued' AND f.queued_at < p_now - interval '2 days';
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'not_contactable'
    FROM public.customers cu
   WHERE f.seller_id = v_seller AND cu.seller_id = f.seller_id AND cu.id = f.customer_id AND f.status IN ('queued', 'sending')
     AND (NOT cu.consent_sms OR cu.archived_for_marketing OR cu.erased_at IS NOT NULL OR cu.sms_undeliverable_at IS NOT NULL);
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'invoice_no_longer_valid'
   WHERE f.seller_id = v_seller AND f.status IN ('queued', 'sending')
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = f.invoice_id AND i.status = 'completed');
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'daily_cap'
   WHERE f.seller_id = v_seller AND f.status = 'queued'
     AND (SELECT count(*) FROM public.campaign_logs l WHERE l.seller_id = v_seller AND l.customer_id = f.customer_id
           AND l.status NOT IN ('suppressed', 'failed') AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;
  RETURN QUERY
  WITH due AS (
    SELECT f.id FROM public.receipt_requests f
    WHERE f.seller_id = v_seller
      AND ((f.status = 'queued' AND (f.next_attempt_at IS NULL OR f.next_attempt_at <= p_now))
        OR (f.status = 'sending' AND f.next_attempt_at <= p_now))
    ORDER BY f.queued_at, f.id LIMIT p_limit
    FOR UPDATE OF f SKIP LOCKED
  ), claimed AS (
    UPDATE public.receipt_requests f SET status = 'sending', attempts = f.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due WHERE f.id = due.id
    RETURNING f.id, f.customer_id, f.code, f.idempotency_key, f.gift_amount
  )
  -- true facts only: the receipt, and the gift when there is one (no deadline, no scarcity: GR-05)
  SELECT cl.id, cu.phone,
         CASE WHEN cl.gift_amount IS NOT NULL
              THEN format('%s: فاکتور خرید شما آماده است. با همین پیوند می‌توانید به دوستتان هدیه خرید اول بدهید.', v_store)
              ELSE format('%s: فاکتور خرید شما آماده است. از خریدتان سپاسگزاریم.', v_store) END,
         cl.code, cl.idempotency_key
  FROM claimed cl JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;
ALTER FUNCTION public.claim_receipt_batch(integer, timestamptz, integer) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_receipt_batch(integer, timestamptz, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_receipt_batch(integer, timestamptz, integer) TO app_worker;

CREATE OR REPLACE FUNCTION public.report_receipt_send(p_id uuid, p_ok boolean, p_provider text, p_provider_message_id text, p_error text, p_now timestamptz DEFAULT now())
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); f public.receipt_requests%ROWTYPE;
BEGIN
  SELECT * INTO f FROM public.receipt_requests WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND OR f.status <> 'sending' THEN RETURN coalesce(f.status, 'unknown'); END IF;
  IF p_ok THEN
    UPDATE public.receipt_requests SET status = 'sent', sent_at = p_now, next_attempt_at = NULL, provider = p_provider,
           provider_message_id = p_provider_message_id WHERE id = p_id;
    RETURN 'sent';
  END IF;
  UPDATE public.receipt_requests
     SET status = CASE WHEN f.attempts >= 3 THEN 'failed' ELSE 'queued' END,
         next_attempt_at = CASE WHEN f.attempts >= 3 THEN NULL ELSE p_now + make_interval(mins => 10 * f.attempts) END,
         last_error = left(p_error, 300)
   WHERE id = p_id;
  RETURN CASE WHEN f.attempts >= 3 THEN 'failed' ELSE 'queued' END;
END
$function$;
ALTER FUNCTION public.report_receipt_send(uuid, boolean, text, text, text, timestamptz) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.report_receipt_send(uuid, boolean, text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.report_receipt_send(uuid, boolean, text, text, text, timestamptz) TO app_worker;

-- /i/<code> (app_public_actions, by the code only): the invoice, and the friend link when the receipt carries one
CREATE OR REPLACE FUNCTION public.receipt_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'store', s.name, 'first_name', cu.first_name, 'order_number', i.order_number, 'purchased_at', i.purchased_at,
    'items', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', p.name, 'quantity', it.quantity, 'unit_price', it.unit_price,
                       'line_total', it.quantity * it.unit_price - it.discount_amount) ORDER BY p.name), '[]'::jsonb)
                FROM public.invoice_items it JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
               WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id),
    'subtotal', i.subtotal, 'discount', i.discount_amount, 'shipping', i.shipping_cost, 'tax', i.tax_amount,
    'total', i.total_amount, 'wallet', i.wallet_amount,
    'valid', EXISTS (SELECT 1 FROM public.v_valid_invoices v WHERE v.seller_id = i.seller_id AND v.id = i.id),
    'gift', CASE WHEN l.id IS NOT NULL AND l.active THEN jsonb_build_object('amount', r.gift_amount, 'days', r.gift_days, 'link', l.code) END,
    'subscribed', cu.consent_sms AND NOT cu.archived_for_marketing)
  FROM public.receipt_requests r
  JOIN public.sellers s ON s.id = r.seller_id
  JOIN public.invoices i ON i.seller_id = r.seller_id AND i.id = r.invoice_id
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  LEFT JOIN public.gift_links l ON l.seller_id = r.seller_id AND l.id = r.gift_link_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND r.code = p_code AND r.sent_at IS NOT NULL AND r.sent_at > now() - interval '365 days'
    AND cu.erased_at IS NULL
$function$;
REVOKE ALL ON FUNCTION public.receipt_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.receipt_page(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.opt_out_by_receipt(p_code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.receipt_requests%ROWTYPE; v_pending integer;
BEGIN
  SELECT * INTO f FROM public.receipt_requests WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND code = p_code AND sent_at IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002'; END IF;
  PERFORM set_config('app.consent_source', 'opt_out_link', true);
  PERFORM set_config('app.consent_evidence', 'opt-out on the receipt page of request ' || f.id, true);
  UPDATE public.customers SET consent_sms = false WHERE seller_id = f.seller_id AND id = f.customer_id;
  UPDATE public.campaign_logs SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = f.seller_id AND customer_id = f.customer_id AND status IN ('queued', 'sending')
     AND campaign_id IN (SELECT id FROM public.campaigns WHERE seller_id = f.seller_id AND channel = 'sms');
  GET DIAGNOSTICS v_pending = ROW_COUNT;
  UPDATE public.receipt_requests SET status = 'skipped', skip_reason = 'opted_out'
   WHERE seller_id = f.seller_id AND customer_id = f.customer_id AND status IN ('queued', 'sending');
  UPDATE public.feedback_requests SET status = 'skipped', skip_reason = 'opted_out'
   WHERE seller_id = f.seller_id AND customer_id = f.customer_id AND status IN ('queued', 'sending');
  RETURN jsonb_build_object('pending_suppressed', v_pending);
END
$function$;
REVOKE ALL ON FUNCTION public.opt_out_by_receipt(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.opt_out_by_receipt(text) TO app_public_actions;

-- the gift a link gives now, or why not (shared by the page, the code request and the claim)
CREATE OR REPLACE FUNCTION app.gift_offer(p_link public.gift_links)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE pg public.referral_programs%ROWTYPE; v_amount numeric; v_days integer; v_gate jsonb;
BEGIN
  IF NOT p_link.active OR NOT EXISTS (SELECT 1 FROM public.sellers s WHERE s.id = p_link.seller_id AND s.status = 'active') THEN
    RETURN jsonb_build_object('open', false, 'reason', 'closed');
  END IF;
  IF p_link.kind = 'friend' THEN
    SELECT * INTO pg FROM public.referral_programs WHERE seller_id = p_link.seller_id;
    IF NOT FOUND OR NOT pg.enabled OR pg.referee_reward <= 0 THEN RETURN jsonb_build_object('open', false, 'reason', 'closed'); END IF;
    -- the sharer's eligibility was checked when their receipt was queued; it is good for 60 days
    IF p_link.eligible_checked_at IS NULL OR p_link.eligible_checked_at < now() - interval '60 days' THEN
      RETURN jsonb_build_object('open', false, 'reason', 'closed');
    END IF;
    v_amount := pg.referee_reward; v_days := pg.referee_reward_days;
  ELSE
    v_amount := p_link.gift_amount; v_days := p_link.gift_days;
  END IF;
  v_gate := app.gift_gate(p_link.seller_id, v_amount);
  RETURN jsonb_build_object('open', (v_gate ->> 'ok')::boolean, 'reason', CASE WHEN NOT (v_gate ->> 'ok')::boolean THEN 'paused' END,
                            'amount', v_amount, 'days', v_days, 'gate', v_gate);
END
$function$;
REVOKE ALL ON FUNCTION app.gift_offer(public.gift_links) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.gift_offer(public.gift_links) TO authenticated, app_definer;

-- /g/<code>: what the visitor sees (no customer data: the sharer is «دوستتان»)
CREATE OR REPLACE FUNCTION public.gift_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'kind', l.kind, 'title', l.title) || (app.gift_offer(l) - 'gate')
  FROM public.gift_links l JOIN public.sellers s ON s.id = l.seller_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND l.code = p_code
$function$;
REVOKE ALL ON FUNCTION public.gift_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gift_page(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.gift_request_code(p_code text, p_phone_key text, p_code_hmac text, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE l public.gift_links%ROWTYPE;
BEGIN
  IF p_phone_key !~ '^[0-9a-f]{64}$' OR p_code_hmac !~ '^[0-9a-f]{64}$' OR (p_ip_hash IS NOT NULL AND p_ip_hash !~ '^[0-9a-f]{64}$') THEN
    RAISE EXCEPTION 'invalid request' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO l FROM public.gift_links WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND code = p_code;
  IF NOT FOUND OR NOT (app.gift_offer(l) ->> 'open')::boolean THEN RETURN 'closed'; END IF;
  DELETE FROM public.gift_codes WHERE created_at < now() - interval '2 days';
  IF (SELECT count(*) FROM public.gift_codes WHERE phone_key = p_phone_key AND created_at > now() - interval '1 hour') >= 3
     OR (p_ip_hash IS NOT NULL AND (SELECT count(*) FROM public.gift_codes WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 10)
     OR (SELECT count(*) FROM public.gift_codes WHERE seller_id = l.seller_id AND link_id = l.id AND created_at > now() - interval '1 day') >= 500 THEN
    RETURN 'rate';
  END IF;
  UPDATE public.gift_codes SET consumed_at = now() WHERE link_id = l.id AND phone_key = p_phone_key AND consumed_at IS NULL;
  INSERT INTO public.gift_codes (seller_id, link_id, phone_key, code_hmac, ip_hash, expires_at)
  VALUES (l.seller_id, l.id, p_phone_key, p_code_hmac, p_ip_hash, now() + interval '10 minutes');
  RETURN 'send';
END
$function$;
REVOKE ALL ON FUNCTION public.gift_request_code(text, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gift_request_code(text, text, text, text) TO app_public_actions;

/**
 * The claim, after the code: statuses gifted / review (the referral program holds it for the owner) / rejected,
 * or, with no gift: wrong_code, closed, paused, invalid, already_customer, already_claimed, own_link.
 */
CREATE OR REPLACE FUNCTION public.claim_gift(p_code text, p_phone text, p_phone_key text, p_code_hmac text, p_name text DEFAULT NULL, p_consent boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE l public.gift_links%ROWTYPE; c public.gift_codes%ROWTYPE; v_offer jsonb; v_phone text := app.normalize_phone(p_phone);
  v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), ''); v_cust uuid; v_new boolean := false; v_claim uuid;
  v_ref jsonb; v_status text; v_consent boolean := coalesce(p_consent, false); v_store text;
BEGIN
  IF v_phone IS NULL OR p_phone_key !~ '^[0-9a-f]{64}$' OR p_code_hmac !~ '^[0-9a-f]{64}$' THEN RETURN jsonb_build_object('status', 'invalid'); END IF;
  SELECT * INTO l FROM public.gift_links WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND code = p_code;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'closed'); END IF;
  SELECT * INTO c FROM public.gift_codes
   WHERE link_id = l.id AND phone_key = p_phone_key AND consumed_at IS NULL AND expires_at > now() AND attempts < 5
   ORDER BY created_at DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status', 'wrong_code'); END IF;
  IF c.code_hmac <> p_code_hmac THEN
    UPDATE public.gift_codes SET attempts = attempts + 1 WHERE id = c.id;
    RETURN jsonb_build_object('status', 'wrong_code');
  END IF;
  UPDATE public.gift_codes SET consumed_at = now() WHERE id = c.id;
  SELECT name INTO v_store FROM public.sellers WHERE id = l.seller_id;
  -- the gate again at the moment of the gift (GR-06)
  v_offer := app.gift_offer(l);
  IF NOT (v_offer ->> 'open')::boolean THEN RETURN jsonb_build_object('status', v_offer ->> 'reason', 'store', v_store); END IF;

  SELECT id INTO v_cust FROM public.customers WHERE seller_id = l.seller_id AND phone_norm = v_phone AND erased_at IS NULL
   ORDER BY created_at LIMIT 1 FOR UPDATE;
  IF FOUND THEN
    IF v_cust = l.customer_id THEN RETURN jsonb_build_object('status', 'own_link', 'store', v_store); END IF;
    IF EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = l.seller_id AND i.customer_id = v_cust AND i.status = 'completed') THEN
      RETURN jsonb_build_object('status', 'already_customer', 'store', v_store);
    END IF;
    IF EXISTS (SELECT 1 FROM public.gift_claims g WHERE g.seller_id = l.seller_id AND g.customer_id = v_cust) THEN
      RETURN jsonb_build_object('status', 'already_claimed', 'store', v_store);
    END IF;
    IF v_name IS NOT NULL THEN
      UPDATE public.customers SET first_name = v_name WHERE seller_id = l.seller_id AND id = v_cust AND first_name IS NULL;
    END IF;
    -- an existing record's consent changes only with the owner's evidence (record_consent_opt_in); say so
    v_consent := v_consent AND EXISTS (SELECT 1 FROM public.customers WHERE seller_id = l.seller_id AND id = v_cust AND consent_sms);
  ELSE
    INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, acquisition_source, acquisition_campaign,
                                  marketing_consent, consent_sms)
    VALUES (l.seller_id, 'G-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone,
            CASE WHEN l.kind = 'friend' THEN 'referral' WHEN l.channel = 'referral' THEN 'other' ELSE l.channel END,
            left(CASE WHEN l.kind = 'friend' THEN 'هدیه دوست' ELSE l.title END, 100), l.code, v_consent, v_consent)
    RETURNING id INTO v_cust;
    v_new := true;
  END IF;

  v_claim := gen_random_uuid();
  IF l.kind = 'friend' THEN
    v_ref := app.register_referral_for(l.seller_id, v_cust, (SELECT referral_code FROM public.customers WHERE seller_id = l.seller_id AND id = l.customer_id),
                                       'gift:' || v_claim, true);
    v_status := CASE v_ref ->> 'status' WHEN 'registered' THEN 'gifted' WHEN 'review' THEN 'review' ELSE 'rejected' END;
  ELSE
    PERFORM app.wallet_credit_at(l.seller_id, v_cust, (v_offer ->> 'amount')::numeric, 'هدیه خرید اول (' || l.title || ')', 'system', v_claim,
                                 now() + make_interval(days => (v_offer ->> 'days')::integer), 'gift:story:' || v_claim, now());
    v_status := 'gifted';
  END IF;
  INSERT INTO public.gift_claims (id, seller_id, link_id, customer_id, status, gift_amount, referral_id, new_customer, consent, idempotency_key)
  VALUES (v_claim, l.seller_id, l.id, v_cust, v_status, CASE WHEN v_status = 'gifted' THEN (v_offer ->> 'amount')::numeric END,
          (v_ref ->> 'referral_id')::uuid, v_new, v_consent, 'claim:' || v_claim);
  RETURN jsonb_build_object('status', v_status, 'store', v_store, 'amount', (v_offer ->> 'amount')::numeric, 'days', (v_offer ->> 'days')::integer,
                            'consent', v_consent, 'consent_pending', coalesce(p_consent, false) AND NOT v_consent);
END
$function$;
REVOKE ALL ON FUNCTION public.claim_gift(text, text, text, text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_gift(text, text, text, text, text, boolean) TO app_public_actions;

-- the owner: a story link, only when the gate allows its gift (the refusal carries the numbers)
CREATE OR REPLACE FUNCTION public.create_story_link(p_title text, p_amount numeric, p_days integer, p_channel text DEFAULT 'instagram')
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_gate jsonb; v_id uuid; v_code text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه پیوند هدیه می‌سازد.' USING ERRCODE = '42501'; END IF;
  IF p_title IS NULL OR char_length(btrim(p_title)) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام پیوند باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'اعتبار هدیه باید ۱ تا ۹۰ روز باشد.' USING ERRCODE = '22023'; END IF;
  IF p_channel NOT IN ('instagram', 'telegram', 'other') THEN RAISE EXCEPTION 'کانال نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'مبلغ هدیه را وارد کنید.' USING ERRCODE = '22023'; END IF;
  v_gate := app.gift_gate(v_seller, p_amount);
  IF NOT (v_gate ->> 'ok')::boolean THEN RETURN jsonb_build_object('created', false, 'gate', v_gate); END IF;
  INSERT INTO public.gift_links (seller_id, kind, title, channel, gift_amount, gift_days, gate, created_by, idempotency_key)
  VALUES (v_seller, 'story', btrim(p_title), p_channel, round(p_amount), p_days, v_gate, app.current_user_id(), 'story:' || gen_random_uuid())
  RETURNING id, code INTO v_id, v_code;
  PERFORM app.audit_append(v_seller, 'gift_link.created', 'gift_link', v_id, NULL, jsonb_build_object('title', btrim(p_title), 'amount', round(p_amount), 'days', p_days, 'gate', v_gate));
  RETURN jsonb_build_object('created', true, 'id', v_id, 'code', v_code, 'gate', v_gate);
END
$function$;
ALTER FUNCTION public.create_story_link(text, numeric, integer, text) OWNER TO app_definer;

CREATE OR REPLACE FUNCTION public.set_gift_link_active(p_id uuid, p_active boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه پیوند هدیه را تغییر می‌دهد.' USING ERRCODE = '42501'; END IF;
  UPDATE public.gift_links SET active = p_active WHERE seller_id = v_seller AND id = p_id AND kind = 'story';
  IF NOT FOUND THEN RAISE EXCEPTION 'link not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, CASE WHEN p_active THEN 'gift_link.resumed' ELSE 'gift_link.stopped' END, 'gift_link', p_id, NULL, '{}'::jsonb);
  RETURN p_active;
END
$function$;
ALTER FUNCTION public.set_gift_link_active(uuid, boolean) OWNER TO app_definer;

-- per link: claims, buyers, revenue and net profit of their purchases after the claim (net of the gift used, 0026)
CREATE OR REPLACE FUNCTION public.gift_report(p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH g AS (
    SELECT g.*, l.kind FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
     WHERE g.created_at >= now() - make_interval(days => p_days)
  ), buys AS (
    SELECT g.link_id, g.kind, g.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM g LEFT JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id
                AND i.status = 'completed' AND i.purchased_at >= g.created_at
     GROUP BY g.link_id, g.kind, g.customer_id
  ), used AS (
    SELECT g.link_id, coalesce(sum(a.amount), 0) AS used FROM g
      JOIN public.wallet_transactions t ON t.seller_id = g.seller_id AND t.transaction_type = 'credit'
       AND t.idempotency_key IN ('gift:story:' || g.id, 'referral:referee:' || g.referral_id)
      JOIN public.wallet_allocations a ON a.seller_id = t.seller_id AND a.credit_transaction_id = t.id
      JOIN public.wallet_transactions d ON d.id = a.transaction_id AND d.transaction_type = 'debit'
     GROUP BY g.link_id
  ), per AS (
    SELECT CASE WHEN b.kind = 'friend' THEN NULL ELSE b.link_id END AS link_id,
           count(*) AS claims, count(*) FILTER (WHERE b.orders > 0) AS buyers, sum(b.orders) AS orders,
           sum(b.revenue) AS revenue, sum(b.net_profit) AS net_profit
      FROM buys b GROUP BY 1
  ), gu AS (
    SELECT CASE WHEN l.kind = 'friend' THEN NULL ELSE u.link_id END AS link_id, sum(u.used) AS used
      FROM used u JOIN public.gift_links l ON l.id = u.link_id GROUP BY 1
  )
  SELECT jsonb_build_object('days', p_days,
    'links', coalesce((SELECT jsonb_agg(jsonb_build_object('id', l.id, 'code', l.code, 'title', l.title, 'channel', l.channel,
                'amount', l.gift_amount, 'days', l.gift_days, 'active', l.active, 'created_at', l.created_at, 'gate', l.gate,
                'claims', coalesce(p.claims, 0), 'buyers', coalesce(p.buyers, 0), 'orders', coalesce(p.orders, 0),
                'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0), 'gift_used', coalesce(u.used, 0))
                ORDER BY l.created_at DESC)
             FROM public.gift_links l LEFT JOIN per p ON p.link_id = l.id LEFT JOIN gu u ON u.link_id = l.id
            WHERE l.kind = 'story'), '[]'::jsonb),
    'friends', (SELECT jsonb_build_object('claims', coalesce(p.claims, 0), 'buyers', coalesce(p.buyers, 0), 'orders', coalesce(p.orders, 0),
                  'revenue', coalesce(p.revenue, 0), 'net_profit', coalesce(p.net_profit, 0),
                  'gift_used', coalesce((SELECT used FROM gu WHERE link_id IS NULL), 0),
                  'sharers', (SELECT count(*) FROM public.gift_links WHERE kind = 'friend'),
                  'receipts_sent', (SELECT count(*) FROM public.receipt_requests WHERE sent_at >= now() - make_interval(days => p_days)))
                FROM (SELECT 1) one LEFT JOIN per p ON p.link_id IS NULL))
$function$;
REVOKE ALL ON FUNCTION public.create_story_link(text, numeric, integer, text), public.set_gift_link_active(uuid, boolean), public.gift_report(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_story_link(text, numeric, integer, text), public.set_gift_link_active(uuid, boolean), public.gift_report(integer) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.gift_claims) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'gift claims exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.gift_report(integer);
DROP FUNCTION IF EXISTS public.set_gift_link_active(uuid, boolean);
DROP FUNCTION IF EXISTS public.create_story_link(text, numeric, integer, text);
DROP FUNCTION IF EXISTS public.claim_gift(text, text, text, text, text, boolean);
DROP FUNCTION IF EXISTS public.gift_request_code(text, text, text, text);
DROP FUNCTION IF EXISTS public.gift_page(text);
DROP FUNCTION IF EXISTS app.gift_offer(public.gift_links);
DROP FUNCTION IF EXISTS public.opt_out_by_receipt(text);
DROP FUNCTION IF EXISTS public.receipt_page(text);
DROP FUNCTION IF EXISTS public.report_receipt_send(uuid, boolean, text, text, text, timestamptz);
DROP FUNCTION IF EXISTS public.claim_receipt_batch(integer, timestamptz, integer);
DROP FUNCTION IF EXISTS public.queue_receipts(timestamptz);
DROP FUNCTION IF EXISTS app.ensure_friend_link(uuid, uuid);

CREATE OR REPLACE FUNCTION public.register_referral(p_referee_id uuid, p_code text, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.referral_programs%ROWTYPE;
  ref       public.customers%ROWTYPE;
  ree       public.customers%ROWTYPE;
  prev      public.referral_logs%ROWTYPE;
  v_score   integer := 0;
  v_reasons jsonb := '[]'::jsonb;
  v_status  text;
  v_id      uuid;
  v_today   date := (now() AT TIME ZONE app.business_tz())::date;
BEGIN
  pg := app.referral_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the referral program is disabled' USING ERRCODE = '55000'; END IF;
  SELECT * INTO prev FROM public.referral_logs WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF prev.referee_id <> p_referee_id OR prev.referral_code <> upper(btrim(p_code)) THEN
      RAISE EXCEPTION 'idempotency key % was already used for a different referral', p_idempotency_key USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('referral_id', prev.id, 'status', prev.status, 'duplicate', true);
  END IF;
  SELECT * INTO ref FROM public.customers WHERE seller_id = v_seller AND referral_code = upper(btrim(p_code)) AND erased_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown referral code' USING ERRCODE = 'P0002'; END IF;
  SELECT * INTO ree FROM public.customers WHERE seller_id = v_seller AND id = p_referee_id AND erased_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002'; END IF;
  IF ree.id = ref.id THEN RAISE EXCEPTION 'a customer cannot refer themselves' USING ERRCODE = '23514'; END IF;
  IF ree.referred_by_customer_id IS NOT NULL OR EXISTS (SELECT 1 FROM public.referral_logs WHERE seller_id = v_seller AND referee_id = ree.id) THEN
    RAISE EXCEPTION 'this customer was already referred' USING ERRCODE = '23505';
  END IF;

  -- fraud signals (PDF §9): each adds to the score, with its reason
  IF ree.phone IS NOT NULL AND ree.phone = ref.phone THEN v_score := v_score + 100; v_reasons := v_reasons || '"same_phone_as_referrer"'; END IF;
  IF ree.email IS NOT NULL AND lower(ree.email) = lower(ref.email) THEN v_score := v_score + 100; v_reasons := v_reasons || '"same_email_as_referrer"'; END IF;
  IF ree.phone IS NOT NULL AND EXISTS (SELECT 1 FROM public.customers o WHERE o.seller_id = v_seller AND o.id NOT IN (ree.id, ref.id) AND o.phone = ree.phone) THEN
    v_score := v_score + 50; v_reasons := v_reasons || '"phone_shared_with_another_customer"'; END IF;
  IF EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = ree.id AND i.status = 'completed') THEN
    v_score := v_score + 100; v_reasons := v_reasons || '"referee_already_a_buyer"'; END IF;
  IF (SELECT count(*) FROM public.referral_logs r WHERE r.seller_id = v_seller AND r.referrer_id = ref.id AND r.created_at > now() - interval '7 days') >= 3 THEN
    v_score := v_score + 40; v_reasons := v_reasons || '"many_referrals_in_7_days"'; END IF;
  IF jsonb_array_length(app.referral_ineligibility(v_seller, ref.id, v_today)) > 0 THEN
    v_score := v_score + 40; v_reasons := v_reasons || '"referrer_not_eligible"'; END IF;
  v_score := least(v_score, 100);
  v_status := CASE WHEN v_score >= pg.fraud_block_score THEN 'rejected' WHEN v_score >= pg.fraud_review_score THEN 'review' ELSE 'registered' END;

  INSERT INTO public.referral_logs (seller_id, referrer_id, referee_id, referral_code, status, fraud_score, fraud_reasons,
    reward_for_referee, expires_at, approved_at, review_note, idempotency_key)
  VALUES (v_seller, ref.id, ree.id, ref.referral_code, v_status, v_score, v_reasons,
          CASE WHEN v_status = 'registered' AND pg.referee_reward > 0 THEN pg.referee_reward END,
          now() + make_interval(days => pg.registration_valid_days),
          CASE WHEN v_status = 'registered' THEN now() END,
          CASE WHEN v_status = 'rejected' THEN 'auto: fraud score' END, p_idempotency_key)
  RETURNING id INTO v_id;
  IF v_status <> 'rejected' THEN
    UPDATE public.customers SET referred_by_customer_id = ref.id WHERE seller_id = v_seller AND id = ree.id;
  END IF;
  IF v_status = 'registered' AND pg.referee_reward > 0 THEN
    PERFORM app.wallet_credit_at(v_seller, ree.id, pg.referee_reward, 'هدیه خرید اول (معرفی دوست)', 'referral', v_id,
                                 now() + make_interval(days => pg.referee_reward_days), 'referral:referee:' || v_id, now());
  END IF;
  RETURN jsonb_build_object('referral_id', v_id, 'status', v_status, 'fraud_score', v_score, 'fraud_reasons', v_reasons, 'duplicate', false);
END
$function$;
DROP FUNCTION IF EXISTS app.register_referral_for(uuid, uuid, text, text, boolean);
DROP FUNCTION IF EXISTS app.gift_gate(uuid, numeric);
DROP TABLE IF EXISTS public.receipt_requests;
DROP TABLE IF EXISTS public.gift_codes;
DROP TABLE IF EXISTS public.gift_claims;
DROP TABLE IF EXISTS public.gift_links;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct');
REVOKE UPDATE (receipt_enabled) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS receipt_enabled;
