-- +migrate Up
ALTER TABLE public.hub_deals ADD COLUMN settlement text CHECK(settlement IS NULL OR (settlement IN ('paid','late','pending') AND link IS NOT NULL));
GRANT UPDATE(settlement) ON public.hub_deals TO authenticated;
ALTER TABLE public.hub_rules ADD COLUMN contact_cost integer NOT NULL DEFAULT 0 CHECK(contact_cost>=0);
GRANT INSERT(contact_cost),UPDATE(contact_cost) ON public.hub_rules TO authenticated;
ALTER TABLE public.hub_directory ADD COLUMN audience text NOT NULL DEFAULT '' CHECK(length(audience)<=90),
 ADD COLUMN capacity int CHECK(capacity BETWEEN 0 AND 100000),
 ADD COLUMN lat numeric(5,2) CHECK(lat BETWEEN -90 AND 90),
 ADD COLUMN lng numeric(5,2) CHECK(lng BETWEEN -180 AND 180), ADD CONSTRAINT hub_pair_coords CHECK((lat IS NULL)=(lng IS NULL));
GRANT INSERT(audience,capacity,lat,lng),UPDATE(audience,capacity,lat,lng) ON public.hub_directory TO authenticated;
ALTER TABLE public.hub_pages ADD COLUMN alternate text CHECK(length(btrim(alternate)) BETWEEN 3 AND 90 AND btrim(alternate)<>btrim(title));
GRANT INSERT(alternate) ON public.hub_pages TO authenticated;

CREATE TABLE public.hub_visits(
 seller_id uuid NOT NULL REFERENCES public.sellers(id), page uuid NOT NULL REFERENCES public.hub_pages(id),
 token uuid NOT NULL, arm text NOT NULL CHECK(arm IN ('a','b')), started timestamptz NOT NULL DEFAULT now(),
 opened boolean NOT NULL DEFAULT false, inquiry_id uuid UNIQUE REFERENCES public.inquiries(id) ON DELETE SET NULL,
 source_key text NOT NULL, PRIMARY KEY(page,token));
CREATE INDEX hub_visits_rate ON public.hub_visits(seller_id,source_key,started);
ALTER TABLE public.hub_visits ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.hub_visits FROM PUBLIC,anon,authenticated,app_public_actions,app_worker,app_definer;
GRANT SELECT(seller_id,page,arm,started,opened,inquiry_id) ON public.hub_visits TO authenticated;
CREATE POLICY hub_metrics ON public.hub_visits FOR SELECT TO authenticated USING(seller_id=app.current_seller_id() AND app.claimed_membership_role()='owner');
CREATE TRIGGER hub_visits_guard BEFORE INSERT OR UPDATE OR DELETE ON public.hub_visits FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();

