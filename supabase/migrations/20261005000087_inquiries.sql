-- =============================================================================
-- 20261005000087_inquiries
-- People who asked about a product (in the shop, in an Instagram DM, by phone)
-- and did not buy: recorded, followed up and measured, so they can become
-- customers and then loyal ones (the existing journeys take over after the
-- first purchase).
-- - inquiries: channel, product (or free text), what was asked, price quoted,
--   stock at the time, outcome (bought, too expensive, out of stock,
--   thinking, other), note, optional Instagram username. Seller RLS; writes
--   only through definer functions; audited without names, usernames or notes.
-- - record_inquiry (any member, the quick form): a mobile links the person to
--   the store's customer or creates a prospect (acquisition channel from the
--   inquiry). SMS permission said aloud becomes consent only through the
--   owner (0022's rule): at once when the owner records it, else a request
--   the owner confirms or declines (confirm_inquiry_consent).
--   update_inquiry: outcome changed, manual follow-up done.
-- - generate_suggestions, nightly: converted when the person completes a
--   valid order within 14 days, closed after 30; usernames and notes cleared
--   90 days after, at once for an erased customer. 'back_in_stock' when a
--   product asked about while out of stock is in stock again (60 days),
--   'inquiry_followup' 2-7 days after asking about an available product
--   while still thinking (never for "too expensive": no discount, GR-06).
--   Contactable customers only, once per inquiry, one message per customer,
--   only with expected Δ net profit > 0 (uplift from measured
--   'inquiry_conversion' campaigns, a new objective). Messages state only
--   facts, no number or deadline (GR-05).
-- - inquiry_report(as_of, days): conversion per channel and outcome (Wilson
--   95%), per product asked / lost to stock-outs / too expensive.
-- Down: refused while inquiries, their messages or campaigns exist
-- (--allow-data-loss; campaigns keep their history under a NOT VALID check).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.smart_suggestions DROP CONSTRAINT smart_suggestions_suggestion_type_check;
ALTER TABLE public.smart_suggestions ADD CONSTRAINT smart_suggestions_suggestion_type_check CHECK (suggestion_type = ANY (ARRAY['winback'::text, 'reactivation'::text, 'vip_care'::text, 'welcome'::text, 'cross_sell'::text, 'dead_stock_clearance'::text, 'restock_alert'::text, 'no_action'::text, 'loyalty_upgrade'::text, 'referral_invite'::text, 'second_purchase'::text, 'replenishment'::text, 'abandoned_cart'::text, 'back_in_stock'::text, 'inquiry_followup'::text]));
ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_objective_check;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_objective_check CHECK (objective = ANY (ARRAY['winback'::text, 'cross_sell'::text, 'clearance'::text, 'retention'::text, 'onboarding'::text, 'replenishment'::text, 'cart_recovery'::text, 'inquiry_conversion'::text]));

-- 1. someone asked about a product (in the shop, in an Instagram DM, by phone ...) and may not have bought. Recorded
--    by any member through record_inquiry. A person with a mobile is linked to (or created as) a customer; without one
--    only an optional Instagram username is kept, for a manual reply. Usernames and notes are cleared 90 days after
--    the inquiry is settled, at once when the customer is erased.
CREATE TABLE public.inquiries (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id            uuid NOT NULL REFERENCES public.sellers (id),
  customer_id          uuid,
  contact_handle       text CONSTRAINT inquiries_handle_check CHECK (contact_handle ~ '^[a-z0-9._]{1,30}$'),
  channel              text NOT NULL CONSTRAINT inquiries_channel_check CHECK (channel IN ('in_store', 'instagram_dm', 'phone', 'website', 'other')),
  product_id           uuid,
  product_text         text CONSTRAINT inquiries_product_text_check CHECK (length(product_text) BETWEEN 1 AND 120),
  asked                text NOT NULL DEFAULT 'availability' CONSTRAINT inquiries_asked_check CHECK (asked IN ('availability', 'price', 'size', 'shipping', 'other')),
  quoted_price         numeric(14, 0) CONSTRAINT inquiries_quoted_price_check CHECK (quoted_price >= 0),
  in_stock             boolean,
  outcome              text NOT NULL DEFAULT 'thinking' CONSTRAINT inquiries_outcome_check CHECK (outcome IN ('bought', 'too_expensive', 'out_of_stock', 'thinking', 'other')),
  note                 text CONSTRAINT inquiries_note_check CHECK (length(note) <= 200),
  consent_request      text NOT NULL DEFAULT 'none' CONSTRAINT inquiries_consent_check CHECK (consent_request IN ('none', 'pending', 'confirmed', 'declined')),
  status               text NOT NULL DEFAULT 'open' CONSTRAINT inquiries_status_check CHECK (status IN ('open', 'converted', 'closed')),
  converted_invoice_id uuid,
  bought_asked_product boolean,
  followed_up_at       timestamptz,
  created_by           uuid,
  created_at           timestamptz NOT NULL DEFAULT now(),
  updated_at           timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inquiries_what_check CHECK (product_id IS NOT NULL OR product_text IS NOT NULL),
  CONSTRAINT inquiries_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id) ON DELETE CASCADE,
  CONSTRAINT inquiries_product_fk FOREIGN KEY (seller_id, product_id) REFERENCES public.products (seller_id, id) ON DELETE SET NULL (product_id)
);
CREATE INDEX idx_inquiries_seller_created ON public.inquiries (seller_id, created_at);
CREATE INDEX idx_inquiries_seller_status ON public.inquiries (seller_id, status, created_at);
CREATE INDEX idx_inquiries_seller_customer ON public.inquiries (seller_id, customer_id);
CREATE INDEX idx_inquiries_seller_product ON public.inquiries (seller_id, product_id);
ALTER TABLE public.inquiries ENABLE ROW LEVEL SECURITY;
CREATE POLICY inquiries_tenant_select ON public.inquiries FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY inquiries_owner_delete ON public.inquiries FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY inquiries_definer_tenant ON public.inquiries FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.inquiries FROM anon, authenticated;
GRANT SELECT, DELETE ON public.inquiries TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.inquiries TO app_definer;
CREATE TRIGGER inquiries_enforce_seller_id BEFORE INSERT OR UPDATE ON public.inquiries
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER inquiries_touch_updated_at BEFORE UPDATE ON public.inquiries
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
-- no handles, names or notes in the audit trail
CREATE TRIGGER inquiries_audit AFTER INSERT OR DELETE OR UPDATE ON public.inquiries
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('inquiry', 'seller_id', 'channel,product_id,asked,outcome,consent_request,status');

