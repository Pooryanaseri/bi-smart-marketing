-- =============================================================================
-- 20261005000189_committed_goal
-- «هدف تعهدی»: the goal the app stands behind, so that missing it is rare:
-- - app.goal_history_growths(as_of, months): every past window of the store
--   (30-day buckets since its first sale, valid completed invoices, GR-08) as
--   a goal's growth is measured — its net profit against the 90-day run rate
--   just before it × months — sorted.
-- - goal_period_proposal adds `committed` = the trend at the store's own
--   1-in-10 bad period (the growth 9 of 10 past windows of this length reached,
--   never above 0; 10% under the trend with fewer than 3 windows) + the tools
--   only as far as they cover the gap 1.5 times (capped like the proposal),
--   rounded down to 100,000, never above the proposal; with how many past
--   windows reached it, and the proposal's coverage (tools ÷ gap).
-- set_profit_goal keeps the recomputed proposal with the goal, so every goal
-- carries its committed figure (for the record, the guarantee and the app's
-- own reach rate).
-- Down: the 0177 body back; the helper dropped.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION app.goal_history_growths(p_as_of date, p_months integer)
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
GRANT EXECUTE ON FUNCTION app.goal_history_growths(date, integer) TO authenticated, app_definer, app_worker;

CREATE OR REPLACE FUNCTION public.goal_period_proposal(p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_days integer := p_end - p_start + 1; v_months integer; v_np90 numeric; v_daily numeric; v_run numeric; v_first timestamptz;
  v_season numeric := 1; v_season_basis text := 'flat'; v_ly numeric; v_ly_ref numeric; v_base numeric; v_cap numeric; v_extra numeric; v_sum numeric;
  v_proposed numeric; v_chunks jsonb; v_track jsonb; v_cap_pct numeric := 0.3;
  v_g numeric[]; v_n integer; v_down numeric; v_cov numeric; v_committed numeric; v_cgrowth numeric; v_reached integer;
BEGIN
  IF p_start IS NULL OR p_as_of IS NULL OR p_end < p_start OR v_days > 373 THEN RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023'; END IF;
  v_months := greatest(1, round(v_days / 30.44)::integer);
  v_np90 := (p_levers ->> 'profit_90')::numeric;
  v_daily := v_np90 / 90;
  v_run := round(v_daily * v_days);
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_chunks FROM generate_series(0, 2) k;
  -- last year: the same period, and the 90 days before the same date (the season's shape, only with a full year of history)
  SELECT sum(net_profit) INTO v_ly FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_end - interval '1 year')::date + 1);
  SELECT min(purchased_at) INTO v_first FROM public.v_valid_invoices WHERE status = 'completed';
  IF v_first IS NOT NULL AND v_first <= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' THEN
    SELECT sum(net_profit) INTO v_ly_ref FROM public.v_valid_invoices WHERE status = 'completed'
       AND purchased_at >= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' AND purchased_at < app.day_start((p_as_of - interval '1 year')::date + 1);
    IF coalesce(v_ly_ref, 0) > 0 AND coalesce(v_ly, 0) > 0 AND v_first <= app.day_start((p_start - interval '1 year')::date) THEN
      v_season := least(greatest((v_ly / ((p_end - p_start) + 1)) / (v_ly_ref / 90), 0.5), 2);
      v_season_basis := 'last_year';
    END IF;
  END IF;
  v_base := round(v_run * v_season);
  -- 0176: the tools as the goal counts them (by evidence, used ones only); their full potential is shown beside
  v_sum := coalesce((p_levers ->> 'counted_monthly_total')::numeric, (p_levers ->> 'monthly_total')::numeric) * v_months
         + coalesce((p_levers ->> 'counted_once_total')::numeric, (p_levers ->> 'once_total')::numeric);
  -- 0177: the app's own track record — when 3+ ended goals show its proposals reached less than half the time, the
  -- tools may add at most 15% (was 30%): the app's optimism is checked against what really happened
  v_track := public.goal_track_record(p_as_of);
  IF (v_track ->> 'with_proposal')::integer >= 3 AND (v_track ->> 'reached_proposed')::numeric / (v_track ->> 'with_proposal')::numeric < 0.5 THEN v_cap_pct := 0.15; END IF;
  v_cap := CASE WHEN v_base > 0 THEN round(v_base * v_cap_pct) END;
  v_extra := CASE WHEN v_cap IS NULL THEN v_sum ELSE least(v_sum, v_cap) END;
  v_proposed := CASE WHEN greatest(v_base, 0) + v_extra > 0 THEN greatest(round(greatest(v_base, 0) + v_extra, -5), 100000) END;
  -- 0189: the committed goal — what the app stands behind: the store's own trend at its 1-in-10 bad period (the growth
  -- 9 of 10 past periods of this length reached; a store with fewer than 3 such periods: 10% under the trend), plus
  -- the tools only as far as they cover the gap 1.5 times (one tool failing, the others still carry it), capped as
  -- the proposal is; rounded down to 100,000; never above the proposal
  v_g := app.goal_history_growths(p_as_of, v_months);
  v_n := coalesce(array_length(v_g, 1), 0);
  v_down := CASE WHEN v_n >= 3 THEN least(v_g[floor(0.1 * (v_n - 1))::integer + 1], 0) ELSE -0.1 END;
  v_cov := greatest(v_sum, 0) / 1.5;
  IF v_cap IS NOT NULL THEN v_cov := least(v_cov, v_cap); END IF;
  v_committed := CASE WHEN v_base > 0 THEN least(greatest(floor((v_base * (1 + v_down) + v_cov) / 100000) * 100000, 100000), coalesce(v_proposed, 1e13)) END;
  v_cgrowth := CASE WHEN v_base > 0 THEN v_committed / v_base - 1 END;
  SELECT count(*) INTO v_reached FROM unnest(v_g) x WHERE x >= v_cgrowth - 1e-9;
  RETURN (p_levers - 'monthly_total' - 'once_total' - 'counted_monthly_total' - 'counted_once_total') || jsonb_build_object(
    'potential_total', (p_levers ->> 'monthly_total')::numeric * v_months + (p_levers ->> 'once_total')::numeric,
    'counted_monthly_total', (p_levers ->> 'counted_monthly_total')::numeric, 'counted_once_total', (p_levers ->> 'counted_once_total')::numeric,'start', p_start, 'end', p_end, 'days', v_days, 'horizon_months', v_months,
    'run_rate', v_run, 'season_index', round(v_season, 3), 'season_basis', v_season_basis, 'baseline', v_base, 'months', v_chunks,
    'last_year', v_ly, 'levers_total', v_sum, 'monthly_total', (p_levers ->> 'monthly_total')::numeric, 'once_total', (p_levers ->> 'once_total')::numeric,
    'cap', v_cap, 'cap_pct', v_cap_pct, 'track', v_track, 'extra', v_extra, 'proposed', v_proposed,
    'committed', v_committed, 'committed_growth_pct', round(v_cgrowth * 100, 1),
    'committed_reach', jsonb_build_object('reached', CASE WHEN v_n >= 3 THEN v_reached END, 'of', v_n),
    'coverage', jsonb_build_object('tools', round(v_sum), 'gap', CASE WHEN v_proposed IS NOT NULL THEN greatest(v_proposed - greatest(v_base, 0), 0) END,
                                   'ratio', CASE WHEN v_proposed IS NOT NULL AND v_proposed > greatest(v_base, 0) THEN round(v_sum / (v_proposed - greatest(v_base, 0)), 2) END),
    'commit_rule', 'committed = trend × (1 + the growth 9 of 10 past periods reached, at most 0; −10% with under 3 periods) + tools ÷ 1.5 (capped), down to 100,000, ≤ proposal',
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.goal_period_proposal(p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_days integer := p_end - p_start + 1; v_months integer; v_np90 numeric; v_daily numeric; v_run numeric; v_first timestamptz;
  v_season numeric := 1; v_season_basis text := 'flat'; v_ly numeric; v_ly_ref numeric; v_base numeric; v_cap numeric; v_extra numeric; v_sum numeric;
  v_proposed numeric; v_chunks jsonb; v_track jsonb; v_cap_pct numeric := 0.3;
BEGIN
  IF p_start IS NULL OR p_as_of IS NULL OR p_end < p_start OR v_days > 373 THEN RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023'; END IF;
  v_months := greatest(1, round(v_days / 30.44)::integer);
  v_np90 := (p_levers ->> 'profit_90')::numeric;
  v_daily := v_np90 / 90;
  v_run := round(v_daily * v_days);
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_chunks FROM generate_series(0, 2) k;
  -- last year: the same period, and the 90 days before the same date (the season's shape, only with a full year of history)
  SELECT sum(net_profit) INTO v_ly FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_end - interval '1 year')::date + 1);
  SELECT min(purchased_at) INTO v_first FROM public.v_valid_invoices WHERE status = 'completed';
  IF v_first IS NOT NULL AND v_first <= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' THEN
    SELECT sum(net_profit) INTO v_ly_ref FROM public.v_valid_invoices WHERE status = 'completed'
       AND purchased_at >= app.day_start((p_as_of - interval '1 year')::date) - interval '90 days' AND purchased_at < app.day_start((p_as_of - interval '1 year')::date + 1);
    IF coalesce(v_ly_ref, 0) > 0 AND coalesce(v_ly, 0) > 0 AND v_first <= app.day_start((p_start - interval '1 year')::date) THEN
      v_season := least(greatest((v_ly / ((p_end - p_start) + 1)) / (v_ly_ref / 90), 0.5), 2);
      v_season_basis := 'last_year';
    END IF;
  END IF;
  v_base := round(v_run * v_season);
  -- 0176: the tools as the goal counts them (by evidence, used ones only); their full potential is shown beside
  v_sum := coalesce((p_levers ->> 'counted_monthly_total')::numeric, (p_levers ->> 'monthly_total')::numeric) * v_months
         + coalesce((p_levers ->> 'counted_once_total')::numeric, (p_levers ->> 'once_total')::numeric);
  -- 0177: the app's own track record — when 3+ ended goals show its proposals reached less than half the time, the
  -- tools may add at most 15% (was 30%): the app's optimism is checked against what really happened
  v_track := public.goal_track_record(p_as_of);
  IF (v_track ->> 'with_proposal')::integer >= 3 AND (v_track ->> 'reached_proposed')::numeric / (v_track ->> 'with_proposal')::numeric < 0.5 THEN v_cap_pct := 0.15; END IF;
  v_cap := CASE WHEN v_base > 0 THEN round(v_base * v_cap_pct) END;
  v_extra := CASE WHEN v_cap IS NULL THEN v_sum ELSE least(v_sum, v_cap) END;
  v_proposed := CASE WHEN greatest(v_base, 0) + v_extra > 0 THEN greatest(round(greatest(v_base, 0) + v_extra, -5), 100000) END;
  RETURN (p_levers - 'monthly_total' - 'once_total' - 'counted_monthly_total' - 'counted_once_total') || jsonb_build_object(
    'potential_total', (p_levers ->> 'monthly_total')::numeric * v_months + (p_levers ->> 'once_total')::numeric,
    'counted_monthly_total', (p_levers ->> 'counted_monthly_total')::numeric, 'counted_once_total', (p_levers ->> 'counted_once_total')::numeric,'start', p_start, 'end', p_end, 'days', v_days, 'horizon_months', v_months,
    'run_rate', v_run, 'season_index', round(v_season, 3), 'season_basis', v_season_basis, 'baseline', v_base, 'months', v_chunks,
    'last_year', v_ly, 'levers_total', v_sum, 'monthly_total', (p_levers ->> 'monthly_total')::numeric, 'once_total', (p_levers ->> 'once_total')::numeric,
    'cap', v_cap, 'cap_pct', v_cap_pct, 'track', v_track, 'extra', v_extra, 'proposed', v_proposed,
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;

DROP FUNCTION IF EXISTS app.goal_history_growths(date, integer);
