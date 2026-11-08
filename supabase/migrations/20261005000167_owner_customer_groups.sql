-- =============================================================================
-- 20261005000167_owner_customer_groups
-- The customer groups' boundaries are the store's own call: the owner sets
-- them in plain words on the customers page, sees how many customers each
-- group would get before saving, and the groups change at once (not only
-- after the next nightly run).
-- - public.customer_groups(at_risk, churned, f_high, new_max, top_pct, save):
--   any member may preview (counts per group now and with the new boundaries,
--   on the latest nightly snapshot); only the owner saves. Saving writes
--   analytics_settings (audited by its trigger; r_recent_days kept <= at_risk)
--   and regroups the latest snapshot with the same first-match rule as
--   public.customer_rfm (0166), the evidence naming the boundaries (GR-09).
--   Ranges: at risk 7..730 days, churned after at risk and <= 1095, frequent
--   from 2..50 purchases, new up to 1..10 purchases, top 5..50% by spend.
-- - app_definer may update a snapshot's segment, evidence and threshold.
-- Down: drops the function and that grant; settings the owner saved stay
--   (they are the owner's settings, audited), the next nightly run recomputes.
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;
GRANT UPDATE (segment, evidence, monetary_threshold) ON public.customer_metrics_daily TO app_definer;

CREATE OR REPLACE FUNCTION public.customer_groups(p_at_risk integer, p_churned integer, p_f_high integer, p_new_max integer,
                                                  p_top_pct integer, p_save boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_as_of  date;
  v_mp     numeric := 1 - p_top_pct / 100.0;
  v_mt     numeric;
  v_now    jsonb;
  v_new    jsonb;
BEGIN
  IF p_at_risk IS NULL OR p_at_risk NOT BETWEEN 7 AND 730 THEN
    RAISE EXCEPTION '«در حال رفتن» باید بین ۷ تا ۷۳۰ روز باشد.' USING ERRCODE = '22023';
  END IF;
  IF p_churned IS NULL OR p_churned <= p_at_risk OR p_churned > 1095 THEN
    RAISE EXCEPTION '«رفته» باید بیشتر از «در حال رفتن» و حداکثر ۱۰۹۵ روز باشد.' USING ERRCODE = '22023';
  END IF;
  IF p_f_high IS NULL OR p_f_high NOT BETWEEN 2 AND 50 THEN
    RAISE EXCEPTION 'تعداد خرید «مشتری ویژه» باید بین ۲ تا ۵۰ باشد.' USING ERRCODE = '22023';
  END IF;
  IF p_new_max IS NULL OR p_new_max NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION '«تازه‌وارد» باید بین ۱ تا ۱۰ خرید باشد.' USING ERRCODE = '22023';
  END IF;
  IF p_top_pct IS NULL OR p_top_pct NOT BETWEEN 5 AND 50 THEN
    RAISE EXCEPTION 'سهم «مشتری ویژه» از نظر مبلغ خرید باید بین ۵ تا ۵۰ درصد باشد.' USING ERRCODE = '22023';
  END IF;
  IF p_save AND coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'فقط مالک فروشگاه مرز گروه‌های مشتری را تعیین می‌کند.' USING ERRCODE = '42501';
  END IF;

  SELECT max(d.as_of) INTO v_as_of FROM public.customer_metrics_daily d WHERE d.seller_id = v_seller;
  SELECT percentile_cont(v_mp) WITHIN GROUP (ORDER BY d.monetary) FILTER (WHERE d.frequency > 0) INTO v_mt
    FROM public.customer_metrics_daily d WHERE d.seller_id = v_seller AND d.as_of = v_as_of;

  SELECT coalesce(jsonb_object_agg(seg, n), '{}'::jsonb) INTO v_now FROM (
    SELECT d.segment AS seg, count(*) AS n FROM public.customer_metrics_daily d
     WHERE d.seller_id = v_seller AND d.as_of = v_as_of GROUP BY d.segment) x;
  SELECT coalesce(jsonb_object_agg(seg, n), '{}'::jsonb) INTO v_new FROM (
    SELECT g.seg, count(*) AS n FROM (
      SELECT CASE WHEN d.recency_days >= p_churned THEN 'Churned' WHEN d.recency_days >= p_at_risk THEN 'At Risk'
                  WHEN d.frequency >= p_f_high AND d.monetary >= v_mt THEN 'VIP'
                  WHEN d.lifetime_orders <= p_new_max THEN 'New' ELSE 'Opportunity' END AS seg
        FROM public.customer_metrics_daily d WHERE d.seller_id = v_seller AND d.as_of = v_as_of) g GROUP BY g.seg) x;

  IF p_save THEN
    INSERT INTO public.analytics_settings (seller_id) VALUES (v_seller) ON CONFLICT (seller_id) DO NOTHING;
    UPDATE public.analytics_settings
       SET r_recent_days = least(r_recent_days, p_at_risk), r_at_risk_days = p_at_risk, r_churned_days = p_churned,
           f_high = p_f_high, new_max_orders = p_new_max, m_high_percentile = v_mp
     WHERE seller_id = v_seller;
    IF v_as_of IS NOT NULL THEN
      WITH g AS (
        SELECT d.customer_id,
               CASE WHEN d.recency_days >= p_churned THEN 'Churned' WHEN d.recency_days >= p_at_risk THEN 'At Risk'
                    WHEN d.frequency >= p_f_high AND d.monetary >= v_mt THEN 'VIP'
                    WHEN d.lifetime_orders <= p_new_max THEN 'New' ELSE 'Opportunity' END AS seg,
               CASE WHEN d.recency_days >= p_churned THEN format('Churned: %s days since the last purchase >= %s (the store''s churned boundary)', d.recency_days, p_churned)
                    WHEN d.recency_days >= p_at_risk THEN format('At Risk: %s days since the last purchase >= %s (the store''s at-risk boundary)', d.recency_days, p_at_risk)
                    WHEN d.frequency >= p_f_high AND d.monetary >= v_mt
                      THEN format('VIP: %s purchases in the window >= %s and %s >= %s (the store''s top %s%% by spend)', d.frequency, p_f_high, round(d.monetary), round(v_mt), p_top_pct)
                    WHEN d.lifetime_orders <= p_new_max THEN format('New: %s purchase(s) <= %s, still active', d.lifetime_orders, p_new_max)
                    ELSE format('Opportunity: active, %s purchases in the window and %s spent: not yet frequent and big', d.frequency, round(d.monetary)) END AS why
          FROM public.customer_metrics_daily d WHERE d.seller_id = v_seller AND d.as_of = v_as_of
      )
      UPDATE public.customer_metrics_daily d
         SET segment = g.seg, monetary_threshold = round(v_mt, 2),
             evidence = jsonb_set(jsonb_set(coalesce(d.evidence, '{}'::jsonb), '{segment}',
                          jsonb_build_object('name', g.seg, 'rule', format('R=%s F=%s M=%s → %s', d.r_score, d.f_score, d.m_score, g.why),
                                             'set_by', 'owner boundaries (0167)')),
                        '{thresholds}', coalesce(d.evidence -> 'thresholds', '{}'::jsonb) || jsonb_build_object(
                          'r_at_risk_days', p_at_risk, 'r_churned_days', p_churned, 'f_high', p_f_high,
                          'new_max_orders', p_new_max, 'm_high_threshold', round(v_mt, 2)))
        FROM g
       WHERE d.seller_id = v_seller AND d.as_of = v_as_of AND d.customer_id = g.customer_id;
    END IF;
  END IF;

  RETURN jsonb_build_object('as_of', v_as_of, 'saved', p_save, 'now', v_now, 'new', v_new,
    'values', jsonb_build_object('r_at_risk_days', p_at_risk, 'r_churned_days', p_churned, 'f_high', p_f_high,
                                 'new_max_orders', p_new_max, 'top_pct', p_top_pct, 'm_high_threshold', round(v_mt, 2)));
END
$function$;
ALTER FUNCTION public.customer_groups(integer, integer, integer, integer, integer, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.customer_groups(integer, integer, integer, integer, integer, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_groups(integer, integer, integer, integer, integer, boolean) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DROP FUNCTION IF EXISTS public.customer_groups(integer, integer, integer, integer, integer, boolean);
REVOKE UPDATE (segment, evidence, monetary_threshold) ON public.customer_metrics_daily FROM app_definer;