-- Any member records an inquiry (the quick form). p: channel, product_id or product_text, asked, quoted_price,
-- outcome, note, phone, name, handle, sms_permission. With a mobile the person is the store's customer (found by the
-- mobile, else created as a prospect whose acquisition channel is the inquiry's). SMS permission said aloud becomes
-- consent only through the owner (set_channel_consent's rule, 0022): at once when the owner records it, else a request
-- the owner confirms (confirm_inquiry_consent). Stock at the time comes from the store's own stock movements.
CREATE OR REPLACE FUNCTION public.record_inquiry(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  v_channel text := p ->> 'channel';
  v_product uuid;
  v_text    text := nullif(btrim(coalesce(p ->> 'product_text', '')), '');
  v_phone   text := app.normalize_phone(p ->> 'phone');
  v_handle  text := nullif(lower(ltrim(btrim(coalesce(p ->> 'handle', '')), '@')), '');
  v_name    text := nullif(btrim(coalesce(p ->> 'name', '')), '');
  v_cust    uuid;
  v_created boolean := false;
  v_stock   boolean;
  v_consent text := 'none';
  v_id      uuid;
BEGIN
  IF v_channel IS NULL OR v_channel NOT IN ('in_store', 'instagram_dm', 'phone', 'website', 'other') THEN
    RAISE EXCEPTION 'unknown channel' USING ERRCODE = '22023';
  END IF;
  IF nullif(p ->> 'product_id', '') IS NOT NULL THEN
    SELECT id INTO v_product FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
    IF v_product IS NULL THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = '22023'; END IF;
  ELSIF v_text IS NULL THEN
    RAISE EXCEPTION 'which product was asked about?' USING ERRCODE = '22023';
  END IF;
  IF btrim(coalesce(p ->> 'phone', '')) <> '' AND v_phone IS NULL THEN
    RAISE EXCEPTION 'not a mobile number' USING ERRCODE = '22023';
  END IF;
  IF v_handle IS NOT NULL AND v_handle !~ '^[a-z0-9._]{1,30}$' THEN
    RAISE EXCEPTION 'not an Instagram username' USING ERRCODE = '22023';
  END IF;
  IF length(v_name) > 80 THEN RAISE EXCEPTION 'name too long' USING ERRCODE = '22023'; END IF;

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers
     WHERE seller_id = v_seller AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
    IF v_cust IS NULL THEN
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel)
      VALUES (v_seller, 'INQ-0' || substr(v_phone, 4), v_name, '0' || substr(v_phone, 4),
              CASE v_channel WHEN 'in_store' THEN 'offline' WHEN 'phone' THEN 'offline' WHEN 'instagram_dm' THEN 'instagram'
                             WHEN 'website' THEN 'direct' ELSE 'other' END)
      ON CONFLICT (seller_id, code) DO NOTHING
      RETURNING id INTO v_cust;
      v_created := v_cust IS NOT NULL;
      IF v_cust IS NULL THEN
        SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND code = 'INQ-0' || substr(v_phone, 4);
      END IF;
    END IF;
  END IF;

  IF v_product IS NOT NULL THEN
    v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = v_product), 0) > 0;
  END IF;

  INSERT INTO public.inquiries (seller_id, customer_id, contact_handle, channel, product_id, product_text, asked, quoted_price,
                                in_stock, outcome, note, status, created_by)
  VALUES (v_seller, v_cust, v_handle, v_channel, v_product, CASE WHEN v_product IS NULL THEN left(v_text, 120) END,
          coalesce(nullif(p ->> 'asked', ''), 'availability'), app.parse_amount(p ->> 'quoted_price'), v_stock,
          coalesce(nullif(p ->> 'outcome', ''), 'thinking'), left(nullif(btrim(coalesce(p ->> 'note', '')), ''), 200),
          CASE WHEN p ->> 'outcome' = 'bought' THEN 'converted' ELSE 'open' END, app.current_user_id())
  RETURNING id INTO v_id;

  IF coalesce((p ->> 'sms_permission')::boolean, false) AND v_cust IS NOT NULL THEN
    IF app.current_seller_role() = 'owner' THEN
      BEGIN
        PERFORM public.set_channel_consent(v_cust, 'sms', true, format('اجازه شفاهی در استعلام %s', v_id));
        v_consent := 'confirmed';
      EXCEPTION WHEN sqlstate 'P0002' THEN v_consent := 'declined';     -- archived for marketing: never re-granted here
      END;
    ELSE
      v_consent := 'pending';
    END IF;
    UPDATE public.inquiries SET consent_request = v_consent WHERE seller_id = v_seller AND id = v_id;
  END IF;
  RETURN jsonb_build_object('inquiry_id', v_id, 'customer_id', v_cust, 'customer_created', v_created, 'consent', v_consent, 'in_stock', v_stock);
