-- =============================================================================
-- 20261005000194_goal_settings
-- The goal assurance thresholds were fixed in code; now the operator sets them
-- in /admin (public.goal_settings, one row, audited), and every function reads
-- them: the internal line's margin (10%), the tools' coverage of the gap
-- (1.5×), the share of past periods the committed goal may miss (10%: «9 in
-- 10»), the day warnings start (7th), the days undone before «فوری» (2), and
-- the days the owner has to decide for the guarantee (3). The same defaults:
-- nothing changes until the operator does. The proposal and the recovery brief
-- carry the margin, for the pages and the morning message.
-- Down: the bodies before back; the settings dropped.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.goal_settings (
  id             boolean PRIMARY KEY DEFAULT true CHECK (id),
  margin_pct     smallint NOT NULL DEFAULT 10 CHECK (margin_pct BETWEEN 0 AND 50),
  coverage       numeric(3, 1) NOT NULL DEFAULT 1.5 CHECK (coverage BETWEEN 1 AND 3),
  fail_pct       smallint NOT NULL DEFAULT 10 CHECK (fail_pct BETWEEN 5 AND 50),
  start_day      smallint NOT NULL DEFAULT 7 CHECK (start_day BETWEEN 3 AND 20),
  urgent_days    smallint NOT NULL DEFAULT 2 CHECK (urgent_days BETWEEN 1 AND 7),
  decision_days  smallint NOT NULL DEFAULT 3 CHECK (decision_days BETWEEN 1 AND 14),
  updated_at     timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.goal_settings IS 'the goal assurance thresholds (0194), the operator''s; one row, the same for every store';
INSERT INTO public.goal_settings (id) VALUES (true);
ALTER TABLE public.goal_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY goal_settings_read ON public.goal_settings FOR SELECT TO authenticated, app_definer USING (true);
REVOKE ALL ON public.goal_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.goal_settings TO authenticated, app_definer;

-- one reader per threshold (owned by the migration's role: the same values for every caller and role)
CREATE FUNCTION app.gs_margin_pct() RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT margin_pct FROM public.goal_settings), 10)::integer $function$;
CREATE FUNCTION app.gs_line() RETURNS numeric LANGUAGE sql STABLE SET search_path TO ''
AS $function$ SELECT 1 + app.gs_margin_pct() / 100.0 $function$;
CREATE FUNCTION app.gs_coverage() RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT coverage FROM public.goal_settings), 1.5) $function$;
CREATE FUNCTION app.gs_fail_share() RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT fail_pct FROM public.goal_settings), 10) / 100.0 $function$;
CREATE FUNCTION app.gs_start_day() RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT start_day FROM public.goal_settings), 7)::integer $function$;
CREATE FUNCTION app.gs_urgent_days() RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT urgent_days FROM public.goal_settings), 2)::integer $function$;
CREATE FUNCTION app.gs_decision_days() RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT decision_days FROM public.goal_settings), 3)::integer $function$;
GRANT EXECUTE ON FUNCTION app.gs_margin_pct(), app.gs_line(), app.gs_coverage(), app.gs_fail_share(), app.gs_start_day(), app.gs_urgent_days(),
  app.gs_decision_days() TO authenticated, app_definer, app_worker;

CREATE FUNCTION public.operator_set_goal_settings(p jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  UPDATE public.goal_settings SET
    margin_pct = coalesce((p ->> 'margin_pct')::smallint, margin_pct), coverage = coalesce((p ->> 'coverage')::numeric, coverage),
    fail_pct = coalesce((p ->> 'fail_pct')::smallint, fail_pct), start_day = coalesce((p ->> 'start_day')::smallint, start_day),
    urgent_days = coalesce((p ->> 'urgent_days')::smallint, urgent_days), decision_days = coalesce((p ->> 'decision_days')::smallint, decision_days),
    updated_at = now();
  INSERT INTO public.operator_audit (user_id, action, detail) VALUES (app.current_user_id(), 'goal_settings.set', p);
EXCEPTION WHEN check_violation OR invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها خارج از محدوده است: حاشیه ۰ تا ۵۰٪، پوشش ۱ تا ۳ برابر، دوره ناموفق ۵ تا ۵۰٪، روز شروع ۳ تا ۲۰، فوری بعد از ۱ تا ۷ روز، مهلت تصمیم ۱ تا ۱۴ روز.' USING ERRCODE = '22023';
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_goal_settings(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_goal_settings(jsonb) TO authenticated;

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
  v_down := CASE WHEN v_n >= 3 THEN least(v_g[floor(app.gs_fail_share() * (v_n - 1))::integer + 1], 0) ELSE -0.1 END;
  v_cov := greatest(v_sum, 0) / app.gs_coverage();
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
    'committed', v_committed, 'committed_growth_pct', round(v_cgrowth * 100, 1),
    'committed_reach', jsonb_build_object('reached', CASE WHEN v_n >= 3 THEN v_reached END, 'of', v_n),
    'coverage', jsonb_build_object('tools', round(v_sum), 'gap', CASE WHEN v_proposed IS NOT NULL THEN greatest(v_proposed - greatest(v_base, 0), 0) END,
                                   'ratio', CASE WHEN v_proposed IS NOT NULL AND v_proposed > greatest(v_base, 0) THEN round(v_sum / (v_proposed - greatest(v_base, 0)), 2) END),
    'commit_rule', 'committed = trend × (1 + the growth 9 of 10 past periods reached, at most 0; −10% with under 3 periods) + tools ÷ 1.5 (capped), down to 100,000, ≤ proposal',
    'growth_pct', CASE WHEN v_base > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_base - 1) * 100, 1) END,
    'growth_vs_last_year_pct', CASE WHEN coalesce(v_ly, 0) > 0 AND v_proposed IS NOT NULL THEN round((v_proposed / v_ly - 1) * 100, 1) END);
