-- +migrate Up
ALTER TABLE public.hub_pages ADD COLUMN window_days smallint NOT NULL DEFAULT 14 CHECK(window_days BETWEEN 1 AND 90);
GRANT INSERT(window_days) ON public.hub_pages TO authenticated;
ALTER TABLE public.storefront_requests ADD COLUMN touch_channel text;
CREATE INDEX inquiry_latest_contact ON public.inquiries(seller_id,customer_id,created_at DESC,id DESC);
-- Rank before filtering so a closed request cannot resurrect an earlier one.
CREATE VIEW public.v_acquisition_followup WITH (security_invoker=true) AS
WITH latest AS (
 SELECT DISTINCT ON (q.customer_id) q.id,q.customer_id,q.status,q.outcome,q.created_at,q.followed_up_at,
 count(*) over(partition by q.customer_id) interest
 FROM public.inquiries q WHERE q.customer_id IS NOT NULL AND q.seller_id=app.current_seller_id()
 ORDER BY q.customer_id,q.created_at DESC,q.id DESC
), contacts AS (
 SELECT l.*,coalesce(h.stage,'needs') stage,h.due scheduled,
 coalesce(h.due,(l.created_at at time zone app.business_tz())::date) due,
 greatest(l.followed_up_at,(select max(r.created_at) from public.acquisition_replies r
 where r.customer_id=l.customer_id and r.created_at>=l.created_at)) answered
 FROM latest l LEFT JOIN public.hub_contacts h ON h.inquiry_id=l.id
)
SELECT *,stage<>'lost' AND (answered IS NULL OR coalesce(scheduled>(answered at time zone app.business_tz())::date,false)) pending
FROM contacts WHERE status='open' AND outcome<>'bought';
GRANT SELECT ON public.v_acquisition_followup TO authenticated;

CREATE OR REPLACE FUNCTION public.storefront_request(p_code text, p_product uuid, p_phone text, p_name text, p_consent boolean, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.storefront_settings%ROWTYPE; v_phone text := app.normalize_phone(p_phone); v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), '');
  v_product uuid; v_cust uuid; v_stock boolean; v_inq uuid; v_consents boolean; landing public.hub_pages;
BEGIN
  IF v_phone IS NULL OR p_product IS NULL OR (p_ip_hash IS NOT NULL AND p_ip_hash !~ '^[0-9a-f]{64}$') THEN RETURN 'invalid'; END IF;
  SELECT x.* INTO f FROM public.storefront_settings x JOIN public.sellers s ON s.id = x.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND x.code = p_code AND x.enabled AND s.status = 'active';
  IF NOT FOUND THEN RETURN 'closed'; END IF;
  IF nullif(current_setting('app.hub_page',true),'') IS NOT NULL THEN
    SELECT * INTO landing FROM public.hub_pages WHERE seller_id=f.seller_id AND active AND id::text=current_setting('app.hub_page',true) FOR SHARE;
    IF NOT FOUND OR NOT EXISTS(SELECT FROM public.products p LEFT JOIN public.product_categories pc ON pc.id=p.category_id AND pc.seller_id=f.seller_id
      WHERE p.seller_id=f.seller_id AND p.id=p_product AND p.sale_price>0 AND (landing.category='' OR pc.name=landing.category)) THEN RETURN 'closed'; END IF;
    PERFORM set_config('app.storefront_channel',landing.channel,true);
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(f.seller_id::text||v_phone,0));
  SELECT id INTO v_product FROM public.products WHERE seller_id = f.seller_id AND id = p_product AND is_active;
  IF v_product IS NULL THEN RETURN 'invalid'; END IF;
  IF p_ip_hash IS NOT NULL
     AND (SELECT count(*) FROM public.storefront_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 10 THEN
    RETURN 'rate';
  END IF;

  SELECT id, consent_sms INTO v_cust, v_consents FROM public.customers
   WHERE seller_id = f.seller_id AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
  -- the same number for the same product within a day: one inquiry
  IF v_cust IS NOT NULL AND EXISTS (SELECT 1 FROM public.inquiries i JOIN public.storefront_requests r ON r.inquiry_id = i.id
                                     WHERE i.seller_id = f.seller_id AND i.customer_id = v_cust AND i.product_id = v_product
                                       AND r.hub_page IS NOT DISTINCT FROM landing.id
                                       AND i.status='open' AND i.outcome<>'bought' AND i.followed_up_at IS NULL
                                       AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=i.seller_id AND h.inquiry_id=i.id
                                         AND (h.stage='lost' OR h.due>(now() AT TIME ZONE app.business_tz())::date))
                                       AND i.created_at > now() - interval '1 day') THEN
    RETURN 'sent';
  END IF;
  IF v_cust IS NULL THEN
    INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, acquisition_source)
    VALUES (f.seller_id, 'W-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone,
    CASE WHEN current_setting('app.storefront_channel',true) IN ('instagram','telegram','paid_search','organic_search','marketplace','offline','other','direct','referral')
         THEN current_setting('app.storefront_channel',true) ELSE 'direct' END, 'ویترین آنلاین')
    RETURNING id, consent_sms INTO v_cust, v_consents;
  END IF;
  v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = f.seller_id AND e.product_id = v_product), 0) > 0;
  INSERT INTO public.inquiries (seller_id, customer_id, channel, product_id, asked, in_stock, outcome, note, status, consent_request)
  VALUES (f.seller_id, v_cust, 'website', v_product, 'availability', v_stock, 'thinking', coalesce('صفحه جذب · '||landing.title,'از ویترین آنلاین'), 'open',
          CASE WHEN coalesce(p_consent, false) AND NOT coalesce(v_consents, false) THEN 'pending' ELSE 'none' END)
  RETURNING id INTO v_inq;
  INSERT INTO public.storefront_requests (seller_id, inquiry_id, ip_hash,hub_page,touch_channel) VALUES (f.seller_id, v_inq, p_ip_hash,landing.id,
    coalesce(landing.channel,case when current_setting('app.storefront_channel',true) in ('instagram','telegram','paid_search','organic_search','marketplace','offline','other','direct','referral') then current_setting('app.storefront_channel',true) else 'direct' end));
  RETURN 'sent';
