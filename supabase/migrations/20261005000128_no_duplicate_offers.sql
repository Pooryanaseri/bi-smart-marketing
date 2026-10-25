-- =============================================================================
-- 20261005000128_no_duplicate_offers
-- The two campaigns an owner prepares from the products page (new arrivals for
-- VIP customers, 0124; a discount for every VIP customer, 0125) are not
-- prepared twice: when the same one (same products, text, and for the offer
-- the same percent and days) already waits for the owner, the function returns
-- it with duplicate = true instead of adding a second card to «امروز».
-- Campaigns already decided are not matched: preparing it again after a
-- rejection is a new request. The offer's name says «مشتریان ویژه», not «VIP»
-- (plain Persian on the owner's pages).
-- Down: the previous definitions, verbatim.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.new_arrivals_campaign(p_product_ids uuid[], p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_names text[]; v_id uuid; r jsonb; v_msg text := btrim(coalesce(p_message, ''));
BEGIN
  IF app.current_seller_role() IS NULL THEN RAISE EXCEPTION 'no store' USING ERRCODE = '42501'; END IF;
  IF coalesce(cardinality(p_product_ids), 0) NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION 'یک تا ده کالا انتخاب کنید.' USING ERRCODE = '22023'; END IF;
  SELECT array_agg(p.name ORDER BY p.created_at DESC) INTO v_names FROM public.products p
   WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (p_product_ids);
  IF coalesce(cardinality(v_names), 0) <> cardinality(p_product_ids) THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  -- 0128: the same products and text already wait for the owner (a double tap, a second visit): that one, not a second
  SELECT c.id INTO v_id FROM public.campaigns c
   WHERE c.seller_id = v_seller AND c.objective = 'new_arrivals' AND c.status = 'pending_approval' AND c.message = v_msg
     AND (c.inclusion_rules -> 'product_ids') @> to_jsonb(p_product_ids) AND to_jsonb(p_product_ids) @> (c.inclusion_rules -> 'product_ids')
   ORDER BY c.created_at LIMIT 1;
  IF v_id IS NOT NULL THEN RETURN jsonb_build_object('campaign_id', v_id, 'status', 'pending_approval', 'duplicate', true); END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, 'کالاهای تازه برای مشتریان ویژه: ' || left(array_to_string(v_names, '، '), 120), 'new_arrivals',
          '{"segments": ["VIP"]}'::jsonb, jsonb_build_object('source', 'new_arrivals', 'product_ids', to_jsonb(p_product_ids)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'none', 'sms', 20, 7, 'net_profit')
  RETURNING id INTO v_id;
  -- submit adds the 'owner_review' trigger for this objective: it always waits for the owner (GR-07)
  r := public.submit_campaign(v_id);
  RETURN jsonb_build_object('campaign_id', v_id) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;

CREATE OR REPLACE FUNCTION public.vip_offer_create(p_pct numeric, p_product_ids uuid[], p_days integer, p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; v_id uuid; r jsonb; qt jsonb; v_ids uuid[];
  v_msg text := btrim(coalesce(p_message, '')); v_today date := (now() AT TIME ZONE 'Asia/Tehran')::date;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه تخفیف تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN s.max_discount_pct := 30; s.unproven_discount_uplift_pp := 5; END IF;
  IF p_pct IS NULL OR p_pct <= 0 OR p_pct > s.max_discount_pct THEN
    RAISE EXCEPTION 'درصد تخفیف باید بیشتر از صفر و حداکثر % باشد (سقف تنظیمات).', app.fa_number(s.max_discount_pct) USING ERRCODE = '22023';
  END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 30 THEN RAISE EXCEPTION 'مدت پیشنهاد ۱ تا ۳۰ روز است.' USING ERRCODE = '22023'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  v_ids := CASE WHEN cardinality(p_product_ids) > 0 THEN p_product_ids END;
  IF v_ids IS NOT NULL AND (cardinality(v_ids) > 50 OR (SELECT count(*) FROM public.products p WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (v_ids)) <> cardinality(v_ids)) THEN
    RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002';
  END IF;
  -- 0128: the same offer already waits for the owner (a double tap, a second visit): that one, not a second
  SELECT c.id INTO v_id FROM public.campaigns c
   WHERE c.seller_id = v_seller AND (c.inclusion_rules ->> 'offer_all_vip')::boolean IS TRUE AND c.status = 'pending_approval'
     AND c.incentive_discount_pct = p_pct AND c.attribution_window_days = p_days AND c.message = v_msg
     AND (c.inclusion_rules -> 'product_ids') @> coalesce(to_jsonb(v_ids), '[]'::jsonb) AND coalesce(to_jsonb(v_ids), '[]'::jsonb) @> (c.inclusion_rules -> 'product_ids')
   ORDER BY c.created_at LIMIT 1;
  IF v_id IS NOT NULL THEN
    RETURN jsonb_build_object('campaign_id', v_id, 'status', 'pending_approval', 'duplicate', true,
                              'quote', (SELECT c.risk -> 'vip_offer' FROM public.campaigns c WHERE c.id = v_id));
  END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                incentive_discount_pct, expected_uplift_pct, channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, format('تخفیف مشتریان ویژه: %s٪%s، %s روز', app.fa_number(p_pct), CASE WHEN v_ids IS NULL THEN ' همه کالاها' ELSE ' کالاهای منتخب' END, app.fa_number(p_days)),
          CASE WHEN v_ids IS NULL THEN 'retention' ELSE 'new_arrivals' END, '{"segments": ["VIP"]}'::jsonb,
          jsonb_build_object('offer_all_vip', true, 'source', 'vip_offer', 'product_ids', coalesce(to_jsonb(v_ids), '[]'::jsonb)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'discount', p_pct, s.unproven_discount_uplift_pp, 'sms', 20, p_days, 'net_profit')
  RETURNING id INTO v_id;
  r := public.submit_campaign(v_id);
  -- GR-06 on the whole offer: the VIPs who get it without a message are only cost (kept for the owner either way)
  qt := app.vip_offer_quote(v_seller, v_id, v_today);
  UPDATE public.campaigns SET risk = jsonb_set(coalesce(risk, '{}'), '{vip_offer}', qt) WHERE seller_id = v_seller AND id = v_id;
  IF (r ->> 'accepted')::boolean IS FALSE THEN
    UPDATE public.campaigns SET status = 'cancelled' WHERE seller_id = v_seller AND id = v_id AND status = 'draft';
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', r ->> 'reason', 'quote', qt);
  END IF;
  IF (qt ->> 'expected_delta_net_profit')::numeric <= 0 THEN
    UPDATE public.campaigns SET status = 'cancelled', decision_note = 'non_incremental_profit' WHERE seller_id = v_seller AND id = v_id;
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', 'non_incremental_profit', 'quote', qt);
  END IF;
  RETURN jsonb_build_object('campaign_id', v_id, 'quote', qt) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.new_arrivals_campaign(p_product_ids uuid[], p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_names text[]; v_id uuid; r jsonb; v_msg text := btrim(coalesce(p_message, ''));
BEGIN
  IF app.current_seller_role() IS NULL THEN RAISE EXCEPTION 'no store' USING ERRCODE = '42501'; END IF;
  IF coalesce(cardinality(p_product_ids), 0) NOT BETWEEN 1 AND 10 THEN RAISE EXCEPTION 'یک تا ده کالا انتخاب کنید.' USING ERRCODE = '22023'; END IF;
  SELECT array_agg(p.name ORDER BY p.created_at DESC) INTO v_names FROM public.products p
   WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (p_product_ids);
  IF coalesce(cardinality(v_names), 0) <> cardinality(p_product_ids) THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, 'کالاهای تازه برای مشتریان ویژه: ' || left(array_to_string(v_names, '، '), 120), 'new_arrivals',
          '{"segments": ["VIP"]}'::jsonb, jsonb_build_object('source', 'new_arrivals', 'product_ids', to_jsonb(p_product_ids)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'none', 'sms', 20, 7, 'net_profit')
  RETURNING id INTO v_id;
  -- submit adds the 'owner_review' trigger for this objective: it always waits for the owner (GR-07)
  r := public.submit_campaign(v_id);
  RETURN jsonb_build_object('campaign_id', v_id) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;

CREATE OR REPLACE FUNCTION public.vip_offer_create(p_pct numeric, p_product_ids uuid[], p_days integer, p_message text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; v_id uuid; r jsonb; qt jsonb; v_ids uuid[];
  v_msg text := btrim(coalesce(p_message, '')); v_today date := (now() AT TIME ZONE 'Asia/Tehran')::date;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه تخفیف تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN s.max_discount_pct := 30; s.unproven_discount_uplift_pp := 5; END IF;
  IF p_pct IS NULL OR p_pct <= 0 OR p_pct > s.max_discount_pct THEN
    RAISE EXCEPTION 'درصد تخفیف باید بیشتر از صفر و حداکثر % باشد (سقف تنظیمات).', app.fa_number(s.max_discount_pct) USING ERRCODE = '22023';
  END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 30 THEN RAISE EXCEPTION 'مدت پیشنهاد ۱ تا ۳۰ روز است.' USING ERRCODE = '22023'; END IF;
  IF length(v_msg) NOT BETWEEN 10 AND 600 THEN RAISE EXCEPTION 'متن پیام را بنویسید (۱۰ تا ۶۰۰ نویسه).' USING ERRCODE = '22023'; END IF;
  v_ids := CASE WHEN cardinality(p_product_ids) > 0 THEN p_product_ids END;
  IF v_ids IS NOT NULL AND (cardinality(v_ids) > 50 OR (SELECT count(*) FROM public.products p WHERE p.seller_id = v_seller AND p.is_active AND p.id = ANY (v_ids)) <> cardinality(v_ids)) THEN
    RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone, incentive_type,
                                incentive_discount_pct, expected_uplift_pct, channel, control_group_pct, attribution_window_days, success_kpi)
  VALUES (v_seller, format('پیشنهاد ویژه VIP: %s٪ تخفیف%s، %s روز', app.fa_number(p_pct), CASE WHEN v_ids IS NULL THEN ' همه کالاها' ELSE ' کالاهای منتخب' END, app.fa_number(p_days)),
          CASE WHEN v_ids IS NULL THEN 'retention' ELSE 'new_arrivals' END, '{"segments": ["VIP"]}'::jsonb,
          jsonb_build_object('offer_all_vip', true, 'source', 'vip_offer', 'product_ids', coalesce(to_jsonb(v_ids), '[]'::jsonb)),
          '{"recently_messaged_days": 7}'::jsonb, v_msg, 'exclusive', 'discount', p_pct, s.unproven_discount_uplift_pp, 'sms', 20, p_days, 'net_profit')
  RETURNING id INTO v_id;
  r := public.submit_campaign(v_id);
  -- GR-06 on the whole offer: the VIPs who get it without a message are only cost (kept for the owner either way)
  qt := app.vip_offer_quote(v_seller, v_id, v_today);
  UPDATE public.campaigns SET risk = jsonb_set(coalesce(risk, '{}'), '{vip_offer}', qt) WHERE seller_id = v_seller AND id = v_id;
  IF (r ->> 'accepted')::boolean IS FALSE THEN
    UPDATE public.campaigns SET status = 'cancelled' WHERE seller_id = v_seller AND id = v_id AND status = 'draft';
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', r ->> 'reason', 'quote', qt);
  END IF;
  IF (qt ->> 'expected_delta_net_profit')::numeric <= 0 THEN
    UPDATE public.campaigns SET status = 'cancelled', decision_note = 'non_incremental_profit' WHERE seller_id = v_seller AND id = v_id;
    RETURN jsonb_build_object('campaign_id', v_id, 'accepted', false, 'reason', 'non_incremental_profit', 'quote', qt);
  END IF;
  RETURN jsonb_build_object('campaign_id', v_id, 'quote', qt) || r || jsonb_build_object('status', (SELECT status FROM public.campaigns WHERE id = v_id));
END
$function$;