END
$function$;

CREATE OR REPLACE FUNCTION public.support_tasks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_week date := app.week_start(p_as_of); v_tasks jsonb := '[]'; v_full boolean;
  v_last timestamptz; v_before integer; g public.profit_goals%ROWTYPE; v_actual numeric; v_pace numeric;
  v_wait_c integer; v_wait_s integer; v_wait_b integer; v_stopped numeric; v_inq integer; v_cart integer; v_ends timestamptz;
  v_sold integer; v_nocost integer; v_cust integer; v_reach integer; v_late boolean; v_wait interval;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش کارهای پشتیبانی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  -- «همراه» (or a store the operator runs): the supporter does the work
  v_full := coalesce(public.store_support_level() IN ('standard', 'dedicated'), true);

  -- daily: no sale recorded in 2 days, while there were sales in the 30 before
  SELECT max(i.purchased_at) INTO v_last FROM public.v_valid_invoices i WHERE i.purchased_at < app.day_start(p_as_of + 1);
  SELECT count(*) INTO v_before FROM public.v_valid_invoices i
   WHERE i.purchased_at >= app.day_start(p_as_of - 31) AND i.purchased_at < app.day_start(p_as_of - 1);
  IF v_before > 0 AND (v_last IS NULL OR v_last < app.day_start(p_as_of - 1)) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'no_sales', 'kind', 'daily', 'priority', 2, 'link', '/sell',
      'title', 'فروشی ثبت نشده است',
      'why', format('آخرین فروش ثبت‌شده %s روز پیش است، در حالی که در ۳۰ روز قبل از آن %s فروش ثبت شد.',
                    (p_as_of - (v_last AT TIME ZONE app.business_tz())::date), v_before),
      'action', CASE WHEN v_full THEN 'از مالک یا کارمند بپرسید؛ اگر فاکتور یا فایل فروش دادند، خودتان وارد کنید.' ELSE 'به مالک یادآوری کنید که فروش‌ها را ثبت کند.' END);
  END IF;

  -- daily: behind the running goal
  SELECT pg.* INTO g FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NOT NULL THEN
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of + 1);
    -- 0190: watched against an internal target 10% above the goal, so a slip shows long before the goal is at risk;
    -- the daily quota is what each remaining day must bring to get back on that line
    v_pace := g.target_profit * app.gs_line() * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
    IF v_pace > 0 AND v_actual < 0.97 * v_pace AND p_as_of - g.month_start >= app.gs_start_day() - 1 THEN
      v_late := NOT EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.task_key = 'goal_behind' AND l.period BETWEEN p_as_of - app.gs_urgent_days() AND p_as_of);
      v_tasks := v_tasks || jsonb_build_object('key', 'goal_behind', 'kind', 'daily',
        'priority', CASE WHEN v_late AND p_as_of - g.month_start >= app.gs_start_day() + app.gs_urgent_days() - 1 THEN 0 ELSE 1 END, 'link', '/goal?tab=how',
        'title', CASE WHEN v_late AND p_as_of - g.month_start >= app.gs_start_day() + app.gs_urgent_days() - 1 THEN 'فوری: ' || app.gs_urgent_days() || ' روز بدون جبران؛ عقب‌تر از برنامه هدف' ELSE 'عقب‌تر از برنامه هدف سود (با حاشیه ' || app.gs_margin_pct() || '٪)' END,
        'why', format('سود تا امروز %s تومان؛ برای هدف به‌اضافه %s٪ حاشیه باید حدود %s تومان می‌بود (%s٪). از امروز روزی %s تومان لازم است؛ میانگین تا حالا روزی %s تومان بوده.',
                      to_char(round(v_actual), 'FM999,999,999,999'), app.gs_margin_pct(), to_char(round(v_pace), 'FM999,999,999,999'), round(v_actual / v_pace * 100),
                      to_char(round(greatest(g.target_profit * app.gs_line() - v_actual, 0) / greatest(g.month_end - p_as_of, 1)), 'FM999,999,999,999'),
                      to_char(round(v_actual / greatest(p_as_of - g.month_start + 1, 1)), 'FM999,999,999,999')),
        'action', CASE WHEN v_full THEN 'سهمیه امروز «نقشه جبران» در صفحه «هدف سود» را اجرا کنید و کارهای تأییدی را برای مالک بگذارید.'
                       ELSE 'سهمیه امروز «نقشه جبران» صفحه «هدف سود» را برای مالک بفرستید و پیگیری کنید.' END);
    END IF;
  END IF;

  -- daily: decisions waiting for the owner (0190: one day on «همراه», where the supporter prepares them; else 2)
  v_wait := CASE WHEN v_full THEN interval '1 day' ELSE interval '2 days' END;
  SELECT count(*) INTO v_wait_c FROM public.campaigns c WHERE c.status = 'pending_approval' AND c.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_s FROM public.smart_suggestions s WHERE s.status = 'pending_approval' AND s.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_b FROM public.bundle_offers b WHERE b.status = 'proposed' AND b.created_at < now() - v_wait;
  IF v_wait_c + v_wait_s + v_wait_b > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'waiting', 'kind', 'daily', 'priority', 1, 'link', '/',
      'title', 'تصمیم‌های منتظر مالک',
      'why', format('%s کمپین، %s پیشنهاد و %s بسته بیش از %s روز منتظر تأیید مالک است.', v_wait_c, v_wait_s, v_wait_b, extract(day FROM v_wait)),
      'action', 'به مالک یادآوری کنید (بله یا تماس)؛ تأیید فقط با خود مالک است.');
  END IF;

  -- daily: the scheduler stopped
  v_stopped := public.worker_stopped_minutes();
  IF v_stopped IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'system', 'kind', 'daily', 'priority', 1, 'link', '/status',
      'title', 'کارهای خودکار متوقف است',
      'why', format('زمان‌بند %s دقیقه است کار نکرده؛ تحلیل شبانه و پیام‌ها ساخته نمی‌شوند.', round(v_stopped)),
      'action', 'به مدیر سرویس خبر بدهید.');
  END IF;

  -- daily: follow-ups left open
  SELECT count(*) INTO v_inq FROM public.inquiries q WHERE q.status = 'open' AND q.created_at < now() - interval '2 days';
  SELECT count(*) INTO v_cart FROM public.abandoned_checkouts a WHERE a.status = 'open' AND a.created_at < now() - interval '2 days';
  IF v_inq + v_cart > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'followups', 'kind', 'daily', 'priority', 2, 'link', '/inquiries',
      'title', 'پیگیری‌های باز',
      'why', format('%s استعلام و %s سبد خرید سایت بیش از ۲ روز بی‌پاسخ مانده است.', v_inq, v_cart),
      'action', CASE WHEN v_full THEN 'خودتان پیگیری کنید و نتیجه را ثبت کنید.' ELSE 'به کارمند فروش یادآوری کنید.' END);
  END IF;

  -- daily: the subscription ends soon
  SELECT greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) INTO v_ends FROM public.subscriptions s;
  IF v_ends IS NOT NULL AND v_ends > now() AND v_ends < now() + interval '10 days' THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'renewal', 'kind', 'daily', 'priority', 3, 'link', '/billing',
      'title', 'اشتراک رو به پایان',
      'why', format('اشتراک %s روز دیگر تمام می‌شود.', ceil(extract(epoch FROM v_ends - now()) / 86400)),
      'action', 'به مالک خبر بدهید؛ پرداخت فقط با مالک است.');
  END IF;

  -- weekly
  IF g.id IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'goal_report', 'kind', 'weekly', 'priority', 2, 'link', '/goal',
      'title', 'گزارش یک‌خطی هدف برای مالک',
      'why', format('سود تا امروز %s تومان از هدف %s تومان.', to_char(round(v_actual), 'FM999,999,999,999'), to_char(round(g.target_profit), 'FM999,999,999,999')),
      'action', 'یک خط پیشرفت هدف و کار مهم هفته بعد را برای مالک بفرستید.');
  END IF;
  v_tasks := v_tasks || jsonb_build_object('key', 'tools_review', 'kind', 'weekly', 'priority', 3, 'link', '/goal?tab=history',
    'title', 'مرور کارنامه ابزارها',
    'why', 'کدام ابزار استفاده نشد یا کمتر از قولش آورد.',
    'action', CASE WHEN v_full THEN 'یک یا دو کار هفته بعد را آماده کنید و برای تأیید مالک بگذارید.' ELSE 'یک یا دو کار هفته بعد را به مالک پیشنهاد بدهید.' END);

  SELECT count(*), count(*) FILTER (WHERE p.cost_price = 0) INTO v_sold, v_nocost FROM public.products p
   WHERE p.id IN (SELECT it.product_id FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
                   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1));
  SELECT count(*), count(*) FILTER (WHERE coalesce(c.phone, '') <> '' AND c.marketing_consent AND NOT c.archived_for_marketing)
    INTO v_cust, v_reach FROM public.customers c WHERE c.erased_at IS NULL;
  IF v_nocost > 0 OR v_cust - v_reach > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'data_quality', 'kind', 'weekly', 'priority', 2, 'link', '/products',
      'title', 'کیفیت داده',
      'why', format('%s کالای فروخته‌شده بدون قیمت خرید؛ %s مشتری بدون شماره یا اجازه پیامک (از %s).', v_nocost, v_cust - v_reach, v_cust),
      'action', CASE WHEN v_full THEN 'قیمت‌های خرید و شماره‌ها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'فهرست را برای مالک بفرستید.' END);
  END IF;
  IF v_full THEN
    v_tasks := v_tasks
      || jsonb_build_object('key', 'data_entry', 'kind', 'weekly', 'priority', 2, 'link', '/import',
           'title', 'ورود داده عقب‌مانده', 'why', 'فاکتورهای کاغذی، فایل‌های فروش و مشتری‌های تازه این هفته.',
           'action', 'از مالک بگیرید و وارد کنید (با اجازه مالک در «تیم»).')
      || jsonb_build_object('key', 'campaign_draft', 'kind', 'weekly', 'priority', 2, 'link', '/',
           'title', 'پیش‌نویس کمپین هفته', 'why', 'یک کمپین سودآور برای این هفته، از پیشنهادهای آپ.',
           'action', 'آماده کنید و برای تأیید مالک بگذارید؛ ارسال فقط با مالک است.')
      || jsonb_build_object('key', 'review_call', 'kind', 'weekly', 'priority', 1, 'link', '/goal',
           'title', 'بازبینی هفتگی با مالک', 'why', 'پیشرفت هدف، تصمیم‌های منتظر و کار هفته بعد.',
           'action', 'یک تماس یا پیام کوتاه با مالک.');
  END IF;

  -- done: weekly in this week; daily today, or within 3 days (no nagging about the same thing)
  RETURN jsonb_build_object('as_of', p_as_of, 'week', v_week, 'full', v_full, 'tasks', (
    SELECT coalesce(jsonb_agg(t || jsonb_build_object('period', CASE WHEN t ->> 'kind' = 'weekly' THEN v_week ELSE p_as_of END,
             'done', (SELECT jsonb_build_object('at', l.done_at, 'minutes', l.minutes, 'note', l.note, 'period', l.period)
                        FROM public.support_task_log l WHERE l.task_key = t ->> 'key'
                         AND CASE WHEN t ->> 'kind' = 'weekly' THEN l.period = v_week ELSE l.period BETWEEN p_as_of - 2 AND p_as_of END
                       ORDER BY l.period DESC LIMIT 1))
           ORDER BY (t ->> 'kind') = 'weekly', (t ->> 'priority')::integer, t ->> 'key'), '[]')
      FROM jsonb_array_elements(v_tasks) t),
    'rule', 'daily tasks appear only when their signal holds; weekly from Saturday; a daily task done in the last 3 days shows as done');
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
    SELECT r.day, r.actual, g.target_profit * app.gs_line() * (r.day - g.month_start + 1) / (g.month_end - g.month_start + 1) AS line
      FROM run r WHERE r.day >= g.month_start + app.gs_start_day() - 1)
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

