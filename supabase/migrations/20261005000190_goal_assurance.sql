-- =============================================================================
-- 20261005000190_goal_assurance
-- So that the committed goal (0189) is nearly always reached:
-- - an internal target 10% above the goal: the supporter's «goal_behind» task
--   (support_tasks) now fires below 97% of that line from the 7th day, with the
--   daily amount needed from today on against the average so far; undone for
--   two days (from the 9th day) it turns «فوری» (priority 0) and the operator
--   sees the store; decisions waiting for the owner are flagged after one day
--   on «همراه» (the supporter prepares them), two otherwise.
-- - public.goal_execution(as_of): of the running goal's days so far that were
--   under the internal line, on how many the recovery was done (support log),
--   and how many decisions waited more than a day for the owner.
-- - the guarantee: billing_goal_guarantee.months (the operator's, 0–3, 1 by
--   default; 0 = off). public.goal_guarantee_settle(as_of) (owner or nightly
--   worker): each goal 7 days past its end with a committed figure is judged
--   once (goal_guarantee_grants, with its evidence): reached; or missed with
--   every decision of the period taken by the owner within 3 days → the
--   subscription gets the guarantee's months (a store run by the operator: noted,
--   nothing to extend); or missed with late decisions → not eligible, saying so.
-- - public.operator_goal_kpi(): across stores, the share of ended committed goals
--   reached, the guarantees given, and the stores now behind with no recovery
--   done in 2 days.
-- Down: bodies before back; tables dropped (refused while grants exist unless
-- --allow-data-loss).
-- =============================================================================

-- +migrate Up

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

CREATE FUNCTION public.goal_execution(p_as_of date)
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
REVOKE ALL ON FUNCTION public.goal_execution(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_execution(date) TO authenticated;

CREATE TABLE public.billing_goal_guarantee (
  id          boolean PRIMARY KEY DEFAULT true CHECK (id),
  months      smallint NOT NULL DEFAULT 1 CHECK (months BETWEEN 0 AND 3),
  updated_at  timestamptz NOT NULL DEFAULT now()
);
COMMENT ON TABLE public.billing_goal_guarantee IS 'months added when a committed goal is missed though the owner decided on time (0190); the operator''s; 0 = off';
INSERT INTO public.billing_goal_guarantee (id) VALUES (true);
ALTER TABLE public.billing_goal_guarantee ENABLE ROW LEVEL SECURITY;
CREATE POLICY billing_goal_guarantee_read ON public.billing_goal_guarantee FOR SELECT TO authenticated, app_definer USING (true);
REVOKE ALL ON public.billing_goal_guarantee FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.billing_goal_guarantee TO authenticated, app_definer;

CREATE TABLE public.goal_guarantee_grants (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  goal_id     uuid NOT NULL REFERENCES public.profit_goals (id),
  committed   numeric(14, 2) NOT NULL,
  actual      numeric(14, 2) NOT NULL,
  status      text NOT NULL CHECK (status IN ('reached', 'granted', 'noted', 'not_eligible')),
  months      smallint NOT NULL DEFAULT 0,
  evidence    jsonb NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT goal_guarantee_grants_goal_unique UNIQUE (goal_id)
);
COMMENT ON TABLE public.goal_guarantee_grants IS 'each ended committed goal judged once against the guarantee, with the evidence (0190)';
CREATE INDEX idx_goal_guarantee_grants_seller ON public.goal_guarantee_grants (seller_id, created_at);
ALTER TABLE public.goal_guarantee_grants ENABLE ROW LEVEL SECURITY;
CREATE POLICY goal_guarantee_grants_select ON public.goal_guarantee_grants FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.sees_owner_views()));
REVOKE ALL ON public.goal_guarantee_grants FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.goal_guarantee_grants TO authenticated;
CREATE TRIGGER zz_goal_guarantee_grants_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.goal_guarantee_grants
  FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();