-- Anonymous write only, pinned to an enabled storefront and a live page. No contact data.
CREATE OR REPLACE FUNCTION public.hub_visit(p_code text,p_page uuid,p_token uuid,p_form boolean,p_key text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid; alt boolean; k text;
BEGIN
 IF p_token IS NULL OR p_key IS NULL OR p_key !~ '^[a-f0-9]{64}$' THEN RETURN; END IF;
 SELECT h.seller_id,h.alternate IS NOT NULL INTO sid,alt FROM public.hub_pages h
 JOIN public.storefront_settings f ON f.seller_id=h.seller_id AND f.enabled
 JOIN public.sellers s ON s.id=h.seller_id AND s.status='active'
 WHERE h.active AND h.id=p_page AND f.code=p_code;
 IF NOT FOUND THEN RETURN; END IF;
 k:=md5(sid::text||current_date::text||p_key);
 PERFORM pg_advisory_xact_lock(hashtextextended(k,0));
 IF (SELECT count(*) FROM public.hub_visits WHERE seller_id=sid AND source_key=k AND started>now()-interval '1 hour')>=120 THEN RETURN; END IF;
 INSERT INTO public.hub_visits(seller_id,page,token,arm,opened,source_key)
 VALUES(sid,p_page,p_token,CASE WHEN alt AND left(p_token::text,1)>='8' THEN 'b' ELSE 'a' END,coalesce(p_form,false),k)
 ON CONFLICT(page,token) DO UPDATE SET opened=true WHERE excluded.opened AND NOT hub_visits.opened;
END $$;
REVOKE ALL ON FUNCTION public.hub_visit(text,uuid,uuid,boolean,text) FROM PUBLIC,anon,authenticated,app_worker,app_definer;
GRANT EXECUTE ON FUNCTION public.hub_visit(text,uuid,uuid,boolean,text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.storefront_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('landing',(SELECT jsonb_build_object('id',h.id,'title',h.title,'alternate',h.alternate,'detail',h.detail,'category',h.category,'tool',h.tool,'theme',h.theme,'channel',h.channel)
 FROM public.hub_pages h WHERE h.seller_id=s.id AND h.active AND h.id::text=current_setting('app.hub_page',true)), 'store', s.name, 'bale', f.bale_username, 'ref', s.ref_code,   -- ref: the store's own invite code (0138), for the footer
    'products', coalesce((SELECT jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'price', p.sale_price, 'category', pc.name,
                                  'in_stock', coalesce(st.qty, 0) > 0) ORDER BY pc.name NULLS LAST, p.name)
                            FROM (SELECT * FROM public.products WHERE seller_id = s.id AND is_active AND sale_price > 0 ORDER BY name LIMIT 300) p
                            LEFT JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
                            LEFT JOIN LATERAL (SELECT sum(e.quantity) AS qty FROM public.inventory_events e
                                                WHERE e.seller_id = p.seller_id AND e.product_id = p.id) st ON true), '[]'))
    FROM public.storefront_settings f JOIN public.sellers s ON s.id = f.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.enabled AND s.status = 'active'
$function$;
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
  IF landing.id IS NOT NULL AND nullif(current_setting('app.hub_token',true),'') IS NOT NULL THEN
    UPDATE public.hub_visits SET opened=true,inquiry_id=v_inq
     WHERE page=landing.id AND seller_id=f.seller_id AND token=current_setting('app.hub_token',true)::uuid
       AND inquiry_id IS NULL AND started>now()-interval '24 hours';
  END IF;
  RETURN 'sent';
END
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.storefront_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('landing',(SELECT jsonb_build_object('id',h.id,'title',h.title,'detail',h.detail,'category',h.category,'tool',h.tool,'theme',h.theme,'channel',h.channel)
 FROM public.hub_pages h WHERE h.seller_id=s.id AND h.active AND h.id::text=current_setting('app.hub_page',true)), 'store', s.name, 'bale', f.bale_username, 'ref', s.ref_code,   -- ref: the store's own invite code (0138), for the footer
    'products', coalesce((SELECT jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'price', p.sale_price, 'category', pc.name,
                                  'in_stock', coalesce(st.qty, 0) > 0) ORDER BY pc.name NULLS LAST, p.name)
                            FROM (SELECT * FROM public.products WHERE seller_id = s.id AND is_active AND sale_price > 0 ORDER BY name LIMIT 300) p
                            LEFT JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
                            LEFT JOIN LATERAL (SELECT sum(e.quantity) AS qty FROM public.inventory_events e
                                                WHERE e.seller_id = p.seller_id AND e.product_id = p.id) st ON true), '[]'))
    FROM public.storefront_settings f JOIN public.sellers s ON s.id = f.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.enabled AND s.status = 'active'
$function$;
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

DROP FUNCTION public.hub_visit(text,uuid,uuid,boolean,text);
DROP TABLE public.hub_visits;
ALTER TABLE public.hub_pages DROP COLUMN alternate;
ALTER TABLE public.hub_directory DROP CONSTRAINT hub_pair_coords,DROP COLUMN audience,DROP COLUMN capacity,DROP COLUMN lat,DROP COLUMN lng;
ALTER TABLE public.hub_deals DROP COLUMN settlement;
ALTER TABLE public.hub_rules DROP COLUMN contact_cost;
