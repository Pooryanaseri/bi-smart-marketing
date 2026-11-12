-- =============================================================================
-- 20261005000193_goal_speed
-- The goal assurance computations at 20k customers / 150k invoices:
-- - app.goal_history_growths: 123 ms (one query per 30-day bucket, up to 48;
--   run once per horizon on every goal page) -> one grouped pass; the same
--   buckets and windows.
-- - public.goal_execution: the profit so far recomputed from the period's start
--   for every day (grows with the square of the days) -> the period's profit
--   per day once and a running total; the same result. (Days are the business
--   time zone's, as app.day_start draws them.)
-- Down: the 0189 / 0190 bodies back.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION app.goal_history_growths(p_as_of date, p_months integer)
 RETURNS numeric[]
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_first timestamptz; v_n integer; v_bounds timestamptz[]; b numeric[]; s integer; run numeric; tot numeric; out numeric[] := '{}';
BEGIN
  SELECT min(i.purchased_at) INTO v_first FROM public.v_valid_invoices i WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of + 1);
  IF v_first IS NULL THEN RETURN out; END IF;
  v_n := least(48, floor(extract(epoch FROM app.day_start(p_as_of + 1) - v_first) / 86400 / 30)::integer);
  IF v_n < 1 THEN RETURN out; END IF;
  -- 0193: the same bucket edges as 0189 (app.day_start of each edge day), drawn once; every invoice put in its bucket
  -- in one pass (was one query per bucket). Edge k (1..v_n+1) = the start of bucket k, the last one the end.
  SELECT array_agg(app.day_start(p_as_of + 1 - (v_n - k + 1) * 30) ORDER BY k) INTO v_bounds FROM generate_series(1, v_n + 1) k;
  SELECT array_agg(coalesce(t.p, 0) ORDER BY k.k) INTO b
    FROM generate_series(1, v_n) k(k)
    LEFT JOIN (
      SELECT width_bucket(i.purchased_at, v_bounds) AS k, sum(i.net_profit) AS p
        FROM public.v_valid_invoices i
       WHERE i.status = 'completed' AND i.purchased_at >= v_bounds[1] AND i.purchased_at < v_bounds[v_n + 1]
       GROUP BY 1) t ON t.k = k.k;
  FOR s IN 4..(v_n - p_months + 1) LOOP
    run := (b[s - 3] + b[s - 2] + b[s - 1]) / 3 * p_months;
    IF run > 0 THEN
      SELECT sum(x) INTO tot FROM unnest(b[s:s + p_months - 1]) x;
      out := out || (tot / run - 1);
    END IF;
  END LOOP;
  RETURN (SELECT coalesce(array_agg(x ORDER BY x), '{}') FROM unnest(out) x);
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_execution(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE g public.profit_goals%ROWTYPE; v_behind integer; v_acted integer; v_wait integer;
BEGIN
  SELECT pg.* INTO g FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NULL THEN RETURN NULL; END IF;
  -- 0193: the period's profit per day once, then a running total (was a sum from the start for every day)
  WITH per AS (
    SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(i.net_profit) AS p FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of)
     GROUP BY 1
  ), run AS (
    SELECT d.day::date AS day, sum(coalesce(per.p, 0)) OVER (ORDER BY d.day) AS actual
      FROM generate_series(g.month_start, p_as_of - 1, interval '1 day') d(day) LEFT JOIN per ON per.day = d.day::date
  ),
  c AS (
    SELECT r.day, r.actual, g.target_profit * 1.1 * (r.day - g.month_start + 1) / (g.month_end - g.month_start + 1) AS line
      FROM run r WHERE r.day >= g.month_start + 6)
  SELECT count(*) FILTER (WHERE c.actual < 0.97 * c.line),
         count(*) FILTER (WHERE c.actual < 0.97 * c.line AND EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.task_key = 'goal_behind' AND l.period = c.day))
    INTO v_behind, v_acted FROM c;
  SELECT (SELECT count(*) FROM public.campaigns x WHERE x.requires_approval AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(p_as_of + 1)
            AND coalesce(x.approved_at, CASE WHEN x.status NOT IN ('draft', 'pending_approval') THEN x.updated_at END, now()) - x.created_at > interval '1 day')
       + (SELECT count(*) FROM public.smart_suggestions x WHERE x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(p_as_of + 1)
            AND coalesce(x.approved_at, CASE WHEN x.status <> 'pending_approval' THEN x.updated_at END, now()) - x.created_at > interval '1 day')
       + (SELECT count(*) FROM public.bundle_offers x WHERE x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(p_as_of + 1)
            AND coalesce(x.decided_at, now()) - x.created_at > interval '1 day')
    INTO v_wait;
  RETURN jsonb_build_object('goal_id', g.id, 'behind_days', v_behind, 'acted_days', v_acted,
    'rate', CASE WHEN v_behind > 0 THEN round(v_acted::numeric / v_behind, 3) END, 'decisions_late', v_wait,
    'rule', 'days from the 7th of the goal under 97% of the internal line (goal × 1.1 × time); acted = the recovery task was done that day; late = a decision waited over a day');
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.goal_history_growths(p_as_of date, p_months integer)
 RETURNS numeric[]
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_first timestamptz; v_n integer; b numeric[] := '{}'; k integer; s integer; run numeric; tot numeric; out numeric[] := '{}';
BEGIN
  SELECT min(i.purchased_at) INTO v_first FROM public.v_valid_invoices i WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of + 1);
  IF v_first IS NULL THEN RETURN out; END IF;
  v_n := least(48, floor(extract(epoch FROM app.day_start(p_as_of + 1) - v_first) / 86400 / 30)::integer);
  -- buckets oldest first: bucket k (1..v_n) ends (v_n - k) × 30 days before as_of
  FOR k IN 1..v_n LOOP
    SELECT coalesce(sum(i.net_profit), 0) INTO tot FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of + 1 - (v_n - k + 1) * 30)
       AND i.purchased_at < app.day_start(p_as_of + 1 - (v_n - k) * 30);
    b := b || tot;
  END LOOP;
  FOR s IN 4..(v_n - p_months + 1) LOOP
    run := (b[s - 3] + b[s - 2] + b[s - 1]) / 3 * p_months;
    IF run > 0 THEN
      SELECT sum(x) INTO tot FROM unnest(b[s:s + p_months - 1]) x;
      out := out || (tot / run - 1);
    END IF;
  END LOOP;
  RETURN (SELECT coalesce(array_agg(x ORDER BY x), '{}') FROM unnest(out) x);
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_execution(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE g public.profit_goals%ROWTYPE; v_behind integer; v_acted integer; v_wait integer;
BEGIN
  SELECT pg.* INTO g FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NULL THEN RETURN NULL; END IF;
  WITH d AS (SELECT day::date AS day FROM generate_series(g.month_start + 6, p_as_of - 1, interval '1 day') day),
  c AS (
    SELECT d.day, (SELECT coalesce(sum(i.net_profit), 0) FROM public.v_valid_invoices i WHERE i.status = 'completed'
                    AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(d.day + 1)) AS actual,
           g.target_profit * 1.1 * (d.day - g.month_start + 1) / (g.month_end - g.month_start + 1) AS line
      FROM d)
  SELECT count(*) FILTER (WHERE c.actual < 0.97 * c.line),
         count(*) FILTER (WHERE c.actual < 0.97 * c.line AND EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.task_key = 'goal_behind' AND l.period = c.day))
    INTO v_behind, v_acted FROM c;
  SELECT (SELECT count(*) FROM public.campaigns x WHERE x.requires_approval AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(p_as_of + 1)
            AND coalesce(x.approved_at, CASE WHEN x.status NOT IN ('draft', 'pending_approval') THEN x.updated_at END, now()) - x.created_at > interval '1 day')
       + (SELECT count(*) FROM public.smart_suggestions x WHERE x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(p_as_of + 1)
            AND coalesce(x.approved_at, CASE WHEN x.status <> 'pending_approval' THEN x.updated_at END, now()) - x.created_at > interval '1 day')
       + (SELECT count(*) FROM public.bundle_offers x WHERE x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(p_as_of + 1)
            AND coalesce(x.decided_at, now()) - x.created_at > interval '1 day')
    INTO v_wait;
  RETURN jsonb_build_object('goal_id', g.id, 'behind_days', v_behind, 'acted_days', v_acted,
    'rate', CASE WHEN v_behind > 0 THEN round(v_acted::numeric / v_behind, 3) END, 'decisions_late', v_wait,
    'rule', 'days from the 7th of the goal under 97% of the internal line (goal × 1.1 × time); acted = the recovery task was done that day; late = a decision waited over a day');
END
$function$;
