-- =============================================================================
-- 20261005000157_industry_kits
-- Seven kinds of store were too few: a jeweller, a pharmacy and a pet shop all
-- answered «سایر» and got a fashion shop's thresholds. Now 24 kinds, each with
-- its own starting point (the app's side of each kind, menu and wording, lives
-- in src/lib/industry-kits.mjs):
-- - business_profiles.industry_key accepts the new kinds.
-- - app.industry_default_cycle(industry): how often its customer buys again,
--   when the owner does not say (used by apply_business_profile).
-- - app.industry_preset: inventory and basket windows for every kind (fresh
--   food turns in days, jewellery and furniture in a year). An engineering
--   estimate as before; 0094 proposes the store's own values once it has data.
-- - app.suggestion_message: a few more wordings per kind. A pharmacy's
--   reminder never names the item (a medicine in a text message is health
--   data). Still only true facts, no number, no deadline (GR-05).
-- Down: back to the seven kinds, refused while a store uses one of the new
-- ones (its owner's answer is not rewritten silently); the 0093 functions back.
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.business_profiles DROP CONSTRAINT business_profiles_industry_check;
ALTER TABLE public.business_profiles ADD CONSTRAINT business_profiles_industry_check CHECK (industry_key IN (
  'fashion', 'kids', 'jewelry', 'optical', 'beauty', 'salon',
  'grocery', 'fresh', 'confectionery', 'cafe',
  'pharmacy', 'pet',
  'electronics', 'mobile', 'home', 'furniture', 'building', 'auto',
  'books', 'sports', 'flowers', 'handicraft',
  'wholesale', 'other'));

CREATE OR REPLACE FUNCTION app.industry_default_cycle(p_industry text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_industry IN ('grocery', 'fresh', 'cafe') THEN 'weekly'
    WHEN p_industry IN ('beauty', 'salon', 'confectionery', 'pharmacy', 'pet', 'wholesale', 'flowers') THEN 'monthly'
    WHEN p_industry IN ('mobile', 'sports', 'auto') THEN 'half_yearly'
    WHEN p_industry IN ('electronics', 'jewelry', 'optical', 'home', 'furniture', 'handicraft') THEN 'yearly'
    ELSE 'quarterly'                                   -- fashion, kids, books, building, other
  END
$function$;
COMMENT ON FUNCTION app.industry_default_cycle(text) IS 'how often a customer of this kind of store usually buys again (0157)';
GRANT EXECUTE ON FUNCTION app.industry_default_cycle(text) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION app.industry_preset(p_industry text, p_cycle text)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE p_cycle
      WHEN 'weekly'      THEN '{"r_recent_days": 14,  "r_at_risk_days": 30,  "r_churned_days": 60,  "rfm_window_days": 180,  "f_high": 12}'
      WHEN 'monthly'     THEN '{"r_recent_days": 30,  "r_at_risk_days": 60,  "r_churned_days": 120, "rfm_window_days": 365,  "f_high": 6}'
      WHEN 'quarterly'   THEN '{"r_recent_days": 45,  "r_at_risk_days": 90,  "r_churned_days": 180, "rfm_window_days": 365,  "f_high": 4}'
      WHEN 'half_yearly' THEN '{"r_recent_days": 90,  "r_at_risk_days": 180, "r_churned_days": 365, "rfm_window_days": 730,  "f_high": 3}'
      WHEN 'yearly'      THEN '{"r_recent_days": 180, "r_at_risk_days": 365, "r_churned_days": 730, "rfm_window_days": 1095, "f_high": 2}'
    END::jsonb
    || CASE
      WHEN p_industry IN ('grocery', 'cafe')
        THEN '{"dead_stock_days": 21,  "velocity_window_days": 14, "restock_cover_days": 7,  "mb_window_days": 90}'
      WHEN p_industry IN ('fresh', 'flowers')
        THEN '{"dead_stock_days": 7,   "velocity_window_days": 7,  "restock_cover_days": 3,  "mb_window_days": 60}'
      WHEN p_industry = 'confectionery'
        THEN '{"dead_stock_days": 30,  "velocity_window_days": 14, "restock_cover_days": 7,  "mb_window_days": 120}'
      WHEN p_industry IN ('beauty', 'pharmacy', 'pet', 'salon')
        THEN '{"dead_stock_days": 60,  "velocity_window_days": 30, "restock_cover_days": 14, "mb_window_days": 180}'
      WHEN p_industry IN ('electronics', 'mobile')
        THEN '{"dead_stock_days": 120, "velocity_window_days": 60, "restock_cover_days": 21, "mb_window_days": 365}'
      WHEN p_industry IN ('jewelry', 'furniture', 'home', 'handicraft', 'optical')
        THEN '{"dead_stock_days": 180, "velocity_window_days": 90, "restock_cover_days": 30, "mb_window_days": 365}'
      WHEN p_industry IN ('wholesale', 'building', 'auto')
        THEN '{"dead_stock_days": 120, "velocity_window_days": 60, "restock_cover_days": 21, "mb_window_days": 180}'
      ELSE   -- fashion, kids, books, sports, other
             '{"dead_stock_days": 90,  "velocity_window_days": 30, "restock_cover_days": 14, "mb_window_days": 180}'
    END::jsonb
$function$;
COMMENT ON FUNCTION app.industry_preset(text, text) IS 'starting analytics_settings for a kind of store (0093, 0157); an estimate until 0094 measures the store';

-- the default cycle now comes from app.industry_default_cycle; otherwise as 0093
CREATE OR REPLACE FUNCTION public.apply_business_profile(p_profile jsonb, p_apply_preset boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  v_industry text := p_profile ->> 'industry_key';
  v_cycle    text := p_profile ->> 'purchase_cycle';
  v_inv      boolean := coalesce((p_profile ->> 'has_inventory')::boolean, true);
  v_preset   jsonb;
  v_before   jsonb;
  v_after    jsonb;
  v_changes  jsonb := '[]'::jsonb;
  k          text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sets the business profile' USING ERRCODE = '42501';
  END IF;
  v_cycle := coalesce(v_cycle, app.industry_default_cycle(v_industry));
  INSERT INTO public.business_profiles (seller_id, industry_key, sales_channels, purchase_cycle, avg_ticket, has_inventory, customer_type, seasonal)
  VALUES (v_seller, v_industry,
          coalesce(ARRAY(SELECT jsonb_array_elements_text(p_profile -> 'sales_channels')), '{}'),
          v_cycle, (p_profile ->> 'avg_ticket')::numeric, v_inv,
          coalesce(p_profile ->> 'customer_type', 'consumer'), coalesce((p_profile ->> 'seasonal')::boolean, false))
  ON CONFLICT (seller_id) DO UPDATE
    SET industry_key = EXCLUDED.industry_key, sales_channels = EXCLUDED.sales_channels, purchase_cycle = EXCLUDED.purchase_cycle,
        avg_ticket = EXCLUDED.avg_ticket, has_inventory = EXCLUDED.has_inventory, customer_type = EXCLUDED.customer_type,
        seasonal = EXCLUDED.seasonal;

  IF p_apply_preset THEN
    v_preset := app.industry_preset(v_industry, v_cycle);
    IF NOT v_inv THEN v_preset := v_preset - 'dead_stock_days' - 'velocity_window_days' - 'restock_cover_days'; END IF;
    INSERT INTO public.analytics_settings (seller_id) VALUES (v_seller) ON CONFLICT (seller_id) DO NOTHING;
    SELECT to_jsonb(a) INTO v_before FROM public.analytics_settings a WHERE a.seller_id = v_seller;
    UPDATE public.analytics_settings a SET
      r_recent_days        = coalesce((v_preset ->> 'r_recent_days')::int, a.r_recent_days),
      r_at_risk_days       = coalesce((v_preset ->> 'r_at_risk_days')::int, a.r_at_risk_days),
      r_churned_days       = coalesce((v_preset ->> 'r_churned_days')::int, a.r_churned_days),
      rfm_window_days      = coalesce((v_preset ->> 'rfm_window_days')::int, a.rfm_window_days),
      f_high               = coalesce((v_preset ->> 'f_high')::int, a.f_high),
      dead_stock_days      = coalesce((v_preset ->> 'dead_stock_days')::int, a.dead_stock_days),
      velocity_window_days = coalesce((v_preset ->> 'velocity_window_days')::int, a.velocity_window_days),
      restock_cover_days   = coalesce((v_preset ->> 'restock_cover_days')::int, a.restock_cover_days),
      mb_window_days       = coalesce((v_preset ->> 'mb_window_days')::int, a.mb_window_days)
    WHERE a.seller_id = v_seller
    RETURNING to_jsonb(a) INTO v_after;
    FOR k IN SELECT jsonb_object_keys(v_preset) ORDER BY 1 LOOP
      IF v_before -> k IS DISTINCT FROM v_after -> k THEN
        v_changes := v_changes || jsonb_build_object('param', k, 'from', v_before -> k, 'to', v_after -> k);
      END IF;
    END LOOP;
    UPDATE public.business_profiles SET preset_applied_at = now() WHERE seller_id = v_seller;
  END IF;

  RETURN jsonb_build_object(
    'profile', (SELECT to_jsonb(p) - 'seller_id' FROM public.business_profiles p WHERE p.seller_id = v_seller),
    'preset', CASE WHEN p_apply_preset THEN v_preset END,
    'changes', v_changes);
END
$function$;

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH p AS (SELECT (SELECT b.industry_key FROM public.business_profiles b) AS industry,
                    (SELECT b.customer_type FROM public.business_profiles b) AS customer_type),
  m AS (
    SELECT coalesce(CASE
      -- a pharmacy never names the item: a medicine in a text message is health data
      WHEN p_type = 'replenishment' AND p.industry = 'pharmacy'
        THEN format('سلام، اگر برای تهیه دوباره اقلام همیشگی‌تان به %s نیاز داشتید، کافی است پاسخ دهید تا آماده کنیم.', p_store)
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry IN ('grocery', 'cafe', 'fresh', 'confectionery')
        THEN format('سلام، اگر وقت تهیه دوباره %s رسیده، کافی است پاسخ دهید تا سفارشتان را در %s آماده کنیم.', p_product, p_store)
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry = 'beauty'
        THEN format('سلام، اگر خواستید %s را دوباره از %s داشته باشید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry = 'pet'
        THEN format('سلام، اگر وقت تهیه دوباره %s برای همراه کوچکتان رسیده، کافی است پاسخ دهید تا در %s آماده کنیم.', p_product, p_store)
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry = 'salon'
        THEN format('سلام، اگر وقت نوبت بعدی %s رسیده، کافی است پاسخ دهید تا زمانش را در %s هماهنگ کنیم.', p_product, p_store)
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry IN ('auto', 'optical')
        THEN format('سلام، اگر وقت تعویض یا سرویس %s رسیده، کافی است پاسخ دهید تا در %s هماهنگ کنیم.', p_product, p_store)
      WHEN p_type = 'welcome' AND p.industry IN ('electronics', 'mobile', 'home')
        THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر در راه‌اندازی یا استفاده از خریدتان سؤالی داشتید، کافی است پاسخ دهید.', p_store)
      WHEN p_type = 'vip_care' AND p.industry IN ('fashion', 'kids')
        THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب سایز یا ست کردن خرید بعدی کمکی خواستید، در خدمتیم.', p_store)
      WHEN p_type = 'vip_care' AND p.industry IN ('jewelry', 'handicraft', 'flowers')
        THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب هدیه کمکی خواستید، در خدمتیم.', p_store)
      WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0 AND p.industry IN ('cafe', 'salon')
        THEN format('سلام، مدتی است در %s میزبان شما نبوده‌ایم. اگر از دفعه قبل نظری دارید، کافی است پاسخ دهید.', p_store)
    END, app.suggestion_message_base(p_type, p_step, p_store, p_product)) AS text, p.customer_type
    FROM p
  )
  SELECT CASE WHEN m.customer_type = 'business' AND left(m.text, 6) = 'سلام، '
              THEN 'همکار گرامی، ' || substr(m.text, 7) ELSE m.text END
  FROM m
$function$;
COMMENT ON FUNCTION app.suggestion_message(text, integer, text, text) IS 'message wording for the store''s kind (0093, 0157); app.suggestion_message_base for every other store';

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $down$ BEGIN
  IF EXISTS (SELECT 1 FROM public.business_profiles
              WHERE industry_key NOT IN ('fashion', 'grocery', 'beauty', 'electronics', 'cafe', 'wholesale', 'other')) THEN
    RAISE EXCEPTION 'stores use the kinds added in 0157; change their business profile first';
  END IF;
END $down$;

GRANT CREATE ON SCHEMA public TO app_definer;

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH p AS (SELECT (SELECT b.industry_key FROM public.business_profiles b) AS industry,
                    (SELECT b.customer_type FROM public.business_profiles b) AS customer_type),
  m AS (
    SELECT coalesce(CASE
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry IN ('grocery', 'cafe')
        THEN format('سلام، اگر وقت تهیه دوباره %s رسیده، کافی است پاسخ دهید تا سفارشتان را در %s آماده کنیم.', p_product, p_store)
      WHEN p_type = 'replenishment' AND p_product IS NOT NULL AND p.industry = 'beauty'
        THEN format('سلام، اگر خواستید %s را دوباره از %s داشته باشید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
      WHEN p_type = 'welcome' AND p.industry = 'electronics'
        THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر در راه‌اندازی یا استفاده از خریدتان سؤالی داشتید، کافی است پاسخ دهید.', p_store)
      WHEN p_type = 'vip_care' AND p.industry = 'fashion'
        THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب سایز یا ست کردن خرید بعدی کمکی خواستید، در خدمتیم.', p_store)
      WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0 AND p.industry = 'cafe'
        THEN format('سلام، مدتی است در %s میزبان شما نبوده‌ایم. اگر از دفعه قبل نظری دارید، کافی است پاسخ دهید.', p_store)
    END, app.suggestion_message_base(p_type, p_step, p_store, p_product)) AS text, p.customer_type
    FROM p
  )
  SELECT CASE WHEN m.customer_type = 'business' AND left(m.text, 6) = 'سلام، '
              THEN 'همکار گرامی، ' || substr(m.text, 7) ELSE m.text END
  FROM m
$function$;
COMMENT ON FUNCTION app.suggestion_message(text, integer, text, text) IS 'message wording for the store''s kind (0093); app.suggestion_message_base for every other store';

CREATE OR REPLACE FUNCTION public.apply_business_profile(p_profile jsonb, p_apply_preset boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  v_industry text := p_profile ->> 'industry_key';
  v_cycle    text := p_profile ->> 'purchase_cycle';
  v_inv      boolean := coalesce((p_profile ->> 'has_inventory')::boolean, true);
  v_preset   jsonb;
  v_before   jsonb;
  v_after    jsonb;
  v_changes  jsonb := '[]'::jsonb;
  k          text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner sets the business profile' USING ERRCODE = '42501';
  END IF;
  IF v_cycle IS NULL THEN
    v_cycle := CASE v_industry WHEN 'grocery' THEN 'weekly' WHEN 'cafe' THEN 'weekly' WHEN 'beauty' THEN 'monthly'
                               WHEN 'wholesale' THEN 'monthly' WHEN 'electronics' THEN 'yearly' ELSE 'quarterly' END;
  END IF;
  INSERT INTO public.business_profiles (seller_id, industry_key, sales_channels, purchase_cycle, avg_ticket, has_inventory, customer_type, seasonal)
  VALUES (v_seller, v_industry,
          coalesce(ARRAY(SELECT jsonb_array_elements_text(p_profile -> 'sales_channels')), '{}'),
          v_cycle, (p_profile ->> 'avg_ticket')::numeric, v_inv,
          coalesce(p_profile ->> 'customer_type', 'consumer'), coalesce((p_profile ->> 'seasonal')::boolean, false))
  ON CONFLICT (seller_id) DO UPDATE
    SET industry_key = EXCLUDED.industry_key, sales_channels = EXCLUDED.sales_channels, purchase_cycle = EXCLUDED.purchase_cycle,
        avg_ticket = EXCLUDED.avg_ticket, has_inventory = EXCLUDED.has_inventory, customer_type = EXCLUDED.customer_type,
        seasonal = EXCLUDED.seasonal;

  IF p_apply_preset THEN
    v_preset := app.industry_preset(v_industry, v_cycle);
    IF NOT v_inv THEN v_preset := v_preset - 'dead_stock_days' - 'velocity_window_days' - 'restock_cover_days'; END IF;
    INSERT INTO public.analytics_settings (seller_id) VALUES (v_seller) ON CONFLICT (seller_id) DO NOTHING;
    SELECT to_jsonb(a) INTO v_before FROM public.analytics_settings a WHERE a.seller_id = v_seller;
    UPDATE public.analytics_settings a SET
      r_recent_days        = coalesce((v_preset ->> 'r_recent_days')::int, a.r_recent_days),
      r_at_risk_days       = coalesce((v_preset ->> 'r_at_risk_days')::int, a.r_at_risk_days),
      r_churned_days       = coalesce((v_preset ->> 'r_churned_days')::int, a.r_churned_days),
      rfm_window_days      = coalesce((v_preset ->> 'rfm_window_days')::int, a.rfm_window_days),
      f_high               = coalesce((v_preset ->> 'f_high')::int, a.f_high),
      dead_stock_days      = coalesce((v_preset ->> 'dead_stock_days')::int, a.dead_stock_days),
      velocity_window_days = coalesce((v_preset ->> 'velocity_window_days')::int, a.velocity_window_days),
      restock_cover_days   = coalesce((v_preset ->> 'restock_cover_days')::int, a.restock_cover_days),
      mb_window_days       = coalesce((v_preset ->> 'mb_window_days')::int, a.mb_window_days)
    WHERE a.seller_id = v_seller
    RETURNING to_jsonb(a) INTO v_after;
    FOR k IN SELECT jsonb_object_keys(v_preset) ORDER BY 1 LOOP
      IF v_before -> k IS DISTINCT FROM v_after -> k THEN
        v_changes := v_changes || jsonb_build_object('param', k, 'from', v_before -> k, 'to', v_after -> k);
      END IF;
    END LOOP;
    UPDATE public.business_profiles SET preset_applied_at = now() WHERE seller_id = v_seller;
  END IF;

  RETURN jsonb_build_object(
    'profile', (SELECT to_jsonb(p) - 'seller_id' FROM public.business_profiles p WHERE p.seller_id = v_seller),
    'preset', CASE WHEN p_apply_preset THEN v_preset END,
    'changes', v_changes);
END
$function$;

CREATE OR REPLACE FUNCTION app.industry_preset(p_industry text, p_cycle text)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE p_cycle
      WHEN 'weekly'      THEN '{"r_recent_days": 14,  "r_at_risk_days": 30,  "r_churned_days": 60,  "rfm_window_days": 180,  "f_high": 12}'
      WHEN 'monthly'     THEN '{"r_recent_days": 30,  "r_at_risk_days": 60,  "r_churned_days": 120, "rfm_window_days": 365,  "f_high": 6}'
      WHEN 'quarterly'   THEN '{"r_recent_days": 45,  "r_at_risk_days": 90,  "r_churned_days": 180, "rfm_window_days": 365,  "f_high": 4}'
      WHEN 'half_yearly' THEN '{"r_recent_days": 90,  "r_at_risk_days": 180, "r_churned_days": 365, "rfm_window_days": 730,  "f_high": 3}'
      WHEN 'yearly'      THEN '{"r_recent_days": 180, "r_at_risk_days": 365, "r_churned_days": 730, "rfm_window_days": 1095, "f_high": 2}'
    END::jsonb
    || CASE p_industry
      WHEN 'fashion'     THEN '{"dead_stock_days": 90,  "velocity_window_days": 30, "restock_cover_days": 14, "mb_window_days": 180}'
      WHEN 'grocery'     THEN '{"dead_stock_days": 21,  "velocity_window_days": 14, "restock_cover_days": 7,  "mb_window_days": 90}'
      WHEN 'beauty'      THEN '{"dead_stock_days": 60,  "velocity_window_days": 30, "restock_cover_days": 14, "mb_window_days": 180}'
      WHEN 'electronics' THEN '{"dead_stock_days": 180, "velocity_window_days": 60, "restock_cover_days": 21, "mb_window_days": 365}'
      WHEN 'cafe'        THEN '{"dead_stock_days": 14,  "velocity_window_days": 14, "restock_cover_days": 7,  "mb_window_days": 90}'
      WHEN 'wholesale'   THEN '{"dead_stock_days": 120, "velocity_window_days": 60, "restock_cover_days": 21, "mb_window_days": 180}'
      WHEN 'other'       THEN '{"dead_stock_days": 90,  "velocity_window_days": 30, "restock_cover_days": 14, "mb_window_days": 180}'
    END::jsonb
$function$;
COMMENT ON FUNCTION app.industry_preset(text, text) IS 'starting analytics_settings for a kind of store (0093); an estimate until 0094 measures the store';

DROP FUNCTION IF EXISTS app.industry_default_cycle(text);

ALTER TABLE public.business_profiles DROP CONSTRAINT business_profiles_industry_check;
ALTER TABLE public.business_profiles ADD CONSTRAINT business_profiles_industry_check
  CHECK (industry_key IN ('fashion', 'grocery', 'beauty', 'electronics', 'cafe', 'wholesale', 'other'));

REVOKE CREATE ON SCHEMA public FROM app_definer;