END
$function$;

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
         followed_up_at = CASE WHEN p_followed_up THEN now() ELSE followed_up_at END
   WHERE seller_id = v_seller AND id = p_inquiry;
  IF NOT FOUND THEN RAISE EXCEPTION 'inquiry not found' USING ERRCODE = 'P0002'; END IF;
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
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
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  -- Do not send an inquiry campaign the owner has declined or deferred, even when it was already queued.
  UPDATE public.campaign_logs l SET status='suppressed',suppression_reason='inquiry_paused'
  WHERE l.seller_id=v_seller AND (l.status='queued' OR (l.status='sending' AND l.next_attempt_at<=p_now)) AND EXISTS(
    SELECT FROM public.smart_suggestions x JOIN LATERAL (
      SELECT q.id,q.status,q.outcome,q.followed_up_at FROM public.inquiries q
      WHERE q.seller_id=x.seller_id AND q.customer_id=x.customer_id ORDER BY q.created_at DESC,q.id DESC LIMIT 1
    ) latest ON true LEFT JOIN public.hub_contacts h ON h.seller_id=x.seller_id AND h.inquiry_id=latest.id
    WHERE x.seller_id=v_seller AND x.customer_id=l.customer_id AND x.campaign_id=l.campaign_id
    AND x.suggestion_type IN ('inquiry_followup','inquiry_offer','back_in_stock')
    AND (latest.id::text IS DISTINCT FROM (x.reason_metadata_json#>>'{inquiry,id}') OR latest.status='converted' OR (latest.status='closed' AND x.suggestion_type<>'back_in_stock')
         OR latest.outcome='bought' OR latest.followed_up_at IS NOT NULL OR h.stage='lost' OR h.due>v_local::date));
  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key, l.variant
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(CASE WHEN cl.variant = 'b' THEN c.message_b ELSE c.message END,   -- 0082: the customer's text (A/B)
                 '{referral_code}', coalesce(cu.referral_code, '') ||
                 coalesce((SELECT E'\n'||current_setting('app.hub_origin',true)||'/g/'||g.code FROM public.gift_links g
                 WHERE g.seller_id=v_seller AND g.customer_id=cu.id AND g.kind='friend' AND g.active
                 AND current_setting('app.hub_origin',true) ~ '^https://[a-zA-Z0-9.-]+$' AND (app.gift_offer(g)->>'open')::boolean LIMIT 1),'')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.storefront_request(p_code text, p_product uuid, p_phone text, p_name text, p_consent boolean, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.storefront_settings%ROWTYPE; v_phone text := app.normalize_phone(p_phone); v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), '');
  v_product uuid; v_cust uuid; v_stock boolean; v_inq uuid; v_consents boolean; landing public.hub_pages;
BEGIN
  IF v_phone IS NULL OR p_product IS NULL OR (p_ip_hash IS NOT NULL AND p_ip_hash !~ '^[0-9a-f]{64}$') THEN RETURN 'invalid'; END IF;
  SELECT x.* INTO f FROM public.storefront_settings x JOIN public.sellers s ON s.id = x.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND x.code = p_code AND x.enabled AND s.status = 'active';
  IF NOT FOUND THEN RETURN 'closed'; END IF;
  IF nullif(current_setting('app.hub_page',true),'') IS NOT NULL THEN
    SELECT * INTO landing FROM public.hub_pages WHERE seller_id=f.seller_id AND active AND id::text=current_setting('app.hub_page',true) FOR SHARE;
    IF NOT FOUND OR NOT EXISTS(SELECT FROM public.products p LEFT JOIN public.product_categories pc ON pc.id=p.category_id AND pc.seller_id=f.seller_id
      WHERE p.seller_id=f.seller_id AND p.id=p_product AND p.sale_price>0 AND (landing.category='' OR pc.name=landing.category)) THEN RETURN 'closed'; END IF;
    PERFORM set_config('app.storefront_channel',landing.channel,true);
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(f.seller_id::text||v_phone,0));
  SELECT id INTO v_product FROM public.products WHERE seller_id = f.seller_id AND id = p_product AND is_active;
  IF v_product IS NULL THEN RETURN 'invalid'; END IF;
  IF p_ip_hash IS NOT NULL
     AND (SELECT count(*) FROM public.storefront_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 10 THEN
    RETURN 'rate';
  END IF;

  SELECT id, consent_sms INTO v_cust, v_consents FROM public.customers
   WHERE seller_id = f.seller_id AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
  -- the same number for the same product within a day: one inquiry
  IF v_cust IS NOT NULL AND EXISTS (SELECT 1 FROM public.inquiries i JOIN public.storefront_requests r ON r.inquiry_id = i.id
                                     WHERE i.seller_id = f.seller_id AND i.customer_id = v_cust AND i.product_id = v_product
                                       AND i.created_at > now() - interval '1 day') THEN
    RETURN 'sent';
  END IF;
  IF v_cust IS NULL THEN
    INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, acquisition_source)
    VALUES (f.seller_id, 'W-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone,
    CASE WHEN current_setting('app.storefront_channel',true) IN ('instagram','telegram','paid_search','organic_search','marketplace','offline','other','direct','referral')
         THEN current_setting('app.storefront_channel',true) ELSE 'direct' END, 'ویترین آنلاین')
    RETURNING id, consent_sms INTO v_cust, v_consents;
  END IF;
  v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = f.seller_id AND e.product_id = v_product), 0) > 0;
  INSERT INTO public.inquiries (seller_id, customer_id, channel, product_id, asked, in_stock, outcome, note, status, consent_request)
  VALUES (f.seller_id, v_cust, 'website', v_product, 'availability', v_stock, 'thinking', coalesce('صفحه جذب · '||landing.title,'از ویترین آنلاین'), 'open',
          CASE WHEN coalesce(p_consent, false) AND NOT coalesce(v_consents, false) THEN 'pending' ELSE 'none' END)
  RETURNING id INTO v_inq;
  INSERT INTO public.storefront_requests (seller_id, inquiry_id, ip_hash,hub_page) VALUES (f.seller_id, v_inq, p_ip_hash,landing.id);
  RETURN 'sent';