CREATE OR REPLACE FUNCTION public.goal_recovery_brief(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); g public.profit_goals%ROWTYPE; v_actual numeric; v_line numeric; v_tools jsonb;
BEGIN
  SELECT pg.* INTO g FROM public.profit_goals pg
   WHERE pg.seller_id = v_seller AND pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NULL OR p_as_of - g.month_start < app.gs_start_day() - 1 THEN RETURN NULL; END IF;
  SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
   WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of + 1);
  v_line := g.target_profit * app.gs_line() * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
  IF v_line <= 0 OR v_actual >= 0.97 * v_line THEN RETURN NULL; END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('key', x.key, 'per_day', x.per_day) ORDER BY x.per_day DESC), '[]') INTO v_tools
    FROM (SELECT l ->> 'key' AS key, round(coalesce((l ->> 'counted_monthly')::numeric, (l ->> 'monthly')::numeric) / 30) AS per_day
            FROM (SELECT c.levers FROM public.goal_levers_cache c WHERE c.seller_id = v_seller AND c.role = 'owner' ORDER BY c.computed_at DESC LIMIT 1) z,
                 jsonb_array_elements(z.levers -> 'levers') l
           WHERE coalesce((l ->> 'counted_monthly')::numeric, (l ->> 'monthly')::numeric) > 0
           ORDER BY 2 DESC LIMIT 2) x;
  RETURN jsonb_build_object('margin_pct', app.gs_margin_pct(), 'actual', round(v_actual), 'line', round(v_line), 'pct', round(v_actual / v_line * 100),
    'needed_per_day', round(greatest(g.target_profit * app.gs_line() - v_actual, 0) / greatest(g.month_end - p_as_of, 1)),
    'avg_per_day', round(v_actual / greatest(p_as_of - g.month_start + 1, 1)), 'tools', v_tools,
    'rule', 'under 97% of goal × 1.1 × time from the 7th day; needed = (goal × 1.1 − so far) ÷ days left; tools: the owner''s latest plan, most profit a month');
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_guarantee_settle(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := least(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  g public.profit_goals%ROWTYPE; v_actual numeric; v_committed numeric; v_late integer; v_months smallint; v_status text; v_sub boolean;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'فقط مالک فروشگاه ضمانت هدف را می‌بیند.' USING ERRCODE = '42501';
  END IF;
  SELECT months INTO v_months FROM public.billing_goal_guarantee;
  FOR g IN SELECT pg.* FROM public.profit_goals pg
            WHERE pg.seller_id = v_seller AND pg.month_end + 7 <= v_as_of AND (pg.proposal ->> 'committed') IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.goal_guarantee_grants x WHERE x.goal_id = pg.id)
            ORDER BY pg.month_end
  LOOP
    v_committed := (g.proposal ->> 'committed')::numeric;
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1);
    -- the owner's part: every decision of the period taken within 3 days
    SELECT (SELECT count(*) FROM public.campaigns x WHERE x.seller_id = v_seller AND x.requires_approval
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status NOT IN ('draft', 'pending_approval') THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
         + (SELECT count(*) FROM public.smart_suggestions x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status <> 'pending_approval' THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
         + (SELECT count(*) FROM public.bundle_offers x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.decided_at, app.day_start(g.month_end + 1)) - x.created_at > make_interval(days => app.gs_decision_days()))
      INTO v_late;
    v_sub := EXISTS (SELECT 1 FROM public.subscriptions s WHERE s.seller_id = v_seller);
    v_status := CASE WHEN v_actual >= v_committed THEN 'reached' WHEN v_late > 0 OR v_months = 0 THEN 'not_eligible'
                     WHEN v_sub THEN 'granted' ELSE 'noted' END;
    INSERT INTO public.goal_guarantee_grants (seller_id, goal_id, committed, actual, status, months, evidence)
    VALUES (v_seller, g.id, v_committed, round(v_actual), v_status, CASE WHEN v_status = 'granted' THEN v_months ELSE 0 END,
            jsonb_build_object('period', jsonb_build_array(g.month_start, g.month_end), 'decisions_late', v_late, 'guarantee_months', v_months,
              'reason', CASE v_status WHEN 'reached' THEN 'the committed goal was reached'
                                      WHEN 'not_eligible' THEN CASE WHEN v_months = 0 THEN 'the guarantee is off' ELSE 'decisions waited more than 3 days for the owner' END
                                      WHEN 'noted' THEN 'missed; no subscription to extend (a store the operator runs)'
                                      ELSE 'missed though every decision was taken within 3 days' END,
              'rule', 'judged 7 days after the end on valid completed invoices; granted when actual < committed and no decision waited over 3 days'));
    IF v_status = 'granted' THEN
      UPDATE public.subscriptions SET paid_until = greatest(now(), trial_ends_at, coalesce(paid_until, now())) + make_interval(months => v_months), updated_at = now()
       WHERE seller_id = v_seller;
      PERFORM app.audit_append(v_seller, 'billing.goal_guarantee', 'profit_goal', g.id, NULL,
        jsonb_build_object('months', v_months, 'committed', v_committed, 'actual', round(v_actual)));
    END IF;
  END LOOP;
  RETURN (SELECT coalesce(jsonb_agg(to_jsonb(x) - 'seller_id' ORDER BY x.created_at DESC), '[]') FROM public.goal_guarantee_grants x WHERE x.seller_id = v_seller);
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_goal_kpi()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_today date := (now() AT TIME ZONE app.business_tz())::date;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'months', (SELECT months FROM public.billing_goal_guarantee),
    'settings', (SELECT to_jsonb(s) - 'id' FROM public.goal_settings s),
    'judged', (SELECT count(*) FROM public.goal_guarantee_grants),
    'reached', (SELECT count(*) FROM public.goal_guarantee_grants WHERE status = 'reached'),
    'granted', (SELECT count(*) FROM public.goal_guarantee_grants WHERE status = 'granted'),
    'not_eligible', (SELECT count(*) FROM public.goal_guarantee_grants WHERE status = 'not_eligible'),
    'behind', (SELECT coalesce(jsonb_agg(x ORDER BY x.pct), '[]') FROM (
      SELECT s.name AS store, g.target_profit AS target,
             round(a.actual / nullif(g.target_profit * app.gs_line() * (v_today - g.month_start + 1) / (g.month_end - g.month_start + 1), 0) * 100) AS pct,
             (SELECT max(l.done_at) FROM public.support_task_log l WHERE l.seller_id = g.seller_id AND l.task_key = 'goal_behind') AS last_recovery
        FROM public.profit_goals g JOIN public.sellers s ON s.id = g.seller_id AND s.status = 'active'
        CROSS JOIN LATERAL (SELECT coalesce(sum(i.net_profit), 0) AS actual FROM public.v_valid_invoices i
                             WHERE i.seller_id = g.seller_id AND i.status = 'completed'
                               AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(v_today + 1)) a
       WHERE g.month_start + app.gs_start_day() + app.gs_urgent_days() - 1 <= v_today AND g.month_end >= v_today
         AND a.actual < 0.97 * g.target_profit * app.gs_line() * (v_today - g.month_start + 1) / (g.month_end - g.month_start + 1)
         AND NOT EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.seller_id = g.seller_id AND l.task_key = 'goal_behind' AND l.period >= v_today - app.gs_urgent_days())
       LIMIT 50) x),
    'rule', 'reach rate = committed goals reached ÷ judged (7 days after their end); behind = under 97% of goal × 1.1 × time from the 9th day, no recovery logged in 2 days');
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

