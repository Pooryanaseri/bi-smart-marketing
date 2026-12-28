-- +migrate Up
CREATE TABLE public.store_interviews(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 id uuid NOT NULL DEFAULT gen_random_uuid(),
 started timestamptz NOT NULL DEFAULT now(),
 author uuid NOT NULL DEFAULT app.current_user_id(),
 answers jsonb NOT NULL CHECK(jsonb_typeof(answers)='object' AND octet_length(answers::text)<=4096),
 PRIMARY KEY(seller_id,id));
CREATE INDEX interview_latest ON public.store_interviews(seller_id,started DESC);
ALTER TABLE public.store_interviews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.store_interviews FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(answers) ON public.store_interviews TO authenticated;
CREATE POLICY interview_access ON public.store_interviews FOR ALL TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND (
 (SELECT app.claimed_membership_role())='owner' OR ((SELECT app.shop_guide()) AND EXISTS(
 SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id()
 AND m.role='support' AND m.status='active' AND NOT (m.support_blocks && ARRAY['goal','finance','reports','sales','tasks'])))))
 WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND (
 ((SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()) AND EXISTS(
 SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id()
 AND m.role='support' AND m.status='active' AND NOT (m.support_blocks && ARRAY['goal','finance','reports','sales','tasks'])))));
CREATE TRIGGER interview_guard BEFORE INSERT OR DELETE OR UPDATE ON public.store_interviews FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER interview_tenant BEFORE INSERT ON public.store_interviews FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER interview_log AFTER INSERT ON public.store_interviews FOR EACH ROW EXECUTE FUNCTION app.audit_row('store_interviews','seller_id','id,started');
CREATE OR REPLACE FUNCTION public.goal_period_proposal(p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_days integer := p_end - p_start + 1; v_months integer; v_np90 numeric; v_daily numeric; v_run numeric; v_first timestamptz;
  v_season numeric := 1; v_season_basis text := 'flat'; v_ly numeric; v_ly_ref numeric; v_base numeric; v_cap numeric; v_extra numeric; v_sum numeric;
  v_proposed numeric; v_chunks jsonb; v_track jsonb; v_cap_pct numeric := 0.3;
  v_g numeric[]; v_n integer; v_hist integer; v_new boolean; v_down numeric; v_cov numeric; v_committed numeric; v_cgrowth numeric; v_reached integer;
BEGIN
  IF p_start IS NULL OR p_as_of IS NULL OR p_end < p_start OR v_days > 373 THEN RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023'; END IF;
  v_months := greatest(1, round(v_days / 30.44)::integer);
  v_np90 := (p_levers ->> 'profit_90')::numeric;
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_chunks FROM generate_series(0, 2) k;
  -- last year: the same period, and the 90 days before the same date (the season's shape, only with a full year of history)
  SELECT sum(net_profit) INTO v_ly FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_end - interval '1 year')::date + 1);
  SELECT min(purchased_at) INTO v_first FROM public.v_valid_invoices WHERE status = 'completed';
  -- 0196: a young store (under 90 days of sales): the run rate over the days it has (at least 30), and the committed
  -- goal from the trend alone, a set share under it (the tools count once they have a record in this store)
  v_hist := CASE WHEN v_first IS NULL THEN 0 ELSE greatest(p_as_of - (v_first AT TIME ZONE app.business_tz())::date + 1, 0) END;
  v_new := v_hist < 90;
  v_daily := v_np90 / CASE WHEN v_new THEN greatest(v_hist, 30) ELSE 90 END;
  v_run := round(v_daily * v_days);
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
  -- Rounding to 100k must never turn our own recommendation into a stretch.
  IF v_base > 0 AND v_proposed > v_base * 1.5 THEN
    v_proposed := v_base + v_extra;
  END IF;
  -- 0189: the committed goal — what the app stands behind: the store's own trend at its 1-in-10 bad period (the growth
  -- 9 of 10 past periods of this length reached; a store with fewer than 3 such periods: 10% under the trend), plus
  -- the tools only as far as they cover the gap 1.5 times (one tool failing, the others still carry it), capped as
  -- the proposal is; rounded down to 100,000; never above the proposal
  v_g := app.goal_history_growths(p_as_of, v_months);
  v_n := coalesce(array_length(v_g, 1), 0);
  v_down := CASE WHEN v_new THEN -app.gs_new_store_down() WHEN v_n >= 3 THEN least(v_g[floor(app.gs_fail_share() * (v_n - 1))::integer + 1], 0) ELSE -0.1 END;
  v_cov := CASE WHEN v_new THEN 0 ELSE greatest(v_sum, 0) / app.gs_coverage() END;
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
    'margin_pct', app.gs_margin_pct(), 'coverage_rule', app.gs_coverage(), 'commit_fail_pct', round(app.gs_fail_share() * 100),
    'history_days', least(v_hist, 90), 'new_store', v_new, 'new_store_pct', round(app.gs_new_store_down() * 100),
    'committed', v_committed, 'committed_growth_pct', round(v_cgrowth * 100, 1),
    'committed_reach', jsonb_build_object('reached', CASE WHEN v_n >= 3 THEN v_reached END, 'of', v_n),
    'coverage', jsonb_build_object('tools', round(v_sum), 'gap', CASE WHEN v_proposed IS NOT NULL THEN greatest(v_proposed - greatest(v_base, 0), 0) END,
                                   'ratio', CASE WHEN v_proposed IS NOT NULL AND v_proposed > greatest(v_base, 0) THEN round(v_sum / (v_proposed - greatest(v_base, 0)), 2) END),
    'commit_rule', CASE WHEN v_new THEN 'a young store (under 90 days): committed = trend over its own days × (1 − ' || round(app.gs_new_store_down() * 100) || '%), no tools, down to 100,000, ≤ proposal'
                    ELSE 'committed = trend × (1 + the growth 9 of 10 past periods reached, at most 0; −10% with under 3 periods) + tools ÷ 1.5 (capped), down to 100,000, ≤ proposal' END,
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;

