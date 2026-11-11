-- =============================================================================
-- 20261005000191_recovery_brief
-- The recovery quota in the owner's morning message: when the running goal's
-- profit is under 97% of the internal line (goal × 1.1 × time, from the 7th
-- day; 0190), the daily amount needed from today against the average so far,
-- and the two tools with the most profit a month (the owner's latest goal plan,
-- goal_levers_cache), each with what it brings a day.
-- - public.goal_recovery_brief(as_of): NULL when on the line; the nightly
--   notify job (app_worker) reads it as app_definer.
-- Down: dropped.
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

CREATE FUNCTION public.goal_recovery_brief(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); g public.profit_goals%ROWTYPE; v_actual numeric; v_line numeric; v_tools jsonb;
BEGIN
  SELECT pg.* INTO g FROM public.profit_goals pg
   WHERE pg.seller_id = v_seller AND pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NULL OR p_as_of - g.month_start < 6 THEN RETURN NULL; END IF;
  SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
   WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of + 1);
  v_line := g.target_profit * 1.1 * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
  IF v_line <= 0 OR v_actual >= 0.97 * v_line THEN RETURN NULL; END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('key', x.key, 'per_day', x.per_day) ORDER BY x.per_day DESC), '[]') INTO v_tools
    FROM (SELECT l ->> 'key' AS key, round(coalesce((l ->> 'counted_monthly')::numeric, (l ->> 'monthly')::numeric) / 30) AS per_day
            FROM (SELECT c.levers FROM public.goal_levers_cache c WHERE c.seller_id = v_seller AND c.role = 'owner' ORDER BY c.computed_at DESC LIMIT 1) z,
                 jsonb_array_elements(z.levers -> 'levers') l
           WHERE coalesce((l ->> 'counted_monthly')::numeric, (l ->> 'monthly')::numeric) > 0
           ORDER BY 2 DESC LIMIT 2) x;
  RETURN jsonb_build_object('actual', round(v_actual), 'line', round(v_line), 'pct', round(v_actual / v_line * 100),
    'needed_per_day', round(greatest(g.target_profit * 1.1 - v_actual, 0) / greatest(g.month_end - p_as_of, 1)),
    'avg_per_day', round(v_actual / greatest(p_as_of - g.month_start + 1, 1)), 'tools', v_tools,
    'rule', 'under 97% of goal × 1.1 × time from the 7th day; needed = (goal × 1.1 − so far) ÷ days left; tools: the owner''s latest plan, most profit a month');
END
$function$;
ALTER FUNCTION public.goal_recovery_brief(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.goal_recovery_brief(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_recovery_brief(date) TO authenticated, app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DROP FUNCTION IF EXISTS public.goal_recovery_brief(date);