END
$function$;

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

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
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
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  -- Do not send an inquiry campaign the owner has declined or deferred, even when it was already queued.
  UPDATE public.campaign_logs l SET status='suppressed',suppression_reason='inquiry_paused'
  WHERE l.seller_id=v_seller AND l.status='queued' AND EXISTS(
    SELECT FROM public.smart_suggestions x JOIN public.hub_contacts h
    ON h.seller_id=x.seller_id AND h.inquiry_id::text=(x.reason_metadata_json#>>'{inquiry,id}')
    WHERE x.seller_id=v_seller AND x.customer_id=l.customer_id AND x.campaign_id=l.campaign_id
    AND x.suggestion_type IN ('inquiry_followup','inquiry_offer','back_in_stock')
    AND (h.stage='lost' OR h.due>v_local::date));
  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key, l.variant
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(CASE WHEN cl.variant = 'b' THEN c.message_b ELSE c.message END,   -- 0082: the customer's text (A/B)
                 '{referral_code}', coalesce(cu.referral_code, '') ||
                 coalesce((SELECT E'\n'||current_setting('app.hub_origin',true)||'/g/'||g.code FROM public.gift_links g
                 WHERE g.seller_id=v_seller AND g.customer_id=cu.id AND g.kind='friend' AND g.active
                 AND current_setting('app.hub_origin',true) ~ '^https://[a-zA-Z0-9.-]+$' AND (app.gift_offer(g)->>'open')::boolean LIMIT 1),'')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;

DROP VIEW public.v_acquisition_followup;
DROP INDEX public.inquiry_latest_contact;
ALTER TABLE public.storefront_requests DROP COLUMN touch_channel;
ALTER TABLE public.hub_pages DROP COLUMN window_days;