END
$function$;
ALTER FUNCTION public.record_inquiry(jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.record_inquiry(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_inquiry(jsonb) TO authenticated;

-- Owner only: confirm (consent with the inquiry as its evidence) or decline a member's SMS permission request.
CREATE OR REPLACE FUNCTION public.confirm_inquiry_consent(p_inquiry uuid, p_confirm boolean)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  q public.inquiries%ROWTYPE;
  v_state text;
BEGIN
  IF app.current_seller_role() IS DISTINCT FROM 'owner' THEN
    RAISE EXCEPTION 'only the owner can record a consent' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO q FROM public.inquiries WHERE seller_id = v_seller AND id = p_inquiry AND consent_request = 'pending' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'no pending permission' USING ERRCODE = 'P0002'; END IF;
  v_state := 'declined';
  IF p_confirm THEN
    BEGIN
      PERFORM public.set_channel_consent(q.customer_id, 'sms', true,
        format('اجازه شفاهی در استعلام %s، ثبت %s، تأیید مالک', q.id, to_char(q.created_at AT TIME ZONE app.business_tz(), 'YYYY-MM-DD')));
      v_state := 'confirmed';
    EXCEPTION WHEN sqlstate 'P0002' THEN v_state := 'declined';
    END;
  END IF;
  UPDATE public.inquiries SET consent_request = v_state WHERE seller_id = v_seller AND id = p_inquiry;
  RETURN v_state;
END
$function$;
ALTER FUNCTION public.confirm_inquiry_consent(uuid, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.confirm_inquiry_consent(uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.confirm_inquiry_consent(uuid, boolean) TO authenticated;

-- Any member: the outcome changed (e.g. came back and bought, or said it is too expensive) or the manual follow-up
-- (a DM reply, a call) was done.
CREATE OR REPLACE FUNCTION public.update_inquiry(p_inquiry uuid, p_outcome text, p_followed_up boolean DEFAULT false)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  UPDATE public.inquiries
     SET outcome = coalesce(nullif(p_outcome, ''), outcome),
         status = CASE WHEN p_outcome = 'bought' AND status = 'open' THEN 'converted' ELSE status END,
         followed_up_at = CASE WHEN p_followed_up THEN coalesce(followed_up_at, now()) ELSE followed_up_at END
   WHERE seller_id = v_seller AND id = p_inquiry;
  IF NOT FOUND THEN RAISE EXCEPTION 'inquiry not found' USING ERRCODE = 'P0002'; END IF;
END
$function$;
ALTER FUNCTION public.update_inquiry(uuid, text, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.update_inquiry(uuid, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.update_inquiry(uuid, text, boolean) TO authenticated;

-- 2. inquiries of the signed-in seller in the p_days before p_as_of: conversion per channel and outcome (Wilson 95%
--    interval, 0085), and per product how often it was asked, asked while out of stock (lost demand) and called too
--    expensive (with the price quoted against today's price).
CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*, i.status = 'converted' AS conv
    FROM public.inquiries i
    WHERE i.created_at >= app.day_start(p_as_of - p_days) AND i.created_at < app.day_start(p_as_of)
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(*)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(*)::int, count(*) FILTER (WHERE conv)::int FROM q GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / n, 4), 'lo', round(app.wilson_lo(x, n), 4), 'hi', round(app.wilson_hi(x, n), 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a valid completed invoice of the person within 14 days of the inquiry, or recorded as bought; '
            'lost demand = asked while out of stock')
$function$;
REVOKE ALL ON FUNCTION public.inquiry_report(date, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.inquiry_report(date, integer) TO authenticated, app_definer;
CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام، %s که در %s سراغش را گرفته بودید اکنون موجود است. اگر خواستید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام، ممنون که درباره %s از %s پرسیدید. اگر سؤال دیگری دارید یا خواستید برایتان کنار بگذاریم، کافی است پاسخ دهید.', p_product, p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;
CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.cost_price))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  UPDATE public.inquiries iq SET status = 'converted', converted_invoice_id = b.inv,
         bought_asked_product = EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = b.inv
                                          AND it.product_id = iq.product_id)
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.created_at - interval '1 hour'
                          AND i.purchased_at < o.created_at + interval '14 days' AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.inquiries o WHERE o.seller_id = v_seller AND o.status = 'open' AND o.customer_id IS NOT NULL) b
   WHERE iq.seller_id = v_seller AND iq.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND created_at < app.day_start(p_as_of) - interval '30 days';
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.cost_price
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of))
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.cost_price
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;
CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;  v_left numeric;  bc record;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    -- best profit per toman first (free ones first); one that does not fit is skipped and the next ones still
    -- get their chance (a cumulative cut stopped at the first expensive one); never one without positive profit (0058)
    v_allowed := ARRAY[]::uuid[];  v_left := (v_budget ->> 'remaining')::numeric;
    FOR bc IN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    )
      SELECT cand.id, cand.np, greatest(cand.cost, 0) AS cost FROM cand
      ORDER BY (cand.cost <= 0) DESC, cand.np / nullif(cand.cost, 0) DESC NULLS LAST, cand.id
    LOOP
      IF coalesce(bc.np, 0) > 0 AND bc.cost <= v_left THEN
        v_allowed := v_allowed || bc.id;  v_left := v_left - bc.cost;
      ELSE
        v_over := v_over + 1;
      END IF;
    END LOOP;
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type IN ('cross_sell', 'replenishment', 'back_in_stock', 'inquiry_followup') THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'second_purchase', 'cross_sell', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' WHEN 'second_purchase' THEN 'یادآوری خرید دوم' WHEN 'replenishment' THEN 'یادآوری خرید دوباره' WHEN 'abandoned_cart' THEN 'یادآوری سبد خرید' WHEN 'back_in_stock' THEN 'خبر موجود شدن' WHEN 'inquiry_followup' THEN 'پیگیری استعلام'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' WHEN 'second_purchase' THEN 'onboarding' WHEN 'replenishment' THEN 'replenishment' WHEN 'abandoned_cart' THEN 'cart_recovery' WHEN 'back_in_stock' THEN 'inquiry_conversion' WHEN 'inquiry_followup' THEN 'inquiry_conversion' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming' WHEN 'replenishment' THEN 'friendly' WHEN 'abandoned_cart' THEN 'transparent' WHEN 'back_in_stock' THEN 'friendly' WHEN 'inquiry_followup' THEN 'friendly' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.inquiries)
      OR EXISTS (SELECT 1 FROM public.smart_suggestions WHERE suggestion_type IN ('back_in_stock', 'inquiry_followup'))
      OR EXISTS (SELECT 1 FROM public.campaigns WHERE objective = 'inquiry_conversion'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0087: inquiries, inquiry messages or inquiry campaigns exist (use --allow-data-loss)';
  END IF;
END $$;
DELETE FROM public.action_outcome_logs o USING public.smart_suggestions s
 WHERE o.seller_id = s.seller_id AND o.suggestion_id = s.id AND s.suggestion_type IN ('back_in_stock', 'inquiry_followup');
DELETE FROM public.smart_suggestions WHERE suggestion_type IN ('back_in_stock', 'inquiry_followup');
CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;
CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.cost_price))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of))
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type = 'abandoned_cart' AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.cost_price
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of))
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr),
    'second_purchase_gap', v_gap);
