-- +migrate Up
-- Existing deals retain their original terms. New proposals carry an explicit gift limit.
ALTER TABLE public.hub_deals ADD COLUMN gift_limit integer CHECK(gift_limit BETWEEN 1 AND 100),
 ADD COLUMN placement text NOT NULL DEFAULT '' CHECK(length(placement)<=140),
 ADD COLUMN issued int NOT NULL DEFAULT 0 CHECK(issued>=0 AND (gift_limit IS NULL OR issued<=gift_limit));
ALTER TABLE public.hub_deals ALTER COLUMN gift_limit SET DEFAULT 5;
GRANT INSERT(gift_limit,placement) ON public.hub_deals TO authenticated;
CREATE UNIQUE INDEX hub_deal_link ON public.hub_deals(link) WHERE link IS NOT NULL;
ALTER TABLE public.hub_pages ADD COLUMN outlet text CHECK(length(btrim(outlet)) BETWEEN 2 AND 80),
 ADD COLUMN route text CHECK(route IN ('local','partner','community','social','search')),
 ADD COLUMN focus_product uuid, ADD CONSTRAINT hub_focus_fk FOREIGN KEY(seller_id,focus_product) REFERENCES public.products(seller_id,id) ON DELETE SET NULL (focus_product),
 ADD COLUMN brief text CHECK(length(brief)<=40),
 ADD COLUMN spend bigint CHECK(spend BETWEEN 0 AND 1000000000000),
 ADD COLUMN exposure integer CHECK(exposure BETWEEN 0 AND 100000000),
 ADD COLUMN posted_at timestamptz,
 ADD CONSTRAINT hub_route_pair CHECK ((route IS NULL)=(outlet IS NULL));
GRANT INSERT(outlet,route,brief,focus_product), UPDATE(spend,exposure,posted_at) ON public.hub_pages TO authenticated;
CREATE UNIQUE INDEX hub_trial_live ON public.hub_pages(seller_id,route,lower(btrim(outlet))) WHERE active AND route IS NOT NULL;

CREATE OR REPLACE FUNCTION public.hub_decide(deal uuid,accept boolean) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); d public.hub_deals; result jsonb; other_name text;
BEGIN
 IF app.current_seller_role() IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO d FROM public.hub_deals WHERE id=deal AND s IN (seller_id,partner) FOR UPDATE;
 IF NOT FOUND OR d.state='closed' THEN RETURN 'stale'; END IF;
 IF accept THEN
 IF d.partner<>s OR d.state<>'pending' THEN RETURN 'stale'; END IF;
 SELECT label INTO other_name FROM public.hub_directory WHERE seller_id=d.seller_id AND visible;
 IF other_name IS NULL OR NOT EXISTS(SELECT FROM public.hub_directory WHERE seller_id=s AND visible) THEN RETURN 'stale'; END IF;
 IF d.gift_limit IS NOT NULL AND (
   EXISTS(SELECT FROM public.hub_directory WHERE seller_id IN (s,d.seller_id) AND capacity<d.gift_limit)
   OR NOT coalesce((app.gift_gate(s,ceil(d.amount*100::numeric/(100-d.pct)))->>'ok')::boolean,false)
 ) THEN RETURN 'margin'; END IF;
 result:=public.create_partner_link(other_name,NULL,d.pct,d.amount,14,90);
 IF NOT (result->>'created')::boolean THEN RETURN 'margin'; END IF;
 UPDATE public.hub_deals SET state='active',link=(result->>'id')::uuid,code=result->>'code' WHERE id=deal;
 RETURN 'active';
 END IF;
 IF d.state='active' THEN
 IF d.partner<>s THEN RETURN 'stale'; END IF;
 PERFORM public.set_gift_link_active(d.link,false);
 END IF;
 UPDATE public.hub_deals SET state='closed' WHERE id=deal;
 RETURN 'closed';
END $$;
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
  IF p_link.partner_name IS NOT NULL AND EXISTS (
    SELECT FROM public.hub_deals d WHERE d.link=p_link.id AND d.partner=p_link.seller_id
      AND (d.state='closed' OR d.issued>=d.gift_limit)
  ) THEN RETURN jsonb_build_object('open', false, 'reason','closed'); END IF;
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
  -- Serialize the last slot with claim and closure; only a successful gift consumes it.
  IF l.partner_name IS NOT NULL THEN
    PERFORM 1 FROM public.hub_deals WHERE link=l.id AND partner=l.seller_id FOR UPDATE;
    SELECT * INTO l FROM public.gift_links WHERE code=p_code;
  END IF;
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
  IF v_status='gifted' AND l.partner_name IS NOT NULL THEN
    UPDATE public.hub_deals SET issued=issued+1 WHERE link=l.id AND partner=l.seller_id AND gift_limit IS NOT NULL;
  END IF;
  RETURN jsonb_build_object('status', v_status, 'store', v_store, 'amount', (v_offer ->> 'amount')::numeric, 'days', (v_offer ->> 'days')::integer,
                            'consent', v_consent, 'consent_pending', coalesce(p_consent, false) AND NOT v_consent);
END
$function$;
CREATE OR REPLACE FUNCTION public.storefront_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('landing',(SELECT jsonb_build_object('id',h.id,'title',h.title,'focus',h.focus_product,'alternate',h.alternate,'detail',h.detail,'category',h.category,'tool',h.tool,'theme',h.theme,'channel',h.channel)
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

-- +migrate Down
CREATE OR REPLACE FUNCTION public.hub_decide(deal uuid,accept boolean) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); d public.hub_deals; result jsonb; other_name text;
BEGIN
 IF app.current_seller_role() IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO d FROM public.hub_deals WHERE id=deal AND s IN (seller_id,partner) FOR UPDATE;
 IF NOT FOUND OR d.state='closed' THEN RETURN 'stale'; END IF;
 IF accept THEN
 IF d.partner<>s OR d.state<>'pending' THEN RETURN 'stale'; END IF;
 SELECT label INTO other_name FROM public.hub_directory WHERE seller_id=d.seller_id AND visible;
 IF other_name IS NULL OR NOT EXISTS(SELECT FROM public.hub_directory WHERE seller_id=s AND visible) THEN RETURN 'stale'; END IF;
 result:=public.create_partner_link(other_name,NULL,d.pct,d.amount,14,90);
 IF NOT (result->>'created')::boolean THEN RETURN 'margin'; END IF;
 UPDATE public.hub_deals SET state='active',link=(result->>'id')::uuid,code=result->>'code' WHERE id=deal;
 RETURN 'active';
 END IF;
 IF d.state='active' THEN
 IF d.partner<>s THEN RETURN 'stale'; END IF;
 PERFORM public.set_gift_link_active(d.link,false);
 END IF;
 UPDATE public.hub_deals SET state='closed' WHERE id=deal;
 RETURN 'closed';
END $$;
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

DROP INDEX public.hub_trial_live;
ALTER TABLE public.hub_pages DROP CONSTRAINT hub_focus_fk,DROP COLUMN focus_product,DROP CONSTRAINT hub_route_pair, DROP COLUMN outlet,DROP COLUMN route,DROP COLUMN brief,DROP COLUMN spend,DROP COLUMN exposure,DROP COLUMN posted_at;
DROP INDEX public.hub_deal_link;
ALTER TABLE public.hub_deals DROP COLUMN issued,DROP COLUMN placement,DROP COLUMN gift_limit;