CREATE OR REPLACE FUNCTION public.support_tasks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_week date := app.week_start(p_as_of); v_tasks jsonb := '[]'; v_full boolean;
  v_last timestamptz; v_before integer; g public.profit_goals%ROWTYPE; v_actual numeric; v_pace numeric;
  v_wait_c integer; v_wait_s integer; v_wait_b integer; v_stopped numeric; v_inq integer; v_cart integer; v_ends timestamptz;
  v_sold integer; v_nocost integer; v_cust integer; v_reach integer; v_late boolean; v_wait interval;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش کارهای پشتیبانی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  -- «همراه» (or a store the operator runs): the supporter does the work
  v_full := coalesce(public.store_support_level() IN ('standard', 'dedicated'), true);

  -- daily: no sale recorded in 2 days, while there were sales in the 30 before
  SELECT max(i.purchased_at) INTO v_last FROM public.v_valid_invoices i WHERE i.purchased_at < app.day_start(p_as_of + 1);
  SELECT count(*) INTO v_before FROM public.v_valid_invoices i
   WHERE i.purchased_at >= app.day_start(p_as_of - 31) AND i.purchased_at < app.day_start(p_as_of - 1);
  IF v_before > 0 AND (v_last IS NULL OR v_last < app.day_start(p_as_of - 1)) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'no_sales', 'kind', 'daily', 'priority', 2, 'link', '/sell',
      'title', 'فروشی ثبت نشده است',
      'why', format('آخرین فروش ثبت‌شده %s روز پیش است، در حالی که در ۳۰ روز قبل از آن %s فروش ثبت شد.',
                    (p_as_of - (v_last AT TIME ZONE app.business_tz())::date), v_before),
      'action', CASE WHEN v_full THEN 'از مالک یا کارمند بپرسید؛ اگر فاکتور یا فایل فروش دادند، خودتان وارد کنید.' ELSE 'به مالک یادآوری کنید که فروش‌ها را ثبت کند.' END);
  END IF;

  -- daily: behind the running goal
  SELECT pg.* INTO g FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NOT NULL THEN
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of + 1);
    -- 0190: watched against an internal target 10% above the goal, so a slip shows long before the goal is at risk;
    -- the daily quota is what each remaining day must bring to get back on that line
    v_pace := g.target_profit * 1.1 * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
    IF v_pace > 0 AND v_actual < 0.97 * v_pace AND p_as_of - g.month_start >= 6 THEN
      v_late := NOT EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.task_key = 'goal_behind' AND l.period BETWEEN p_as_of - 2 AND p_as_of);
      v_tasks := v_tasks || jsonb_build_object('key', 'goal_behind', 'kind', 'daily',
        'priority', CASE WHEN v_late AND p_as_of - g.month_start >= 8 THEN 0 ELSE 1 END, 'link', '/goal?tab=how',
        'title', CASE WHEN v_late AND p_as_of - g.month_start >= 8 THEN 'فوری: دو روز بدون جبران؛ عقب‌تر از برنامه هدف' ELSE 'عقب‌تر از برنامه هدف سود (با حاشیه ۱۰٪)' END,
        'why', format('سود تا امروز %s تومان؛ برای هدف به‌اضافه ۱۰٪ حاشیه باید حدود %s تومان می‌بود (%s٪). از امروز روزی %s تومان لازم است؛ میانگین تا حالا روزی %s تومان بوده.',
                      to_char(round(v_actual), 'FM999,999,999,999'), to_char(round(v_pace), 'FM999,999,999,999'), round(v_actual / v_pace * 100),
                      to_char(round(greatest(g.target_profit * 1.1 - v_actual, 0) / greatest(g.month_end - p_as_of, 1)), 'FM999,999,999,999'),
                      to_char(round(v_actual / greatest(p_as_of - g.month_start + 1, 1)), 'FM999,999,999,999')),
        'action', CASE WHEN v_full THEN 'سهمیه امروز «نقشه جبران» در صفحه «هدف سود» را اجرا کنید و کارهای تأییدی را برای مالک بگذارید.'
                       ELSE 'سهمیه امروز «نقشه جبران» صفحه «هدف سود» را برای مالک بفرستید و پیگیری کنید.' END);
    END IF;
  END IF;

  -- daily: decisions waiting for the owner (0190: one day on «همراه», where the supporter prepares them; else 2)
  v_wait := CASE WHEN v_full THEN interval '1 day' ELSE interval '2 days' END;
  SELECT count(*) INTO v_wait_c FROM public.campaigns c WHERE c.status = 'pending_approval' AND c.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_s FROM public.smart_suggestions s WHERE s.status = 'pending_approval' AND s.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_b FROM public.bundle_offers b WHERE b.status = 'proposed' AND b.created_at < now() - v_wait;
  IF v_wait_c + v_wait_s + v_wait_b > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'waiting', 'kind', 'daily', 'priority', 1, 'link', '/',
      'title', 'تصمیم‌های منتظر مالک',
      'why', format('%s کمپین، %s پیشنهاد و %s بسته بیش از %s روز منتظر تأیید مالک است.', v_wait_c, v_wait_s, v_wait_b, extract(day FROM v_wait)),
      'action', 'به مالک یادآوری کنید (بله یا تماس)؛ تأیید فقط با خود مالک است.');
  END IF;

  -- daily: the scheduler stopped
  v_stopped := public.worker_stopped_minutes();
  IF v_stopped IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'system', 'kind', 'daily', 'priority', 1, 'link', '/status',
      'title', 'کارهای خودکار متوقف است',
      'why', format('زمان‌بند %s دقیقه است کار نکرده؛ تحلیل شبانه و پیام‌ها ساخته نمی‌شوند.', round(v_stopped)),
      'action', 'به مدیر سرویس خبر بدهید.');
  END IF;

  -- daily: follow-ups left open
  SELECT count(*) INTO v_inq FROM public.inquiries q WHERE q.status = 'open' AND q.created_at < now() - interval '2 days';
  SELECT count(*) INTO v_cart FROM public.abandoned_checkouts a WHERE a.status = 'open' AND a.created_at < now() - interval '2 days';
  IF v_inq + v_cart > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'followups', 'kind', 'daily', 'priority', 2, 'link', '/inquiries',
      'title', 'پیگیری‌های باز',
      'why', format('%s استعلام و %s سبد خرید سایت بیش از ۲ روز بی‌پاسخ مانده است.', v_inq, v_cart),
      'action', CASE WHEN v_full THEN 'خودتان پیگیری کنید و نتیجه را ثبت کنید.' ELSE 'به کارمند فروش یادآوری کنید.' END);
  END IF;

  -- daily: the subscription ends soon
  SELECT greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) INTO v_ends FROM public.subscriptions s;
  IF v_ends IS NOT NULL AND v_ends > now() AND v_ends < now() + interval '10 days' THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'renewal', 'kind', 'daily', 'priority', 3, 'link', '/billing',
      'title', 'اشتراک رو به پایان',
      'why', format('اشتراک %s روز دیگر تمام می‌شود.', ceil(extract(epoch FROM v_ends - now()) / 86400)),
      'action', 'به مالک خبر بدهید؛ پرداخت فقط با مالک است.');
  END IF;

  -- weekly
  IF g.id IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'goal_report', 'kind', 'weekly', 'priority', 2, 'link', '/goal',
      'title', 'گزارش یک‌خطی هدف برای مالک',
      'why', format('سود تا امروز %s تومان از هدف %s تومان.', to_char(round(v_actual), 'FM999,999,999,999'), to_char(round(g.target_profit), 'FM999,999,999,999')),
      'action', 'یک خط پیشرفت هدف و کار مهم هفته بعد را برای مالک بفرستید.');
  END IF;
  v_tasks := v_tasks || jsonb_build_object('key', 'tools_review', 'kind', 'weekly', 'priority', 3, 'link', '/goal?tab=history',
    'title', 'مرور کارنامه ابزارها',
    'why', 'کدام ابزار استفاده نشد یا کمتر از قولش آورد.',
    'action', CASE WHEN v_full THEN 'یک یا دو کار هفته بعد را آماده کنید و برای تأیید مالک بگذارید.' ELSE 'یک یا دو کار هفته بعد را به مالک پیشنهاد بدهید.' END);

  SELECT count(*), count(*) FILTER (WHERE p.cost_price = 0) INTO v_sold, v_nocost FROM public.products p
   WHERE p.id IN (SELECT it.product_id FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
                   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1));
  SELECT count(*), count(*) FILTER (WHERE coalesce(c.phone, '') <> '' AND c.marketing_consent AND NOT c.archived_for_marketing)
    INTO v_cust, v_reach FROM public.customers c WHERE c.erased_at IS NULL;
  IF v_nocost > 0 OR v_cust - v_reach > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'data_quality', 'kind', 'weekly', 'priority', 2, 'link', '/products',
      'title', 'کیفیت داده',
      'why', format('%s کالای فروخته‌شده بدون قیمت خرید؛ %s مشتری بدون شماره یا اجازه پیامک (از %s).', v_nocost, v_cust - v_reach, v_cust),
      'action', CASE WHEN v_full THEN 'قیمت‌های خرید و شماره‌ها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'فهرست را برای مالک بفرستید.' END);
  END IF;
  IF v_full THEN
    v_tasks := v_tasks
      || jsonb_build_object('key', 'data_entry', 'kind', 'weekly', 'priority', 2, 'link', '/import',
           'title', 'ورود داده عقب‌مانده', 'why', 'فاکتورهای کاغذی، فایل‌های فروش و مشتری‌های تازه این هفته.',
           'action', 'از مالک بگیرید و وارد کنید (با اجازه مالک در «تیم»).')
      || jsonb_build_object('key', 'campaign_draft', 'kind', 'weekly', 'priority', 2, 'link', '/',
           'title', 'پیش‌نویس کمپین هفته', 'why', 'یک کمپین سودآور برای این هفته، از پیشنهادهای آپ.',
           'action', 'آماده کنید و برای تأیید مالک بگذارید؛ ارسال فقط با مالک است.')
      || jsonb_build_object('key', 'review_call', 'kind', 'weekly', 'priority', 1, 'link', '/goal',
           'title', 'بازبینی هفتگی با مالک', 'why', 'پیشرفت هدف، تصمیم‌های منتظر و کار هفته بعد.',
           'action', 'یک تماس یا پیام کوتاه با مالک.');
  END IF;

  -- done: weekly in this week; daily today, or within 3 days (no nagging about the same thing)
  RETURN jsonb_build_object('as_of', p_as_of, 'week', v_week, 'full', v_full, 'tasks', (
    SELECT coalesce(jsonb_agg(t || jsonb_build_object('period', CASE WHEN t ->> 'kind' = 'weekly' THEN v_week ELSE p_as_of END,
             'done', (SELECT jsonb_build_object('at', l.done_at, 'minutes', l.minutes, 'note', l.note, 'period', l.period)
                        FROM public.support_task_log l WHERE l.task_key = t ->> 'key'
                         AND CASE WHEN t ->> 'kind' = 'weekly' THEN l.period = v_week ELSE l.period BETWEEN p_as_of - 2 AND p_as_of END
                       ORDER BY l.period DESC LIMIT 1))
           ORDER BY (t ->> 'kind') = 'weekly', (t ->> 'priority')::integer, t ->> 'key'), '[]')
      FROM jsonb_array_elements(v_tasks) t),
    'rule', 'daily tasks appear only when their signal holds; weekly from Saturday; a daily task done in the last 3 days shows as done');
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