END
$function$;
CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;  v_left numeric;  bc record;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    -- best profit per toman first (free ones first); one that does not fit is skipped and the next ones still
    -- get their chance (a cumulative cut stopped at the first expensive one); never one without positive profit (0058)
    v_allowed := ARRAY[]::uuid[];  v_left := (v_budget ->> 'remaining')::numeric;
    FOR bc IN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    )
      SELECT cand.id, cand.np, greatest(cand.cost, 0) AS cost FROM cand
      ORDER BY (cand.cost <= 0) DESC, cand.np / nullif(cand.cost, 0) DESC NULLS LAST, cand.id
    LOOP
      IF coalesce(bc.np, 0) > 0 AND bc.cost <= v_left THEN
        v_allowed := v_allowed || bc.id;  v_left := v_left - bc.cost;
      ELSE
        v_over := v_over + 1;
      END IF;
    END LOOP;
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type IN ('cross_sell', 'replenishment') THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'second_purchase', 'cross_sell', 'replenishment', 'abandoned_cart', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد' WHEN 'second_purchase' THEN 'یادآوری خرید دوم' WHEN 'replenishment' THEN 'یادآوری خرید دوباره' WHEN 'abandoned_cart' THEN 'یادآوری سبد خرید'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' WHEN 'second_purchase' THEN 'onboarding' WHEN 'replenishment' THEN 'replenishment' WHEN 'abandoned_cart' THEN 'cart_recovery' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming' WHEN 'replenishment' THEN 'friendly' WHEN 'abandoned_cart' THEN 'transparent' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;
DROP FUNCTION IF EXISTS public.inquiry_report(date, integer);
DROP FUNCTION IF EXISTS public.update_inquiry(uuid, text, boolean);
DROP FUNCTION IF EXISTS public.confirm_inquiry_consent(uuid, boolean);
DROP FUNCTION IF EXISTS public.record_inquiry(jsonb);
DROP TABLE IF EXISTS public.inquiries;
ALTER TABLE public.smart_suggestions DROP CONSTRAINT smart_suggestions_suggestion_type_check;
ALTER TABLE public.smart_suggestions ADD CONSTRAINT smart_suggestions_suggestion_type_check CHECK (suggestion_type = ANY (ARRAY['winback'::text, 'reactivation'::text, 'vip_care'::text, 'welcome'::text, 'cross_sell'::text, 'dead_stock_clearance'::text, 'restock_alert'::text, 'no_action'::text, 'loyalty_upgrade'::text, 'referral_invite'::text, 'second_purchase'::text, 'replenishment'::text, 'abandoned_cart'::text]));
-- campaigns keep their history: with inquiry campaigns left (--allow-data-loss) the old check holds for new rows only
ALTER TABLE public.campaigns DROP CONSTRAINT campaigns_objective_check;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.campaigns WHERE objective = 'inquiry_conversion') THEN
    ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_objective_check CHECK (objective = ANY (ARRAY['winback'::text, 'cross_sell'::text, 'clearance'::text, 'retention'::text, 'onboarding'::text, 'replenishment'::text, 'cart_recovery'::text])) NOT VALID;
  ELSE
    ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_objective_check CHECK (objective = ANY (ARRAY['winback'::text, 'cross_sell'::text, 'clearance'::text, 'retention'::text, 'onboarding'::text, 'replenishment'::text, 'cart_recovery'::text]));
  END IF;
END $$;