-- the store's own goals only (claimed store); the subscription extended here, as billing_confirm does
CREATE FUNCTION public.goal_guarantee_settle(p_as_of date)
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
REVOKE ALL ON FUNCTION public.goal_guarantee_settle(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.goal_guarantee_settle(date) TO authenticated, app_worker;

CREATE FUNCTION public.operator_set_goal_guarantee(p_months integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF p_months IS NULL OR p_months NOT BETWEEN 0 AND 3 THEN RAISE EXCEPTION 'ماه‌های ضمانت بین ۰ و ۳ باشد.' USING ERRCODE = '22023'; END IF;
  UPDATE public.billing_goal_guarantee SET months = p_months, updated_at = now();
  INSERT INTO public.operator_audit (user_id, action, detail) VALUES (app.current_user_id(), 'goal_guarantee.set', jsonb_build_object('months', p_months));
END
$function$;
REVOKE ALL ON FUNCTION public.operator_set_goal_guarantee(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_set_goal_guarantee(integer) TO authenticated;

-- across stores: the app's own reach rate on committed goals, the guarantees, and who is behind with nothing done
CREATE FUNCTION public.operator_goal_kpi()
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
REVOKE ALL ON FUNCTION public.operator_goal_kpi() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.operator_goal_kpi() TO authenticated;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.goal_guarantee_grants) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'goal guarantee judgements exist; revert with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.operator_goal_kpi();
DROP FUNCTION IF EXISTS public.operator_set_goal_guarantee(integer);
DROP FUNCTION IF EXISTS public.goal_guarantee_settle(date);
DROP TABLE IF EXISTS public.goal_guarantee_grants;
DROP TABLE IF EXISTS public.billing_goal_guarantee;
DROP FUNCTION IF EXISTS public.goal_execution(date);

CREATE OR REPLACE FUNCTION public.support_tasks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_week date := app.week_start(p_as_of); v_tasks jsonb := '[]'; v_full boolean;
  v_last timestamptz; v_before integer; g public.profit_goals%ROWTYPE; v_actual numeric; v_pace numeric;
  v_wait_c integer; v_wait_s integer; v_wait_b integer; v_stopped numeric; v_inq integer; v_cart integer; v_ends timestamptz;
  v_sold integer; v_nocost integer; v_cust integer; v_reach integer;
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
    v_pace := g.target_profit * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
    IF v_pace > 0 AND v_actual < 0.85 * v_pace AND p_as_of - g.month_start >= 6 THEN
      v_tasks := v_tasks || jsonb_build_object('key', 'goal_behind', 'kind', 'daily', 'priority', 1, 'link', '/goal?tab=how',
        'title', 'عقب‌تر از برنامه هدف سود',
        'why', format('سود تا امروز %s تومان، در حالی که برای رسیدن به هدف باید حدود %s تومان می‌بود (%s٪ برنامه).',
                      to_char(round(v_actual), 'FM999,999,999,999'), to_char(round(v_pace), 'FM999,999,999,999'), round(v_actual / v_pace * 100)),
        'action', CASE WHEN v_full THEN 'دو کار پرسودتر صفحه «هدف سود» را آماده کنید و برای تأیید به مالک بفرستید.'
                       ELSE 'به مالک پیام بدهید و دو کار پرسودتر صفحه «هدف سود» را یادآوری کنید.' END);
    END IF;
  END IF;

  -- daily: decisions waiting for the owner 2+ days
  SELECT count(*) INTO v_wait_c FROM public.campaigns c WHERE c.status = 'pending_approval' AND c.created_at < now() - interval '2 days';
  SELECT count(*) INTO v_wait_s FROM public.smart_suggestions s WHERE s.status = 'pending_approval' AND s.created_at < now() - interval '2 days';
  SELECT count(*) INTO v_wait_b FROM public.bundle_offers b WHERE b.status = 'proposed' AND b.created_at < now() - interval '2 days';
  IF v_wait_c + v_wait_s + v_wait_b > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'waiting', 'kind', 'daily', 'priority', 1, 'link', '/',
      'title', 'تصمیم‌های منتظر مالک',
      'why', format('%s کمپین، %s پیشنهاد و %s بسته بیش از ۲ روز منتظر تأیید مالک است.', v_wait_c, v_wait_s, v_wait_b),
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
