-- =============================================================================
-- 20261005000187_support_desk
-- «میز پشتیبان»: the supporter's stores in one place, each with today's tasks
-- (only when something calls for them) and the week's, made from the store's
-- own data with the numbers behind them (GR-09); done with a note and minutes.
-- - support_task_log: per store, task and period (the day, or the week from
--   Saturday): who did it, minutes, note. RLS: the owner and the supporters of
--   the store read it; written only by public.support_task_done.
-- - public.support_tasks(as_of): the claimed store's tasks (owner or supporter):
--   daily — no_sales (no valid sale in 2 days, sales in the 30 before),
--   goal_behind (the running goal's profit so far under 85% of its pace),
--   waiting (campaigns / suggestions / bundles waiting for the owner 2+ days),
--   system (the scheduler stopped), followups (inquiries / checkouts open 2+
--   days), renewal (the subscription ends in 10 days or less); weekly —
--   goal_report, tools_review, data_quality (sold products without a purchase
--   price, customers without a number or SMS consent), and on «همراه» (or a
--   store run by the operator) data_entry, campaign_draft, review_call. A daily
--   task done in the last 3 days shows as done (no repeated nagging).
-- - public.support_task_done(key, period, minutes, note): owner or supporter;
--   once per task and period.
-- - public.support_week_summary(as_of): this week's done tasks and minutes.
-- - public.my_support_stores(): the stores where the signed-in user is an
--   active supporter (no store claim needed); public.switch_store(seller): the
--   user's default store, for the next session token (an active membership).
-- Down: functions and the log dropped (refused while the log has rows unless
-- --allow-data-loss).
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.support_task_log (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  task_key    text NOT NULL CHECK (task_key ~ '^[a-z_]{2,40}$'),
  period      date NOT NULL,
  done_by     uuid NOT NULL,
  minutes     smallint CHECK (minutes BETWEEN 0 AND 600),
  note        text CHECK (length(note) <= 500),
  done_at     timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT support_task_log_once UNIQUE (seller_id, task_key, period)
);
COMMENT ON TABLE public.support_task_log IS 'the supporter''s done tasks per store (0187): minutes and a note';
CREATE INDEX idx_support_task_log_seller_done ON public.support_task_log (seller_id, done_at);
ALTER TABLE public.support_task_log ENABLE ROW LEVEL SECURITY;
CREATE POLICY support_task_log_select ON public.support_task_log FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.sees_owner_views()));
CREATE POLICY support_task_log_definer_tenant ON public.support_task_log FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.support_task_log FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.support_task_log TO authenticated;
GRANT SELECT, INSERT ON public.support_task_log TO app_definer;
CREATE TRIGGER support_task_log_enforce_seller_id BEFORE INSERT OR UPDATE ON public.support_task_log
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
-- 0184: every store table carries the supporter's write guard (written through support_task_done, which a
-- supervising supporter may use: the log is the desk's own record, not the store's data)
CREATE TRIGGER zz_support_task_log_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.support_task_log
  FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();

-- the guard lets a supervising supporter write the desk's log too, and switch stores (seller_members: no app role
-- writes it directly; every function that does checks the owner, or the user's own membership) and the audit log
-- (no app role writes it directly: it records what the allowed changes did)
CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

CREATE FUNCTION app.week_start(p_day date) RETURNS date LANGUAGE sql IMMUTABLE SET search_path TO ''
AS $function$ SELECT p_day - ((extract(isodow FROM p_day)::integer + 1) % 7) $function$;   -- the Iranian week: from Saturday
GRANT EXECUTE ON FUNCTION app.week_start(date) TO authenticated, app_definer;

-- the claimed store's support level (its plan's; NULL = no subscription, a store the operator runs): read as
-- app_definer, which sees plans no longer on sale (0184)
CREATE FUNCTION public.store_support_level()
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT p.support FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key
   WHERE s.seller_id = app.current_seller_id()
$function$;
ALTER FUNCTION public.store_support_level() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.store_support_level() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.store_support_level() TO authenticated;