-- +migrate Down
DO $$ BEGIN IF EXISTS(SELECT FROM public.store_interviews) AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN RAISE EXCEPTION 'interview history exists'; END IF; END $$;
DROP TABLE public.store_interviews;
CREATE OR REPLACE FUNCTION public.goal_period_proposal(p_start date, p_end date, p_as_of date, p_levers jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_days integer := p_end - p_start + 1; v_months integer; v_np90 numeric; v_daily numeric; v_run numeric; v_first timestamptz;
  v_season numeric := 1; v_season_basis text := 'flat'; v_ly numeric; v_ly_ref numeric; v_base numeric; v_cap numeric; v_extra numeric; v_sum numeric;
  v_proposed numeric; v_chunks jsonb; v_track jsonb; v_cap_pct numeric := 0.3;
  v_g numeric[]; v_n integer; v_hist integer; v_new boolean; v_down numeric; v_cov numeric; v_committed numeric; v_cgrowth numeric; v_reached integer;
BEGIN
  IF p_start IS NULL OR p_as_of IS NULL OR p_end < p_start OR v_days > 373 THEN RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023'; END IF;
  v_months := greatest(1, round(v_days / 30.44)::integer);
  v_np90 := (p_levers ->> 'profit_90')::numeric;
  SELECT jsonb_agg(jsonb_build_object('from', p_as_of - (k + 1) * 30 + 1, 'to', p_as_of - k * 30, 'net_profit', coalesce(
           (SELECT sum(net_profit) FROM public.v_valid_invoices WHERE status = 'completed'
              AND purchased_at >= app.day_start(p_as_of - (k + 1) * 30 + 1) AND purchased_at < app.day_start(p_as_of - k * 30 + 1)), 0)) ORDER BY k DESC)
    INTO v_chunks FROM generate_series(0, 2) k;
  -- last year: the same period, and the 90 days before the same date (the season's shape, only with a full year of history)
  SELECT sum(net_profit) INTO v_ly FROM public.v_valid_invoices WHERE status = 'completed'
     AND purchased_at >= app.day_start((p_start - interval '1 year')::date) AND purchased_at < app.day_start((p_end - interval '1 year')::date + 1);
  SELECT min(purchased_at) INTO v_first FROM public.v_valid_invoices WHERE status = 'completed';
  -- 0196: a young store (under 90 days of sales): the run rate over the days it has (at least 30), and the committed
  -- goal from the trend alone, a set share under it (the tools count once they have a record in this store)
  v_hist := CASE WHEN v_first IS NULL THEN 0 ELSE greatest(p_as_of - (v_first AT TIME ZONE app.business_tz())::date + 1, 0) END;
  v_new := v_hist < 90;
  v_daily := v_np90 / CASE WHEN v_new THEN greatest(v_hist, 30) ELSE 90 END;
  v_run := round(v_daily * v_days);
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
  v_down := CASE WHEN v_new THEN -app.gs_new_store_down() WHEN v_n >= 3 THEN least(v_g[floor(app.gs_fail_share() * (v_n - 1))::integer + 1], 0) ELSE -0.1 END;
  v_cov := CASE WHEN v_new THEN 0 ELSE greatest(v_sum, 0) / app.gs_coverage() END;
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
    'margin_pct', app.gs_margin_pct(), 'coverage_rule', app.gs_coverage(), 'commit_fail_pct', round(app.gs_fail_share() * 100),
    'history_days', least(v_hist, 90), 'new_store', v_new, 'new_store_pct', round(app.gs_new_store_down() * 100),
    'committed', v_committed, 'committed_growth_pct', round(v_cgrowth * 100, 1),
    'committed_reach', jsonb_build_object('reached', CASE WHEN v_n >= 3 THEN v_reached END, 'of', v_n),
    'coverage', jsonb_build_object('tools', round(v_sum), 'gap', CASE WHEN v_proposed IS NOT NULL THEN greatest(v_proposed - greatest(v_base, 0), 0) END,
                                   'ratio', CASE WHEN v_proposed IS NOT NULL AND v_proposed > greatest(v_base, 0) THEN round(v_sum / (v_proposed - greatest(v_base, 0)), 2) END),
    'commit_rule', CASE WHEN v_new THEN 'a young store (under 90 days): committed = trend over its own days × (1 − ' || round(app.gs_new_store_down() * 100) || '%), no tools, down to 100,000, ≤ proposal'
                    ELSE 'committed = trend × (1 + the growth 9 of 10 past periods reached, at most 0; −10% with under 3 periods) + tools ÷ 1.5 (capped), down to 100,000, ≤ proposal' END,
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;