CREATE OR REPLACE FUNCTION public.goal_recovery_brief(p_as_of date)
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

CREATE OR REPLACE FUNCTION public.goal_guarantee_settle(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := least(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  g public.profit_goals%ROWTYPE; v_actual numeric; v_committed numeric; v_late integer; v_months smallint; v_status text; v_sub boolean;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'فقط مالک فروشگاه ضمانت هدف را می‌بیند.' USING ERRCODE = '42501';
  END IF;
  SELECT months INTO v_months FROM public.billing_goal_guarantee;
  FOR g IN SELECT pg.* FROM public.profit_goals pg
            WHERE pg.seller_id = v_seller AND pg.month_end + 7 <= v_as_of AND (pg.proposal ->> 'committed') IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM public.goal_guarantee_grants x WHERE x.goal_id = pg.id)
            ORDER BY pg.month_end
  LOOP
    v_committed := (g.proposal ->> 'committed')::numeric;
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(g.month_end + 1);
    -- the owner's part: every decision of the period taken within 3 days
    SELECT (SELECT count(*) FROM public.campaigns x WHERE x.seller_id = v_seller AND x.requires_approval
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status NOT IN ('draft', 'pending_approval') THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > interval '3 days')
         + (SELECT count(*) FROM public.smart_suggestions x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.approved_at, CASE WHEN x.status <> 'pending_approval' THEN x.updated_at END, app.day_start(g.month_end + 1)) - x.created_at > interval '3 days')
         + (SELECT count(*) FROM public.bundle_offers x WHERE x.seller_id = v_seller
              AND x.created_at >= app.day_start(g.month_start) AND x.created_at < app.day_start(g.month_end + 1)
              AND coalesce(x.decided_at, app.day_start(g.month_end + 1)) - x.created_at > interval '3 days')
      INTO v_late;
    v_sub := EXISTS (SELECT 1 FROM public.subscriptions s WHERE s.seller_id = v_seller);
    v_status := CASE WHEN v_actual >= v_committed THEN 'reached' WHEN v_late > 0 OR v_months = 0 THEN 'not_eligible'
                     WHEN v_sub THEN 'granted' ELSE 'noted' END;
    INSERT INTO public.goal_guarantee_grants (seller_id, goal_id, committed, actual, status, months, evidence)
    VALUES (v_seller, g.id, v_committed, round(v_actual), v_status, CASE WHEN v_status = 'granted' THEN v_months ELSE 0 END,
            jsonb_build_object('period', jsonb_build_array(g.month_start, g.month_end), 'decisions_late', v_late, 'guarantee_months', v_months,
              'reason', CASE v_status WHEN 'reached' THEN 'the committed goal was reached'
                                      WHEN 'not_eligible' THEN CASE WHEN v_months = 0 THEN 'the guarantee is off' ELSE 'decisions waited more than 3 days for the owner' END
                                      WHEN 'noted' THEN 'missed; no subscription to extend (a store the operator runs)'
                                      ELSE 'missed though every decision was taken within 3 days' END,
              'rule', 'judged 7 days after the end on valid completed invoices; granted when actual < committed and no decision waited over 3 days'));
    IF v_status = 'granted' THEN
      UPDATE public.subscriptions SET paid_until = greatest(now(), trial_ends_at, coalesce(paid_until, now())) + make_interval(months => v_months), updated_at = now()
       WHERE seller_id = v_seller;
      PERFORM app.audit_append(v_seller, 'billing.goal_guarantee', 'profit_goal', g.id, NULL,
        jsonb_build_object('months', v_months, 'committed', v_committed, 'actual', round(v_actual)));
    END IF;
  END LOOP;
  RETURN (SELECT coalesce(jsonb_agg(to_jsonb(x) - 'seller_id' ORDER BY x.created_at DESC), '[]') FROM public.goal_guarantee_grants x WHERE x.seller_id = v_seller);
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_goal_kpi()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_today date := (now() AT TIME ZONE app.business_tz())::date;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  RETURN jsonb_build_object(
    'months', (SELECT months FROM public.billing_goal_guarantee),
    'judged', (SELECT count(*) FROM public.goal_guarantee_grants),
    'reached', (SELECT count(*) FROM public.goal_guarantee_grants WHERE status = 'reached'),
    'granted', (SELECT count(*) FROM public.goal_guarantee_grants WHERE status = 'granted'),
    'not_eligible', (SELECT count(*) FROM public.goal_guarantee_grants WHERE status = 'not_eligible'),
    'behind', (SELECT coalesce(jsonb_agg(x ORDER BY x.pct), '[]') FROM (
      SELECT s.name AS store, g.target_profit AS target,
             round(a.actual / nullif(g.target_profit * 1.1 * (v_today - g.month_start + 1) / (g.month_end - g.month_start + 1), 0) * 100) AS pct,
             (SELECT max(l.done_at) FROM public.support_task_log l WHERE l.seller_id = g.seller_id AND l.task_key = 'goal_behind') AS last_recovery
        FROM public.profit_goals g JOIN public.sellers s ON s.id = g.seller_id AND s.status = 'active'
        CROSS JOIN LATERAL (SELECT coalesce(sum(i.net_profit), 0) AS actual FROM public.v_valid_invoices i
                             WHERE i.seller_id = g.seller_id AND i.status = 'completed'
                               AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(v_today + 1)) a
       WHERE g.month_start + 8 <= v_today AND g.month_end >= v_today
         AND a.actual < 0.97 * g.target_profit * 1.1 * (v_today - g.month_start + 1) / (g.month_end - g.month_start + 1)
         AND NOT EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.seller_id = g.seller_id AND l.task_key = 'goal_behind' AND l.period >= v_today - 2)
       LIMIT 50) x),
    'rule', 'reach rate = committed goals reached ÷ judged (7 days after their end); behind = under 97% of goal × 1.1 × time from the 9th day, no recovery logged in 2 days');
END
$function$;

DROP FUNCTION IF EXISTS public.operator_set_goal_settings(jsonb);
DROP FUNCTION IF EXISTS app.gs_decision_days();
DROP FUNCTION IF EXISTS app.gs_urgent_days();
DROP FUNCTION IF EXISTS app.gs_start_day();
DROP FUNCTION IF EXISTS app.gs_fail_share();
DROP FUNCTION IF EXISTS app.gs_coverage();
DROP FUNCTION IF EXISTS app.gs_line();
DROP FUNCTION IF EXISTS app.gs_margin_pct();
DROP TABLE IF EXISTS public.goal_settings;
