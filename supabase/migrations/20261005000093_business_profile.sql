-- =============================================================================
-- 20261005000093_business_profile
-- The same thresholds served every store: a grocery whose customers come back
-- weekly and an electronics shop whose customers come back in two years both
-- called a customer "churned" after 180 days without a purchase.
-- - business_profiles: one row per store, the owner's answers to seven
--   questions (industry, sales channels, how often a customer buys again,
--   average ticket, whether it holds stock, consumers or businesses, seasonal).
--   Readable by the store's staff (the menu follows it), written only through
--   apply_business_profile (owner only); audited.
-- - app.industry_preset(industry, cycle): the starting thresholds for that
--   kind of store (recency from the purchase cycle; inventory and basket
--   windows from the industry). An engineering estimate, not a measurement:
--   0094 proposes thresholds from the store's own data once it has enough.
-- - public.apply_business_profile(profile, apply_preset): saves the answers
--   and, when asked, writes the preset into analytics_settings (audited), and
--   returns every value it changed (from -> to) as evidence (GR-09).
-- - app.suggestion_message: industry-aware wording for a few message types,
--   and a formal greeting when the store sells to businesses. Still only true
--   facts, no number, no deadline (GR-05). Without a profile nothing changes.
-- Down: the profile table and the preset are dropped; analytics_settings keep
-- the values last written (they are the owner's settings, audited); messages
-- go back to the one wording for every store.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- 1. the owner's answers
CREATE TABLE public.business_profiles (
  seller_id       uuid PRIMARY KEY REFERENCES public.sellers (id),
  industry_key    text NOT NULL
    CONSTRAINT business_profiles_industry_check CHECK (industry_key IN ('fashion', 'grocery', 'beauty', 'electronics', 'cafe', 'wholesale', 'other')),
  sales_channels  text[] NOT NULL DEFAULT '{}'
    CONSTRAINT business_profiles_channels_check CHECK (sales_channels <@ ARRAY['in_store', 'social', 'website', 'phone', 'wholesale']::text[]),
  purchase_cycle  text NOT NULL
    CONSTRAINT business_profiles_cycle_check CHECK (purchase_cycle IN ('weekly', 'monthly', 'quarterly', 'half_yearly', 'yearly')),
  avg_ticket      numeric(14, 0) CONSTRAINT business_profiles_avg_ticket_check CHECK (avg_ticket > 0),
  has_inventory   boolean NOT NULL DEFAULT true,
  customer_type   text NOT NULL DEFAULT 'consumer'
    CONSTRAINT business_profiles_customer_type_check CHECK (customer_type IN ('consumer', 'business', 'both')),
  seasonal        boolean NOT NULL DEFAULT false,
  preset_applied_at timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.business_profiles IS 'what kind of store this is (0093): drives the starting thresholds, the menu and the message wording';
CREATE INDEX idx_business_profiles_seller_updated ON public.business_profiles (seller_id, updated_at);
ALTER TABLE public.business_profiles ENABLE ROW LEVEL SECURITY;
CREATE POLICY business_profiles_tenant_select ON public.business_profiles FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY business_profiles_definer_tenant ON public.business_profiles FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.business_profiles FROM anon, authenticated;
GRANT SELECT ON public.business_profiles TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.business_profiles TO app_definer;
CREATE TRIGGER business_profiles_enforce_seller_id BEFORE INSERT OR UPDATE ON public.business_profiles
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER business_profiles_touch_updated_at BEFORE UPDATE ON public.business_profiles
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER business_profiles_audit AFTER INSERT OR DELETE OR UPDATE ON public.business_profiles
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('business_profiles', 'seller_id',
    'industry_key,sales_channels,purchase_cycle,avg_ticket,has_inventory,customer_type,seasonal,preset_applied_at');

-- apply_business_profile writes the preset into the store's settings (the audit trigger records each change)
GRANT INSERT, UPDATE ON public.analytics_settings TO app_definer;

-- 2. starting thresholds for a kind of store. Recency follows how often a customer buys again; the inventory and basket
--    windows follow the industry (perishables turn in weeks, electronics in months). Keys are analytics_settings columns.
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
GRANT EXECUTE ON FUNCTION app.industry_preset(text, text) TO authenticated, app_definer;

-- 3. the owner saves the answers; with p_apply_preset the preset is written into analytics_settings.
--    Returns the profile and every changed setting {param, from, to} (evidence, GR-09). The store's
--    stock thresholds are left alone when it holds no stock.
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
ALTER FUNCTION public.apply_business_profile(jsonb, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.apply_business_profile(jsonb, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_business_profile(jsonb, boolean) TO authenticated;

-- 4. message wording for the kind of store: a few industry variants, and "همکار گرامی" instead of "سلام" for a store
--    that sells to businesses. The one wording for every store stays as app.suggestion_message_base.
ALTER FUNCTION app.suggestion_message(text, integer, text, text) RENAME TO suggestion_message_base;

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
GRANT EXECUTE ON FUNCTION app.suggestion_message(text, integer, text, text) TO app_definer;
COMMENT ON FUNCTION app.suggestion_message(text, integer, text, text) IS 'message wording for the store''s kind (0093); app.suggestion_message_base for every other store';

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS app.suggestion_message(text, integer, text, text);
ALTER FUNCTION app.suggestion_message_base(text, integer, text, text) RENAME TO suggestion_message;
DROP FUNCTION IF EXISTS public.apply_business_profile(jsonb, boolean);
DROP FUNCTION IF EXISTS app.industry_preset(text, text);
REVOKE INSERT, UPDATE ON public.analytics_settings FROM app_definer;
DROP TABLE IF EXISTS public.business_profiles;
