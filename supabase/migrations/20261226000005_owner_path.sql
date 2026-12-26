-- +migrate Up
ALTER TABLE public.hub_pages ADD COLUMN incentive uuid, ADD COLUMN max_rewards smallint,
 ADD COLUMN linked_cost boolean NOT NULL DEFAULT false, ADD COLUMN cost_plan uuid, ADD COLUMN occasion text CHECK(length(occasion)<=45),
 ADD CONSTRAINT route_incentive_fk FOREIGN KEY(seller_id,incentive) REFERENCES public.gift_links(seller_id,id),
 ADD CONSTRAINT route_cost_fk FOREIGN KEY(seller_id,cost_plan) REFERENCES public.acquisition_plans(seller_id,id),
 ADD CONSTRAINT route_cap CHECK ((incentive IS NULL AND max_rewards IS NULL) OR
 (route IS NOT NULL AND incentive IS NOT NULL AND max_rewards IS NOT NULL AND max_rewards BETWEEN 1 AND 100));
CREATE UNIQUE INDEX route_reward_link ON public.hub_pages(incentive) WHERE incentive IS NOT NULL;
CREATE INDEX route_cost_plan ON public.hub_pages(cost_plan) WHERE cost_plan IS NOT NULL;
GRANT INSERT(incentive,max_rewards,occasion), UPDATE(cost_plan,linked_cost) ON public.hub_pages TO authenticated;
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
  IF EXISTS (SELECT FROM public.hub_pages h WHERE h.incentive=p_link.id AND h.seller_id=p_link.seller_id
   AND (NOT h.active OR NOT EXISTS(SELECT FROM public.storefront_settings f WHERE f.seller_id=h.seller_id AND f.enabled)
   OR (SELECT count(*) FROM public.gift_claims g WHERE g.link_id=p_link.id AND g.status='gifted')>=h.max_rewards)) THEN
    RETURN jsonb_build_object('open',false,'reason','closed');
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
  -- Serialize all claimants on the route before rechecking the remaining slots.
  PERFORM 1 FROM public.hub_pages h WHERE h.incentive=l.id AND h.seller_id=l.seller_id FOR UPDATE;
  IF FOUND THEN SELECT * INTO l FROM public.gift_links WHERE code=p_code FOR SHARE; END IF;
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
            coalesce((select h.channel from public.hub_pages h where h.incentive=l.id and h.seller_id=l.seller_id),CASE WHEN l.kind = 'friend' THEN 'referral' WHEN l.channel = 'referral' THEN 'other' ELSE l.channel END),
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
  SELECT jsonb_build_object('landing',(SELECT jsonb_build_object('id',h.id,'title',h.title,'focus',h.focus_product,'reward',(
     SELECT jsonb_build_object('code',l.code,'amount',l.gift_amount,'days',l.gift_days)
     FROM public.gift_links l WHERE l.seller_id=h.seller_id AND l.id=h.incentive AND (app.gift_offer(l)->>'open')::boolean
   ),'alternate',h.alternate,'detail',h.detail,'category',h.category,'tool',h.tool,'theme',h.theme,'channel',h.channel)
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

CREATE OR REPLACE FUNCTION app.acquisition_by_channel(p_from date, p_to date)
RETURNS TABLE(channel text, new_customers integer, spend numeric, spend_entered numeric, referral_rewards numeric, customer_ids uuid[])
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH firsts AS (
    SELECT v.customer_id, min(v.purchased_at) AS first_at
    FROM public.v_valid_invoices v
    WHERE v.status = 'completed' AND v.customer_id IS NOT NULL AND v.purchased_at < app.day_start(p_to)
    GROUP BY v.customer_id
  ), news AS (
    SELECT coalesce(cu.acquisition_channel, CASE WHEN cu.referred_by_customer_id IS NOT NULL THEN 'referral' END, 'unknown') AS channel,
           f.customer_id
    FROM firsts f JOIN public.customers cu ON cu.id = f.customer_id
    WHERE f.first_at >= app.day_start(p_from)
  ), manual AS (
    SELECT s.channel,
           sum(s.amount * ((least(s.period_end, p_to - 1) - greatest(s.period_start, p_from) + 1)::numeric
                           / (s.period_end - s.period_start + 1))) AS amount
    FROM public.acquisition_spend s
    WHERE s.period_end >= p_from AND s.period_start < p_to
    GROUP BY s.channel
  ), entered AS (
    SELECT x.channel,sum(x.amount) amount FROM (
      SELECT * FROM manual UNION ALL
      SELECT h.channel, h.spend::numeric FROM public.hub_pages h
      WHERE h.linked_cost AND h.spend IS NOT NULL AND h.posted_at>=app.day_start(p_from) AND h.posted_at<app.day_start(p_to)
    ) x GROUP BY x.channel
  ), rewards AS (
    SELECT 'referral'::text AS channel,
           coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS amount
    FROM public.referral_logs rl
    WHERE rl.status <> 'rejected' AND rl.created_at >= app.day_start(p_from) AND rl.created_at < app.day_start(p_to)
  ), chans AS (
    SELECT n.channel FROM news n UNION SELECT e.channel FROM entered e UNION SELECT r.channel FROM rewards r WHERE r.amount > 0
  )
  SELECT c.channel,
         (SELECT count(*) FROM news n WHERE n.channel = c.channel)::integer,
         round(coalesce(e.amount, 0) + coalesce(r.amount, 0), 0), round(coalesce(e.amount, 0), 0), round(coalesce(r.amount, 0), 0),
         coalesce((SELECT array_agg(n.customer_id ORDER BY n.customer_id) FROM news n WHERE n.channel = c.channel), '{}')
  FROM chans c
  LEFT JOIN entered e ON e.channel = c.channel
  LEFT JOIN rewards r ON r.channel = c.channel
$$;

-- +migrate Down
DO $$ BEGIN IF EXISTS(SELECT FROM public.hub_pages WHERE linked_cost OR incentive IS NOT NULL OR cost_plan IS NOT NULL OR occasion IS NOT NULL) THEN
 RAISE EXCEPTION 'Cannot remove active incentive terms or campaign accounting'; END IF; END $$;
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

CREATE OR REPLACE FUNCTION app.acquisition_by_channel(p_from date, p_to date)
RETURNS TABLE(channel text, new_customers integer, spend numeric, spend_entered numeric, referral_rewards numeric, customer_ids uuid[])
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH firsts AS (
    SELECT v.customer_id, min(v.purchased_at) AS first_at
    FROM public.v_valid_invoices v
    WHERE v.status = 'completed' AND v.customer_id IS NOT NULL AND v.purchased_at < app.day_start(p_to)
    GROUP BY v.customer_id
  ), news AS (
    SELECT coalesce(cu.acquisition_channel, CASE WHEN cu.referred_by_customer_id IS NOT NULL THEN 'referral' END, 'unknown') AS channel,
           f.customer_id
    FROM firsts f JOIN public.customers cu ON cu.id = f.customer_id
    WHERE f.first_at >= app.day_start(p_from)
  ), entered AS (
    SELECT s.channel,
           sum(s.amount * ((least(s.period_end, p_to - 1) - greatest(s.period_start, p_from) + 1)::numeric
                           / (s.period_end - s.period_start + 1))) AS amount
    FROM public.acquisition_spend s
    WHERE s.period_end >= p_from AND s.period_start < p_to
    GROUP BY s.channel
  ), rewards AS (
    SELECT 'referral'::text AS channel,
           coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS amount
    FROM public.referral_logs rl
    WHERE rl.status <> 'rejected' AND rl.created_at >= app.day_start(p_from) AND rl.created_at < app.day_start(p_to)
  ), chans AS (
    SELECT n.channel FROM news n UNION SELECT e.channel FROM entered e UNION SELECT r.channel FROM rewards r WHERE r.amount > 0
  )
  SELECT c.channel,
         (SELECT count(*) FROM news n WHERE n.channel = c.channel)::integer,
         round(coalesce(e.amount, 0) + coalesce(r.amount, 0), 0), round(coalesce(e.amount, 0), 0), round(coalesce(r.amount, 0), 0),
         coalesce((SELECT array_agg(n.customer_id ORDER BY n.customer_id) FROM news n WHERE n.channel = c.channel), '{}')
  FROM chans c
  LEFT JOIN entered e ON e.channel = c.channel
  LEFT JOIN rewards r ON r.channel = c.channel
$$;

ALTER TABLE public.hub_pages DROP COLUMN linked_cost,DROP COLUMN incentive,DROP COLUMN max_rewards,DROP COLUMN cost_plan,DROP COLUMN occasion;