CREATE FUNCTION public.support_tasks(p_as_of date)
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
REVOKE ALL ON FUNCTION public.support_tasks(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.support_tasks(date) TO authenticated;

CREATE FUNCTION public.support_task_done(p_key text, p_period date, p_minutes integer, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش کار پشتیبانی ثبت می‌کنند.' USING ERRCODE = '42501'; END IF;
  IF p_key !~ '^[a-z_]{2,40}$' OR p_period IS NULL OR p_period > (now() AT TIME ZONE app.business_tz())::date + 7 THEN
    RAISE EXCEPTION 'کار نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_minutes IS NOT NULL AND p_minutes NOT BETWEEN 0 AND 600 THEN RAISE EXCEPTION 'دقیقه بین ۰ و ۶۰۰ باشد.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.support_task_log (seller_id, task_key, period, done_by, minutes, note)
  VALUES (v_seller, p_key, p_period, app.current_user_id(), p_minutes, nullif(left(btrim(coalesce(p_note, '')), 500), ''))
  ON CONFLICT (seller_id, task_key, period) DO NOTHING;
END
$function$;
ALTER FUNCTION public.support_task_done(text, date, integer, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.support_task_done(text, date, integer, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.support_task_done(text, date, integer, text) TO authenticated;

CREATE FUNCTION public.support_week_summary(p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('week', app.week_start(p_as_of), 'tasks', count(*), 'minutes', coalesce(sum(l.minutes), 0))
    FROM public.support_task_log l
   WHERE l.done_at >= app.day_start(app.week_start(p_as_of)) AND l.done_at < app.day_start(app.week_start(p_as_of) + 7)
$function$;
REVOKE ALL ON FUNCTION public.support_week_summary(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.support_week_summary(date) TO authenticated;

-- the stores where the signed-in user is an active supporter (only the user's own memberships)
CREATE FUNCTION public.my_support_stores()
 RETURNS TABLE(seller_id uuid, name text, current boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT m.seller_id, s.name, m.seller_id = nullif(app.current_claims() ->> 'seller_id', '')::uuid
    FROM public.seller_members m JOIN public.sellers s ON s.id = m.seller_id AND s.status = 'active'
   WHERE m.user_id = app.current_user_id() AND m.role = 'support' AND m.status = 'active'
   ORDER BY s.name
$function$;
REVOKE ALL ON FUNCTION public.my_support_stores() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_support_stores() TO authenticated;

-- the user's default store (the next session token's), among the user's own active memberships
CREATE FUNCTION public.switch_store(p_seller uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid := app.current_user_id();
BEGIN
  IF v_user IS NULL OR NOT EXISTS (SELECT 1 FROM public.seller_members m JOIN public.sellers s ON s.id = m.seller_id AND s.status = 'active'
                                    WHERE m.user_id = v_user AND m.seller_id = p_seller AND m.status = 'active') THEN
    RAISE EXCEPTION 'شما عضو این فروشگاه نیستید.' USING ERRCODE = '42501';
  END IF;
  UPDATE public.seller_members SET is_default = false WHERE user_id = v_user AND is_default AND seller_id <> p_seller;
  UPDATE public.seller_members SET is_default = true WHERE user_id = v_user AND seller_id = p_seller;
END
$function$;
REVOKE ALL ON FUNCTION public.switch_store(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.switch_store(uuid) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.support_task_log) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'the supporter''s task log has rows; revert with --allow-data-loss to drop it';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.switch_store(uuid);
DROP FUNCTION IF EXISTS public.my_support_stores();
DROP FUNCTION IF EXISTS public.support_week_summary(date);
DROP FUNCTION IF EXISTS public.support_task_done(text, date, integer, text);
DROP FUNCTION IF EXISTS public.support_tasks(date);
DROP FUNCTION IF EXISTS public.store_support_level();
DROP FUNCTION IF EXISTS app.week_start(date);
DROP TABLE IF EXISTS public.support_task_log;
CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;
