-- =============================================================================
-- 20261005000196_goal_completeness
-- What the goal still missed (four parts):
-- 1. Sales recorded in full. The goal is judged on recorded invoices only, so a
--    store that leaves days unrecorded looks behind and could earn a guarantee
--    month it did not miss. app.recording_check: a day is expected busy when
--    the same weekday averaged 3+ invoices over the 8 weeks before it (then a
--    day with none happens by chance under 5% of the time; a quieter store is
--    never called silent), the store's holidays in its calendar left out; and
--    cash counted over the books (a sale with no invoice). The guarantee needs
--    the period recorded in full (at most gap_days silent busy days a month,
--    cash over at most cash_over_pct of
--    sales); the supporter gets a daily task; the goal page shows it.
-- 2. A cost tool. «خرید ارزان‌تر»: a product whose last purchase cost more than
--    another supplier charged in 180 days (over 3%) — the gap × units a month,
--    half assumed recovered (like the leaks). One remedy per product, this one
--    first (it costs the customers nothing): such products are left out of the
--    price tool and of the leaks' «price behind cost». Totals come
--    from app.purchase_gaps (the books are the owner's: the supporter gets the
--    sums, never the suppliers or their prices).
-- 3. Profit after costs. public.goal_costs: the goal's profit so far, the
--    store's expenses in the same days (from the books for the owner; else the
--    monthly fixed costs, prorated), what is left, and the expense accounts
--    that rose over the 90 days before (the owner's).
-- 4. A young store (under 90 days of sales): the run rate over its own days
--    (at least 30), and a committed goal from the trend alone, new_store_pct
--    under it (20%), no tools until they have a record in this store.
-- The thresholds are the operator's, in goal_settings (/admin).
-- Down: the bodies before back; the new functions and columns dropped.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.goal_settings
  ADD COLUMN gap_days      smallint NOT NULL DEFAULT 2 CHECK (gap_days BETWEEN 0 AND 10),
  ADD COLUMN cash_over_pct numeric(3, 1) NOT NULL DEFAULT 1 CHECK (cash_over_pct BETWEEN 0 AND 10),
  ADD COLUMN new_store_pct smallint NOT NULL DEFAULT 20 CHECK (new_store_pct BETWEEN 0 AND 50);
COMMENT ON COLUMN public.goal_settings.gap_days IS 'open days a month a period may leave without an invoice and still count as recorded in full (0196)';
COMMENT ON COLUMN public.goal_settings.cash_over_pct IS 'cash counted over the books, in % of the period''s sales, still counted as recorded in full (0196)';
COMMENT ON COLUMN public.goal_settings.new_store_pct IS 'a young store''s committed goal: this % under its own trend (0196)';

CREATE FUNCTION app.gs_gap_days() RETURNS integer LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT gap_days FROM public.goal_settings), 2)::integer $function$;
CREATE FUNCTION app.gs_cash_over_share() RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT cash_over_pct FROM public.goal_settings), 1) / 100.0 $function$;
CREATE FUNCTION app.gs_new_store_down() RETURNS numeric LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$ SELECT coalesce((SELECT new_store_pct FROM public.goal_settings), 20) / 100.0 $function$;
GRANT EXECUTE ON FUNCTION app.gs_gap_days(), app.gs_cash_over_share(), app.gs_new_store_down() TO authenticated, app_definer, app_worker;

-- 1. Were a period's sales recorded in full? The current store only (app_definer reads its own rows: the cash closes
-- are the owner's books, so the amount over is said to the owner and the worker only; others get yes/no).
CREATE FUNCTION app.recording_check(p_from date, p_to date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.current_seller_id(); v_tz text := app.business_tz(); v_first date; v_expected integer;
  v_silent date[]; v_rev numeric; v_over numeric; v_closes integer; v_allowed integer; v_limit numeric; v_full boolean; v_books boolean;
BEGIN
  IF v_seller IS NULL OR p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 400 THEN RETURN NULL; END IF;
  v_books := app.current_seller_role() = 'owner' OR coalesce(current_setting('role', true), '') = 'app_worker';
  -- the first sale (min of the column itself: the index answers it)
  SELECT (min(i.purchased_at) AT TIME ZONE v_tz)::date INTO v_first FROM public.v_valid_invoices i WHERE i.seller_id = v_seller;
  -- a day expected busy: the same weekday averaged 3 invoices or more over the 8 weeks before it (4 of them at least,
  -- from the first sale on) — a day with none then happens by chance under 5% of the time (Poisson, e^-3); a quieter
  -- day can be empty by chance and is never called silent. The store's own holidays are left out.
  WITH daily AS (SELECT (i.purchased_at AT TIME ZONE v_tz)::date AS d, count(*) AS n FROM public.v_valid_invoices i
                  WHERE i.seller_id = v_seller AND i.purchased_at >= app.day_start(p_from - 56) AND i.purchased_at < app.day_start(p_to + 1)
                  GROUP BY 1),
  days AS (SELECT d::date AS d FROM generate_series(greatest(p_from, coalesce(v_first, p_to + 1)), p_to, interval '1 day') d),
  busy AS (SELECT days.d, coalesce((SELECT n FROM daily WHERE daily.d = days.d), 0) AS n
             FROM days CROSS JOIN LATERAL (
               SELECT count(*) AS weeks, coalesce(sum((SELECT n FROM daily WHERE daily.d = days.d - 7 * k)), 0) AS invoices
                 FROM generate_series(1, 8) k WHERE days.d - 7 * k >= v_first) w
            WHERE w.weeks >= 4 AND w.invoices >= 3 * w.weeks
              AND NOT EXISTS (SELECT 1 FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.type = 'holiday'
                                 AND days.d BETWEEN e.event_date AND coalesce(e.end_date, e.event_date)))
  SELECT count(*), coalesce(array_agg(busy.d ORDER BY busy.d) FILTER (WHERE busy.n = 0), '{}') INTO v_expected, v_silent FROM busy;
  SELECT coalesce(sum(i.total_amount), 0) INTO v_rev FROM public.v_valid_invoices i
   WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= app.day_start(p_from) AND i.purchased_at < app.day_start(p_to + 1);
  SELECT coalesce(sum(c.difference) FILTER (WHERE c.difference > 0), 0), count(*) INTO v_over, v_closes
    FROM public.acc_cash_closes c WHERE c.seller_id = v_seller AND c.close_date BETWEEN p_from AND p_to;
  v_allowed := floor(app.gs_gap_days() * (p_to - p_from + 1) / 30.0)::integer;
  v_limit := round(app.gs_cash_over_share() * v_rev);
  v_full := coalesce(array_length(v_silent, 1), 0) <= v_allowed AND v_over <= v_limit;
  RETURN jsonb_build_object('from', p_from, 'to', p_to, 'busy_days', v_expected,
    'silent_days', to_jsonb(v_silent), 'silent_n', coalesce(array_length(v_silent, 1), 0), 'allowed', v_allowed,
    'cash_closes', v_closes, 'cash_over_found', v_over > v_limit, 'cash_over', CASE WHEN v_books THEN v_over END,
    'cash_limit', CASE WHEN v_books THEN v_limit END, 'cash_over_pct', round(app.gs_cash_over_share() * 100, 1),
    'complete', v_full,
    'rule', 'a day is expected busy when the same weekday averaged 3+ invoices over the 8 weeks before it (the store''s holidays left out); in full: at most '
            || app.gs_gap_days() || ' busy days a month without an invoice, and cash counted over the books at most ' || round(app.gs_cash_over_share() * 100, 1) || '% of sales');
END
$function$;
-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on
-- Supabase); revoked after the second one below
GRANT CREATE ON SCHEMA app TO app_definer;
ALTER FUNCTION app.recording_check(date, date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.recording_check(date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.recording_check(date, date) TO authenticated, app_worker;

-- for the goal page: the running goal's days so far (to yesterday), else the last 30 days
CREATE FUNCTION public.goal_recording(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش این بررسی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  SELECT min(pg.month_start) INTO v_from FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of;
  v_from := coalesce(v_from, p_as_of - 30);
  IF v_from > p_as_of - 1 THEN RETURN NULL; END IF;
  RETURN app.recording_check(v_from, p_as_of - 1) || jsonb_build_object('of_goal', EXISTS (SELECT 1 FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of));
END
$function$;
GRANT EXECUTE ON FUNCTION public.goal_recording(date) TO authenticated;

-- 2. Buy cheaper: per product, the last purchase against another supplier's lowest in 180 days (posted purchases),
-- with the units sold a month (90 days ÷ 3). Ids and amounts only; the suppliers stay in the owner's books.
CREATE FUNCTION app.purchase_gaps(p_as_of date)
 RETURNS TABLE (product_id uuid, last_cost numeric, last_supplier uuid, best_cost numeric, best_supplier uuid, best_date date, units_month numeric, monthly numeric)
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH b AS (
    SELECT it.product_id, pu.supplier_id, pu.purchase_date, pu.created_at, it.landed_cost
      FROM public.acc_purchase_items it JOIN public.acc_purchases pu ON pu.seller_id = it.seller_id AND pu.id = it.purchase_id
     WHERE pu.seller_id = app.current_seller_id() AND pu.status = 'posted' AND pu.purchase_date > p_as_of - 180 AND pu.purchase_date <= p_as_of),
  last AS (SELECT DISTINCT ON (b.product_id) b.product_id, b.supplier_id, b.landed_cost FROM b ORDER BY b.product_id, b.purchase_date DESC, b.created_at DESC),
  best AS (SELECT DISTINCT ON (b.product_id) b.product_id, b.supplier_id, b.landed_cost, b.purchase_date
             FROM b JOIN last l ON l.product_id = b.product_id AND b.supplier_id <> l.supplier_id
            ORDER BY b.product_id, b.landed_cost, b.purchase_date DESC),
  u AS (SELECT it.product_id, sum(it.quantity) / 3.0 AS units FROM public.invoice_items it
          JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
         WHERE it.seller_id = app.current_seller_id() AND i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1)
         GROUP BY 1)
  SELECT l.product_id, l.landed_cost, l.supplier_id, s.landed_cost, s.supplier_id, s.purchase_date, round(u.units, 1), round((l.landed_cost - s.landed_cost) * u.units)
    FROM last l JOIN best s ON s.product_id = l.product_id JOIN u ON u.product_id = l.product_id
    JOIN public.products p ON p.seller_id = app.current_seller_id() AND p.id = l.product_id AND p.is_active
   WHERE l.landed_cost > s.landed_cost * 1.03 AND u.units > 0
$function$;
ALTER FUNCTION app.purchase_gaps(date) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA app FROM app_definer;
REVOKE ALL ON FUNCTION app.purchase_gaps(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_gaps(date) TO authenticated, app_worker;

-- the list behind the tool: the owner sees the suppliers and the prices; the supporter the products and the sums
CREATE FUNCTION public.purchase_savings(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_owner boolean := app.current_seller_role() = 'owner';
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش این فهرست را می‌بینند.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT jsonb_build_object('as_of', p_as_of, 'monthly', coalesce(sum(g.monthly), 0), 'products', count(*), 'owner_only_details', NOT v_owner,
      'rule', 'last purchase cost (posted, 180 days) over another supplier''s lowest by more than 3%: (last − lowest) × units sold a month (90 days ÷ 3)',
      'items', coalesce(jsonb_agg(jsonb_build_object('product', pr.name, 'monthly', g.monthly, 'units_month', g.units_month)
                 || CASE WHEN v_owner THEN jsonb_build_object('last_cost', g.last_cost, 'best_cost', g.best_cost, 'best_date', g.best_date,
                      'last_supplier', (SELECT s.name FROM public.suppliers s WHERE s.id = g.last_supplier),
                      'best_supplier', (SELECT s.name FROM public.suppliers s WHERE s.id = g.best_supplier)) ELSE '{}'::jsonb END
               ORDER BY g.monthly DESC), '[]'::jsonb))
    FROM app.purchase_gaps(p_as_of) g JOIN public.products pr ON pr.id = g.product_id);
END
$function$;
GRANT EXECUTE ON FUNCTION public.purchase_savings(date) TO authenticated;

-- 3. The goal's profit and the store's costs over the same days: expenses from the books (the owner's; cost of goods
-- left out, it is in the profit already), else the monthly fixed costs prorated; the expense accounts that rose.
CREATE FUNCTION public.goal_costs(p_start date, p_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_owner boolean := app.current_seller_role() = 'owner'; v_to date := least(p_as_of, p_end); v_days integer; v_all integer;
  v_profit numeric; v_exp numeric := 0; v_entries integer := 0; v_fixed numeric; v_src text; v_period_exp numeric; v_rises jsonb := '[]';
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش هزینه‌ها را می‌بینند.' USING ERRCODE = '42501'; END IF;
  IF p_start IS NULL OR p_end < p_start OR v_to < p_start THEN RETURN NULL; END IF;
  v_days := v_to - p_start + 1; v_all := p_end - p_start + 1;
  SELECT coalesce(sum(i.net_profit), 0) INTO v_profit FROM public.v_valid_invoices i
   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_start) AND i.purchased_at < app.day_start(v_to + 1);
  SELECT a.monthly_fixed_costs INTO v_fixed FROM public.analytics_settings a;
  IF v_owner THEN
    SELECT coalesce(sum(l.debit - l.credit), 0), count(DISTINCT e.id) INTO v_exp, v_entries
      FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
      JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
     WHERE a.type = 'expense' AND a.kind NOT IN ('cogs', 'inventory_adjustment') AND e.entry_date BETWEEN p_start AND v_to;
    -- what rose: an expense account's 30-day rate now against the 90 days before (from 14 days in; at least 10% and 100,000)
    IF v_days >= 14 THEN
      SELECT coalesce(jsonb_agg(jsonb_build_object('account', x.name, 'now_monthly', round(x.now30), 'before_monthly', round(x.before30)) ORDER BY x.now30 - x.before30 DESC), '[]')
        INTO v_rises
        FROM (SELECT a.name,
                     sum(l.debit - l.credit) FILTER (WHERE e.entry_date BETWEEN p_start AND v_to) * 30.0 / v_days AS now30,
                     coalesce(sum(l.debit - l.credit) FILTER (WHERE e.entry_date BETWEEN p_start - 90 AND p_start - 1), 0) / 3.0 AS before30
                FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
                JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
               WHERE a.type = 'expense' AND a.kind NOT IN ('cogs', 'inventory_adjustment') AND e.entry_date BETWEEN p_start - 90 AND v_to
               GROUP BY a.id, a.name) x
       WHERE x.now30 > x.before30 * 1.1 AND x.now30 - x.before30 >= 100000;
    END IF;
  END IF;
  v_src := CASE WHEN v_entries > 0 THEN 'books' WHEN coalesce(v_fixed, 0) > 0 THEN 'fixed' ELSE 'none' END;
  IF v_src = 'fixed' THEN v_exp := round(v_fixed * v_days / 30.44); END IF;
  v_period_exp := CASE v_src WHEN 'books' THEN round(v_exp * v_all / v_days) WHEN 'fixed' THEN round(v_fixed * v_all / 30.44) END;
  RETURN jsonb_build_object('from', p_start, 'to', v_to, 'days', v_days, 'period_days', v_all, 'profit', round(v_profit),
    'source', v_src, 'expenses', round(v_exp), 'after', round(v_profit - v_exp), 'fixed_monthly', v_fixed,
    'period_expenses', v_period_exp, 'books_owner_only', NOT v_owner, 'rises', v_rises,
    'rule', 'profit = the goal''s (valid completed invoices); expenses = expense accounts of the books in the same days, cost of goods left out (it is in the profit); without entries: the monthly fixed costs × days ÷ 30.44; for the whole period: at the same daily rate');
END
$function$;
GRANT EXECUTE ON FUNCTION public.goal_costs(date, date, date) TO authenticated;

CREATE OR REPLACE FUNCTION public.operator_set_goal_settings(p jsonb)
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
    gap_days = coalesce((p ->> 'gap_days')::smallint, gap_days), cash_over_pct = coalesce((p ->> 'cash_over_pct')::numeric, cash_over_pct),
    new_store_pct = coalesce((p ->> 'new_store_pct')::smallint, new_store_pct),
    updated_at = now();
  INSERT INTO public.operator_audit (user_id, action, detail) VALUES (app.current_user_id(), 'goal_settings.set', p);
EXCEPTION WHEN check_violation OR invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها خارج از محدوده است: حاشیه ۰ تا ۵۰٪، پوشش ۱ تا ۳ برابر، دوره ناموفق ۵ تا ۵۰٪، روز شروع ۳ تا ۲۰، فوری بعد از ۱ تا ۷ روز، مهلت تصمیم ۱ تا ۱۴ روز، روز بی‌فاکتور ۰ تا ۱۰، اضافه صندوق ۰ تا ۱۰٪، فروشگاه تازه ۰ تا ۵۰٪.' USING ERRCODE = '22023';
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_guarantee_settle(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_as_of date := least(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  g public.profit_goals%ROWTYPE; v_actual numeric; v_committed numeric; v_late integer; v_months smallint; v_status text; v_sub boolean; v_rec jsonb; v_gap boolean;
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
    -- 0196: the sales of the period recorded in full (no busy day without an invoice, cash counted not over the books):
    -- the goal is judged on recorded sales, so a period recorded in part is never a guarantee month
    v_rec := app.recording_check(g.month_start, g.month_end);
    v_gap := NOT coalesce((v_rec ->> 'complete')::boolean, true);
    v_sub := EXISTS (SELECT 1 FROM public.subscriptions s WHERE s.seller_id = v_seller);
    v_status := CASE WHEN v_actual >= v_committed THEN 'reached' WHEN v_late > 0 OR v_months = 0 OR v_gap THEN 'not_eligible'
                     WHEN v_sub THEN 'granted' ELSE 'noted' END;
    INSERT INTO public.goal_guarantee_grants (seller_id, goal_id, committed, actual, status, months, evidence)
    VALUES (v_seller, g.id, v_committed, round(v_actual), v_status, CASE WHEN v_status = 'granted' THEN v_months ELSE 0 END,
            jsonb_build_object('period', jsonb_build_array(g.month_start, g.month_end), 'decisions_late', v_late, 'guarantee_months', v_months, 'recording', v_rec,
              'reason', CASE v_status WHEN 'reached' THEN 'the committed goal was reached'
                                      WHEN 'not_eligible' THEN CASE WHEN v_months = 0 THEN 'the guarantee is off' WHEN v_late > 0 THEN 'decisions waited more than ' || app.gs_decision_days() || ' days for the owner'
                                                                  ELSE 'the period''s sales were not recorded in full (busy days without an invoice, or cash counted over the books)' END
                                      WHEN 'noted' THEN 'missed; no subscription to extend (a store the operator runs)'
                                      ELSE 'missed though every decision was taken within 3 days' END,
              'rule', 'judged 7 days after the end on valid completed invoices; granted when actual < committed, no decision waited over ' || app.gs_decision_days() || ' days and the sales were recorded in full'));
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

CREATE OR REPLACE FUNCTION public.support_tasks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_week date := app.week_start(p_as_of); v_tasks jsonb := '[]'; v_full boolean;
  v_last timestamptz; v_before integer; g public.profit_goals%ROWTYPE; v_actual numeric; v_pace numeric;
  v_wait_c integer; v_wait_s integer; v_wait_b integer; v_stopped numeric; v_inq integer; v_cart integer; v_ends timestamptz;
  v_sold integer; v_nocost integer; v_cust integer; v_reach integer; v_late boolean; v_wait interval; v_rec jsonb;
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

  -- 0196: daily: sales recorded in part in the last 14 days — busy days of the store without an invoice, or cash
  -- counted over the books (a sale without its invoice); the goal and the guarantee are judged on recorded sales
  v_rec := app.recording_check(p_as_of - 14, p_as_of - 1);
  IF coalesce((v_rec ->> 'silent_n')::integer, 0) > 0 OR coalesce((v_rec ->> 'cash_over_found')::boolean, false) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'recording_gap', 'kind', 'daily', 'priority', 1, 'link', '/goal#recording-h',
      'title', 'فروش کامل ثبت نشده است',
      'why', concat_ws(' ',
        CASE WHEN (v_rec ->> 'silent_n')::integer > 0 THEN format('در ۱۴ روز اخیر %s روز که فروشگاه معمولاً دست‌کم ۳ فاکتور دارد، بی‌فاکتور مانده است.', (v_rec ->> 'silent_n')::integer) END,
        CASE WHEN (v_rec ->> 'cash_over_found')::boolean THEN 'شمارش صندوق بیشتر از دفتر بوده است؛ یعنی فروشی بی‌فاکتور مانده.' END,
        'هدف و ضمانت هدف فقط با فروش ثبت‌شده سنجیده می‌شوند.'),
      'action', CASE WHEN v_full THEN 'فاکتورهای آن روزها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'از مالک بخواهید فروش آن روزها را ثبت کند.' END);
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

CREATE OR REPLACE FUNCTION public.goal_scorecard(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_from date := p_as_of - p_days + 1;
  h record; v_cr jsonb; v_ta jsonb;
  v_promise jsonb := '{}'; v_rows jsonb := '[]';
  x record;
BEGIN
  IF p_days NOT BETWEEN 7 AND 120 THEN RAISE EXCEPTION 'days must be 7 to 120' USING ERRCODE = '22023'; END IF;
  -- the promise kept nearest to the start of the period (within a week)
  SELECT g.as_of, g.levers INTO h FROM public.goal_lever_history g
   WHERE g.as_of BETWEEN p_as_of - p_days - 7 AND p_as_of - p_days + 7
   ORDER BY abs(g.as_of - (p_as_of - p_days)), g.as_of LIMIT 1;
  IF FOUND THEN
    SELECT jsonb_object_agg(l ->> 'key', round((l ->> 'monthly')::numeric * p_days / 30 + (l ->> 'once')::numeric))
      INTO v_promise FROM jsonb_array_elements(h.levers) l;
  END IF;

  v_cr := public.call_results(p_days);
  v_ta := public.till_addon_results(p_days);

  FOR x IN
    WITH sb AS (
      SELECT CASE WHEN s.kind = 'manual_winback' THEN 'winback' WHEN s.kind = 'replenishment' THEN 'replenish'
                  WHEN s.kind = 'abandoned_cart' THEN 'carts' WHEN s.kind LIKE 'inquiry_%' THEN 'inquiries' ELSE 'campaigns' END AS key,
             sum(s.incremental_net_profit) FILTER (WHERE s.measured > 0) AS profit, sum(s.campaigns) AS uses, sum(s.measured) AS measured
        FROM public.action_scoreboard(p_days) s GROUP BY 1
    ), pc AS (
      SELECT CASE WHEN r.new_price > r.old_price THEN 'price' ELSE 'markdown' END AS key,
             sum(r.profit_effect_per_day * least(p_days, greatest(1, p_as_of - r.changed_at::date))) AS profit, count(*) AS uses
        FROM public.price_change_results(p_as_of) r
       WHERE r.changed_at >= app.day_start(v_from) AND r.changed_at < app.day_start(p_as_of + 1) AND r.new_price <> r.old_price
       GROUP BY 1
    ), acq AS (
      SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0) AS profit, count(DISTINCT g.customer_id) AS uses
        FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
        JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
         AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
       WHERE g.new_customer
    ), pre AS (   -- 0174: pre-order pick-ups in the period (the same number bought from the item's category around its arrival)
      SELECT coalesce(sum(pk.net_profit), 0) AS profit, count(*) FILTER (WHERE pk.picked_up) AS picked
        FROM app.preorder_pickups(p_as_of) pk
       WHERE pk.picked_up AND pk.bought_at >= app.day_start(v_from) AND pk.bought_at < app.day_start(p_as_of + 1)
    ), k(key) AS (
      VALUES ('calls'), ('winback'), ('till'), ('price'), ('replenish'), ('inquiries'), ('carts'), ('acquisition'), ('campaigns'),
             ('markdown'), ('preorders'), ('bundles'), ('wholesale'), ('leaks'), ('costs')   -- 0196: «خرید ارزان‌تر», not measured yet
    )
    SELECT k.key,
           CASE k.key
             WHEN 'calls' THEN (v_cr ->> 'net_profit')::numeric
             WHEN 'till' THEN (v_ta ->> 'net_profit')::numeric
             WHEN 'acquisition' THEN (SELECT round(profit) FROM acq)
             WHEN 'price' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'price')
             WHEN 'markdown' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'markdown')
             WHEN 'preorders' THEN (SELECT round(profit) FROM pre) WHEN 'bundles' THEN NULL WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL WHEN 'costs' THEN NULL
             ELSE (SELECT round(profit) FROM sb WHERE sb.key = k.key) END AS realized,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN 'measured'
                WHEN k.key IN ('calls', 'till', 'price', 'markdown', 'acquisition', 'preorders') THEN 'observed' ELSE 'not_measured' END AS basis,
           CASE k.key
             WHEN 'calls' THEN coalesce((v_cr ->> 'calls')::integer, 0) + coalesce((v_cr ->> 'messages')::integer, 0)
             WHEN 'till' THEN coalesce((v_ta ->> 'shown')::integer, 0)
             WHEN 'acquisition' THEN (SELECT uses FROM acq)
             WHEN 'price' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'price'), 0)
             WHEN 'markdown' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'markdown'), 0)
             WHEN 'preorders' THEN (SELECT count(*) FROM public.preorder_reservations r
                                     WHERE r.created_at >= app.day_start(v_from) AND r.created_at < app.day_start(p_as_of + 1))
             WHEN 'bundles' THEN (SELECT count(*) FROM public.bundle_offers b WHERE b.status = 'approved'
                                   AND b.decided_at >= app.day_start(v_from) AND b.decided_at < app.day_start(p_as_of + 1))
             WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL WHEN 'costs' THEN NULL
             ELSE coalesce((SELECT uses FROM sb WHERE sb.key = k.key), 0) END AS uses,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN (SELECT measured FROM sb WHERE sb.key = k.key) END AS measured
      FROM k
  LOOP
    v_rows := v_rows || jsonb_build_object('key', x.key, 'promised', v_promise -> x.key, 'realized', x.realized,
                                           'basis', x.basis, 'uses', x.uses, 'measured', x.measured);
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'days', p_days, 'from', v_from, 'promise_as_of', h.as_of, 'tools', v_rows,
    'rule', 'promised: the night''s promise kept nearest to the start (±7 days) × days/30, one-offs whole; realized: '
            || 'measured = incremental net profit against the control group; observed = the result without a control group; '
            || 'not_measured = no measure yet');
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer; u_ids uuid[]; u_gap numeric; u_n integer; u_val numeric;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- 0196: buy cheaper — a product whose last purchase cost more than another supplier charged in 180 days (over 3%):
  -- (last cost − that supplier's cost) × units sold a month, half assumed recovered. One remedy per product, and this
  -- one first (it costs the customers nothing): such products are left out of the price tool and of the leaks below.
  -- The owner's books, through app.purchase_gaps (totals only): the same for the owner and the supporter.
  u_ids := '{}'; u_gap := 0; u_n := 0;
  IF app.sees_owner_views() THEN
    SELECT coalesce(array_agg(x.product_id), '{}'), coalesce(round(sum(x.monthly)), 0), count(*) INTO u_ids, u_gap, u_n FROM app.purchase_gaps(p_as_of) x;
  END IF;
  u_val := round(u_gap * 0.5);

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0 AND NOT (product_id = ANY (u_ids));
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'inquiries')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'inquiries')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids)) AND NOT (p.id = ANY (u_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5),
    jsonb_build_object('key', 'costs', 'monthly', u_val, 'basis', CASE WHEN u_val > 0 THEN 'assumed' ELSE 'none' END,
                       'products', u_n, 'gap', u_gap, 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val + u_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

-- +migrate Down

-- the bodies before (they use none of the new functions)

CREATE OR REPLACE FUNCTION public.operator_set_goal_settings(p jsonb)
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

CREATE OR REPLACE FUNCTION public.goal_scorecard(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_from date := p_as_of - p_days + 1;
  h record; v_cr jsonb; v_ta jsonb;
  v_promise jsonb := '{}'; v_rows jsonb := '[]';
  x record;
BEGIN
  IF p_days NOT BETWEEN 7 AND 120 THEN RAISE EXCEPTION 'days must be 7 to 120' USING ERRCODE = '22023'; END IF;
  -- the promise kept nearest to the start of the period (within a week)
  SELECT g.as_of, g.levers INTO h FROM public.goal_lever_history g
   WHERE g.as_of BETWEEN p_as_of - p_days - 7 AND p_as_of - p_days + 7
   ORDER BY abs(g.as_of - (p_as_of - p_days)), g.as_of LIMIT 1;
  IF FOUND THEN
    SELECT jsonb_object_agg(l ->> 'key', round((l ->> 'monthly')::numeric * p_days / 30 + (l ->> 'once')::numeric))
      INTO v_promise FROM jsonb_array_elements(h.levers) l;
  END IF;

  v_cr := public.call_results(p_days);
  v_ta := public.till_addon_results(p_days);

  FOR x IN
    WITH sb AS (
      SELECT CASE WHEN s.kind = 'manual_winback' THEN 'winback' WHEN s.kind = 'replenishment' THEN 'replenish'
                  WHEN s.kind = 'abandoned_cart' THEN 'carts' WHEN s.kind LIKE 'inquiry_%' THEN 'inquiries' ELSE 'campaigns' END AS key,
             sum(s.incremental_net_profit) FILTER (WHERE s.measured > 0) AS profit, sum(s.campaigns) AS uses, sum(s.measured) AS measured
        FROM public.action_scoreboard(p_days) s GROUP BY 1
    ), pc AS (
      SELECT CASE WHEN r.new_price > r.old_price THEN 'price' ELSE 'markdown' END AS key,
             sum(r.profit_effect_per_day * least(p_days, greatest(1, p_as_of - r.changed_at::date))) AS profit, count(*) AS uses
        FROM public.price_change_results(p_as_of) r
       WHERE r.changed_at >= app.day_start(v_from) AND r.changed_at < app.day_start(p_as_of + 1) AND r.new_price <> r.old_price
       GROUP BY 1
    ), acq AS (
      SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0) AS profit, count(DISTINCT g.customer_id) AS uses
        FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
        JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
         AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
       WHERE g.new_customer
    ), pre AS (   -- 0174: pre-order pick-ups in the period (the same number bought from the item's category around its arrival)
      SELECT coalesce(sum(pk.net_profit), 0) AS profit, count(*) FILTER (WHERE pk.picked_up) AS picked
        FROM app.preorder_pickups(p_as_of) pk
       WHERE pk.picked_up AND pk.bought_at >= app.day_start(v_from) AND pk.bought_at < app.day_start(p_as_of + 1)
    ), k(key) AS (
      VALUES ('calls'), ('winback'), ('till'), ('price'), ('replenish'), ('inquiries'), ('carts'), ('acquisition'), ('campaigns'),
             ('markdown'), ('preorders'), ('bundles'), ('wholesale'), ('leaks')
    )
    SELECT k.key,
           CASE k.key
             WHEN 'calls' THEN (v_cr ->> 'net_profit')::numeric
             WHEN 'till' THEN (v_ta ->> 'net_profit')::numeric
             WHEN 'acquisition' THEN (SELECT round(profit) FROM acq)
             WHEN 'price' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'price')
             WHEN 'markdown' THEN (SELECT round(profit) FROM pc WHERE pc.key = 'markdown')
             WHEN 'preorders' THEN (SELECT round(profit) FROM pre) WHEN 'bundles' THEN NULL WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL
             ELSE (SELECT round(profit) FROM sb WHERE sb.key = k.key) END AS realized,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN 'measured'
                WHEN k.key IN ('calls', 'till', 'price', 'markdown', 'acquisition', 'preorders') THEN 'observed' ELSE 'not_measured' END AS basis,
           CASE k.key
             WHEN 'calls' THEN coalesce((v_cr ->> 'calls')::integer, 0) + coalesce((v_cr ->> 'messages')::integer, 0)
             WHEN 'till' THEN coalesce((v_ta ->> 'shown')::integer, 0)
             WHEN 'acquisition' THEN (SELECT uses FROM acq)
             WHEN 'price' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'price'), 0)
             WHEN 'markdown' THEN coalesce((SELECT uses FROM pc WHERE pc.key = 'markdown'), 0)
             WHEN 'preorders' THEN (SELECT count(*) FROM public.preorder_reservations r
                                     WHERE r.created_at >= app.day_start(v_from) AND r.created_at < app.day_start(p_as_of + 1))
             WHEN 'bundles' THEN (SELECT count(*) FROM public.bundle_offers b WHERE b.status = 'approved'
                                   AND b.decided_at >= app.day_start(v_from) AND b.decided_at < app.day_start(p_as_of + 1))
             WHEN 'wholesale' THEN NULL WHEN 'leaks' THEN NULL
             ELSE coalesce((SELECT uses FROM sb WHERE sb.key = k.key), 0) END AS uses,
           CASE WHEN k.key IN ('winback', 'replenish', 'carts', 'inquiries', 'campaigns') THEN (SELECT measured FROM sb WHERE sb.key = k.key) END AS measured
      FROM k
  LOOP
    v_rows := v_rows || jsonb_build_object('key', x.key, 'promised', v_promise -> x.key, 'realized', x.realized,
                                           'basis', x.basis, 'uses', x.uses, 'measured', x.measured);
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'days', p_days, 'from', v_from, 'promise_as_of', h.as_of, 'tools', v_rows,
    'rule', 'promised: the night''s promise kept nearest to the start (±7 days) × days/30, one-offs whole; realized: '
            || 'measured = incremental net profit against the control group; observed = the result without a control group; '
            || 'not_measured = no measure yet');
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_levers(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_np90 numeric; v_n90 integer; v_rev90 numeric; v_per_order numeric; v_margin numeric;
  v_late integer; v_reach integer; v_sb record; v_cr jsonb; v_ta jsonb; v_inq jsonb; v_cart jsonb;
  v_rules integer; v_unit numeric; v_share numeric; v_acc numeric;
  w_val numeric; w_basis text; w_rate numeric; c_val numeric; c_basis text; c_rate numeric; c_per numeric; c_n integer; t_val numeric; t_basis text;
  p_val numeric; p_n integer; p_worst numeric;
  r_due integer; r_val numeric;
  i_open integer; i_rate numeric; i_basis text; i_val numeric;
  k_open integer; k_rate numeric; k_basis text; k_avg numeric; k_val numeric;
  a_val numeric; a_people integer;
  m_val numeric; m_kinds jsonb;
  d_val numeric; d_n integer;
  l_stale numeric; l_stale_n integer; l_below integer; l_disc numeric; l_disc_n integer; l_disc_net numeric; l_val numeric; l_owner boolean;
  p_ids uuid[]; p_comp integer;
  pr_units integer; pr_people integer; pr_items integer; pr_val numeric; pr_rate numeric; pr_basis text; pr_past integer; pr_picked integer;
  r_basis text; r_rate numeric; v_rb record;
  b_n integer; b_live integer; b_val numeric; b_cap numeric;
  h_e jsonb; h_gross numeric; h_tier numeric; h_tiers boolean; h_excess numeric; h_val numeric;
  v_levers jsonb; v_dead integer; v_cash numeric; v_uses jsonb; v_counted_m numeric; v_counted_o numeric; v_card jsonb; v_ratio jsonb;
BEGIN
  SELECT coalesce(sum(net_profit), 0), count(*), coalesce(sum(total_amount), 0) INTO v_np90, v_n90, v_rev90 FROM public.v_valid_invoices
   WHERE status = 'completed' AND purchased_at >= app.day_start(p_as_of) - interval '90 days' AND purchased_at < app.day_start(p_as_of + 1);
  v_per_order := CASE WHEN v_n90 > 0 THEN v_np90 / v_n90 ELSE 0 END;
  v_margin := CASE WHEN v_rev90 > 0 THEN greatest(v_np90 / v_rev90, 0) ELSE 0 END;

  -- who the tools can reach (consent, not archived, not erased)
  SELECT count(*) FILTER (WHERE x.late AND x.phone), count(*) FILTER (WHERE x.segment IN ('At Risk', 'Churned') AND NOT (x.late AND x.phone))
    INTO v_late, v_reach
    FROM (SELECT r.segment,
                 r.lifetime_orders >= 2 AND r.ipi_days > 0 AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days AS late,
                 coalesce(cu.phone, '') <> '' AS phone
            FROM public.customer_rfm_fast(p_as_of) r JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
           WHERE cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL) x;

  -- win-back message: measured per contacted customer, else 10% x profit per order
  SELECT * INTO v_sb FROM public.action_scoreboard(365) s WHERE s.kind = 'manual_winback';
  IF v_sb.measured > 0 AND v_sb.treated >= 20 THEN
    w_basis := 'measured'; w_rate := v_sb.incremental_net_profit / v_sb.treated; w_val := greatest(round(v_reach * w_rate), 0);
  ELSE
    w_basis := 'assumed'; w_rate := 0.10; w_val := round(v_reach * 0.10 * v_per_order);
  END IF;

  -- calls to late regulars (5 a day x 26 days at most)
  v_cr := public.call_results(90);
  c_n := least(v_late, 130);
  IF (v_cr ->> 'reached')::integer >= 10 THEN
    c_basis := 'observed'; c_rate := (v_cr ->> 'buyers')::numeric / (v_cr ->> 'reached')::numeric;
    c_per := CASE WHEN (v_cr ->> 'buyers')::integer > 0 THEN (v_cr ->> 'net_profit')::numeric / (v_cr ->> 'buyers')::numeric ELSE v_per_order END;
  ELSE
    c_basis := 'assumed'; c_rate := 0.15; c_per := v_per_order;
  END IF;
  c_val := greatest(round(c_n * c_rate * c_per), 0);

  -- the add-on question at the till
  SELECT count(*), avg(unit_profit) INTO v_rules, v_unit FROM public.till_addon_rules();
  v_ta := public.till_addon_results(90);
  IF v_rules > 0 AND v_n90 > 0 THEN
    SELECT count(DISTINCT i.id)::numeric / v_n90 INTO v_share FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
       AND it.product_id IN (SELECT antecedent_id FROM public.till_addon_rules());
    IF (v_ta ->> 'shown')::integer >= 20 THEN t_basis := 'observed'; v_acc := (v_ta ->> 'accepted')::numeric / (v_ta ->> 'shown')::numeric;
    ELSE t_basis := 'assumed'; v_acc := 0.10; END IF;
    t_val := greatest(round(v_n90 / 3.0 * v_share * v_acc * v_unit), 0);
  ELSE
    t_basis := 'none'; t_val := 0; v_share := 0; v_acc := 0;
  END IF;

  -- price increases: per suggested step, halfway between its expected and its worst-case weekly gain (never below
  -- zero), from the store's own price response
  SELECT count(*), coalesce(sum(greatest((delta_np_per_week + worst_case_np_per_week) / 2, 0)), 0), coalesce(sum(worst_case_np_per_week), 0),
         coalesce(array_agg(product_id), '{}'), count(*) FILTER (WHERE competitor_median IS NOT NULL)
    INTO p_n, p_val, p_worst, p_ids, p_comp
    FROM public.price_increase_suggestions(p_as_of) WHERE delta_np_per_week > 0;
  p_val := round(p_val * 30 / 7);

  -- «time to buy again» reminders to customers due for a product they buy on a cycle
  SELECT coalesce(sum(due_customers), 0) INTO r_due FROM public.replenishment_report_fast(p_as_of) WHERE cycle_days IS NOT NULL;
  -- 0174: measured per reminded customer against the control group once 20+ were reminded, else 15% × profit per order
  SELECT * INTO v_rb FROM public.action_scoreboard(365) s WHERE s.kind = 'replenishment';
  IF v_rb.measured > 0 AND v_rb.treated >= 20 THEN
    r_basis := 'measured'; r_rate := v_rb.incremental_net_profit / v_rb.treated; r_val := greatest(round(r_due * r_rate), 0);
  ELSE
    r_basis := 'assumed'; r_rate := 0.15; r_val := round(r_due * 0.15 * v_per_order);
  END IF;

  -- inquiries still open (90 days): follow-up, at the store's own conversion when there is enough of it
  v_inq := public.inquiry_report(p_as_of, 90);
  i_open := coalesce((v_inq ->> 'open')::integer, 0);
  IF coalesce((v_inq ->> 'inquiries')::integer, 0) >= 20 THEN
    i_basis := 'observed'; i_rate := (v_inq ->> 'converted')::numeric / (v_inq ->> 'inquiries')::numeric;
  ELSE i_basis := 'assumed'; i_rate := 0.15; END IF;
  i_val := round(i_open / 3.0 * i_rate * v_per_order);

  -- website checkouts left unpaid (30 days): reminders, at the measured recovery when there is enough of it
  v_cart := public.abandoned_checkout_report(p_as_of, 30);
  k_open := coalesce((v_cart ->> 'open')::integer, 0);
  k_avg := CASE WHEN coalesce((v_cart ->> 'checkouts')::integer, 0) > 0 THEN (v_cart ->> 'value')::numeric / (v_cart ->> 'checkouts')::numeric ELSE 0 END;
  IF coalesce((v_cart ->> 'reminded')::integer, 0) >= 20 THEN
    k_basis := 'observed'; k_rate := (v_cart ->> 'reminded_recovered')::numeric / (v_cart ->> 'reminded')::numeric;
  ELSE k_basis := 'assumed'; k_rate := 0.10; END IF;
  k_val := round(k_open * k_rate * k_avg * v_margin);

  -- new customers from story/gift links and sales partners: their purchases' net profit (90 days), after commission
  SELECT coalesce(sum(i.net_profit * (1 - coalesce(l.commission_pct, 0) / 100.0)), 0), count(DISTINCT g.customer_id)
    INTO a_val, a_people
    FROM public.gift_claims g JOIN public.gift_links l ON l.seller_id = g.seller_id AND l.id = g.link_id
    JOIN public.v_valid_invoices i ON i.seller_id = g.seller_id AND i.customer_id = g.customer_id AND i.status = 'completed'
     AND i.purchased_at >= g.created_at AND i.purchased_at >= app.day_start(p_as_of) - interval '90 days' AND i.purchased_at < app.day_start(p_as_of + 1)
   WHERE g.new_customer;
  a_val := greatest(round(a_val / 3), 0);

  -- every other kind of campaign that paid off against its control group in the last year (VIP, birthday, cross-sell…)
  SELECT coalesce(sum(s.incremental_net_profit), 0) / 12, coalesce(jsonb_agg(jsonb_build_object('kind', s.kind, 'year', round(s.incremental_net_profit), 'treated', s.treated)), '[]')
    INTO m_val, m_kinds FROM public.action_scoreboard(365) s
   WHERE s.kind <> 'manual_winback' AND s.verdict = 'pays' AND s.incremental_net_profit > 0 AND s.enabled IS NOT FALSE;
  m_val := round(m_val);

  -- dead stock: the stepped markdown plan's expected gain over keeping it (one-off, not monthly)
  SELECT count(*), coalesce(sum(expected_delta_np), 0) INTO d_n, d_val FROM public.markdown_plan(p_as_of) WHERE expected_delta_np > 0;
  d_val := round(d_val);

  -- 0170: pre-orders: units reserved for items still on their way (arrival at most 14 days ago), at the store's margin of
  -- 90 days (a pre-order has no cost price), half of them assumed to turn into a sale (pick-ups are not recorded); one-off
  SELECT coalesce(sum(r.quantity), 0), count(r.id), count(DISTINCT p.id), coalesce(sum(r.quantity * p.price), 0)
    INTO pr_units, pr_people, pr_items, pr_val
    FROM public.preorders p JOIN public.preorder_reservations r ON r.seller_id = p.seller_id AND r.preorder_id = p.id
   WHERE p.active AND p.arrival_date >= p_as_of - 14;
  -- 0174: the store's own pick-up rate once 20+ reservations of items that arrived 30+ days ago can be judged
  -- (app.preorder_pickups: the same number bought from the item's category around its arrival), else 50%
  SELECT count(*), count(*) FILTER (WHERE x.picked_up) INTO pr_past, pr_picked
    FROM app.preorder_pickups(p_as_of) x WHERE x.judged;
  IF pr_past >= 20 THEN pr_basis := 'observed'; pr_rate := pr_picked::numeric / pr_past; ELSE pr_basis := 'assumed'; pr_rate := 0.5; END IF;
  pr_val := round(pr_val * v_margin * pr_rate);

  -- 0170: bundles proposed and waiting for the owner: per offer, ΔNetProfit per order of the first product
  -- = (c + u)·(m_B − d·p_B) − c·m_B with u half the unproven uplift cap (no bundle measured yet), at the first product's
  -- orders per week stored with the proposal (expected 4 weeks at the cap ÷ 4 ÷ the same Δ at the cap)
  b_cap := coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100;
  SELECT count(*) FILTER (WHERE bo.status = 'proposed'), count(*) FILTER (WHERE bo.status = 'approved'),
         coalesce(sum(CASE WHEN bo.status = 'proposed' AND x.d_cap > 0 AND x.d_half > 0 THEN x.e4 / 4 / x.d_cap * x.d_half * 30 / 7 END), 0)
    INTO b_n, b_live, b_val
    FROM public.bundle_offers bo
    CROSS JOIN LATERAL (
      SELECT (bo.evidence -> 'candidate' ->> 'expected_delta_4_weeks_at_cap')::numeric AS e4,
             (c.c + b_cap) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_cap,
             (c.c + b_cap / 2) * (c.m - bo.discount_pct / 100 * c.p) - c.c * c.m AS d_half
        FROM (SELECT (bo.evidence -> 'candidate' ->> 'c')::numeric AS c, (bo.evidence -> 'candidate' ->> 'm_b')::numeric AS m,
                     (bo.evidence -> 'candidate' ->> 'p_b')::numeric AS p) c) x
   WHERE bo.status IN ('proposed', 'approved');
  b_val := greatest(round(b_val), 0);

  -- 0170: wholesale: the hand discount given to wholesale buyers in 180 days beyond the first volume tier (the store's own,
  -- else the suggested 5%), per month; half of it assumed kept once fixed tiers replace bargaining
  h_e := public.wholesale_evidence(p_as_of);
  h_tiers := EXISTS (SELECT 1 FROM public.wholesale_settings);
  h_tier := coalesce((SELECT min((t ->> 'discount_pct')::numeric) FROM public.wholesale_settings w, jsonb_array_elements(w.tiers) t), 5);
  h_gross := coalesce((h_e ->> 'revenue')::numeric, 0) + coalesce((h_e ->> 'hand_discount')::numeric, 0);
  h_excess := greatest(coalesce((h_e ->> 'hand_discount')::numeric, 0) - h_tier / 100 * h_gross, 0);
  h_val := round(h_excess / 6 * 0.5);

  -- 0171: profit leaks (0147) the owner can stop, a month (30 days), without what other tools already count:
  -- purchase price up, sale price not ((new cost − cost on the books) × units sold), products the price tool suggests
  -- left out; members' hand discounts beyond twice the store's share, the wholesale tool's part taken off. Half assumed
  -- recovered. Lines at a loss (mostly these two, or dead stock cleared) and old credit (cash, not profit) are not added.
  -- The owner's tool only (the leaks are owner-only).
  l_owner := app.sees_owner_views();   -- 0183: the store's supporter reads it too
  l_stale := 0; l_stale_n := 0; l_below := 0; l_disc := 0; l_disc_n := 0;
  IF l_owner THEN
    SELECT coalesce(round(sum((p.replacement_cost - p.cost_price) * s.units)), 0), count(*), count(*) FILTER (WHERE p.sale_price <= p.replacement_cost)
      INTO l_stale, l_stale_n, l_below
      FROM public.products p
      JOIN (SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
              JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
             WHERE i.purchased_at >= app.day_start(p_as_of - 29) AND i.purchased_at < app.day_start(p_as_of + 1)
             GROUP BY 1) s ON s.product_id = p.id
     WHERE p.is_active AND p.replacement_cost > p.cost_price * 1.02 AND s.units > 0 AND NOT (p.id = ANY (p_ids));
    WITH b AS (SELECT * FROM public.team_scoreboard(p_as_of - 29, p_as_of) WHERE user_id IS NOT NULL),
    st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b)
    SELECT coalesce(sum(round((b.discount_share - st.share) * (b.revenue + b.manual_discount))), 0), count(*)
      INTO l_disc, l_disc_n
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03;
  END IF;
  l_disc_net := greatest(l_disc - h_excess / 6, 0);
  l_val := round((l_stale + l_disc_net) * 0.5);

  v_levers := jsonb_build_array(
    jsonb_build_object('key', 'calls', 'monthly', c_val, 'basis', c_basis, 'people', c_n, 'rate', round(c_rate, 3), 'per_buyer', round(c_per),
                       'reached_90', (v_cr ->> 'reached')::integer, 'buyers_90', (v_cr ->> 'buyers')::integer),
    jsonb_build_object('key', 'winback', 'monthly', w_val, 'basis', w_basis, 'people', v_reach,
                       'rate', CASE WHEN w_basis = 'assumed' THEN w_rate END, 'per_person', CASE WHEN w_basis = 'measured' THEN round(w_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_sb.treated, 0)),
    jsonb_build_object('key', 'till', 'monthly', t_val, 'basis', t_basis, 'rules', v_rules, 'share', round(v_share, 3),
                       'acceptance', round(v_acc, 3), 'unit_profit', round(coalesce(v_unit, 0)), 'shown_90', coalesce((v_ta ->> 'shown')::integer, 0)),
    jsonb_build_object('key', 'price', 'monthly', greatest(p_val, 0), 'basis', CASE WHEN p_n > 0 THEN 'estimated' ELSE 'none' END,
                       'products', p_n, 'worst_monthly', round(p_worst * 30 / 7), 'with_competitors', p_comp),
    jsonb_build_object('key', 'replenish', 'monthly', r_val, 'basis', CASE WHEN r_due > 0 THEN r_basis ELSE 'none' END, 'people', r_due,
                       'rate', CASE WHEN r_basis = 'assumed' THEN 0.15 END, 'per_person', CASE WHEN r_basis = 'measured' THEN round(r_rate) END,
                       'per_order', round(v_per_order), 'treated', coalesce(v_rb.treated, 0)),
    jsonb_build_object('key', 'inquiries', 'monthly', i_val, 'basis', CASE WHEN i_open > 0 THEN i_basis ELSE 'none' END, 'people', i_open,
                       'rate', round(i_rate, 3), 'per_order', round(v_per_order)),
    jsonb_build_object('key', 'carts', 'monthly', k_val, 'basis', CASE WHEN k_open > 0 THEN k_basis ELSE 'none' END, 'people', k_open,
                       'rate', round(k_rate, 3), 'avg_cart', round(k_avg), 'margin', round(v_margin, 3)),
    jsonb_build_object('key', 'acquisition', 'monthly', a_val, 'basis', CASE WHEN a_people > 0 THEN 'observed' ELSE 'none' END, 'people', a_people),
    jsonb_build_object('key', 'campaigns', 'monthly', m_val, 'basis', CASE WHEN m_val > 0 THEN 'measured' ELSE 'none' END, 'kinds', m_kinds),
    jsonb_build_object('key', 'markdown', 'monthly', 0, 'once', d_val, 'basis', CASE WHEN d_n > 0 THEN 'estimated' ELSE 'none' END, 'products', d_n),
    jsonb_build_object('key', 'preorders', 'monthly', 0, 'once', pr_val, 'basis', CASE WHEN pr_units > 0 THEN pr_basis ELSE 'none' END,
                       'units', pr_units, 'people', pr_people, 'items', pr_items, 'rate', round(pr_rate, 3), 'margin', round(v_margin, 3),
                       'judged', pr_past, 'picked_up', pr_picked),
    jsonb_build_object('key', 'bundles', 'monthly', b_val, 'basis', CASE WHEN b_val > 0 THEN 'assumed' ELSE 'none' END,
                       'proposed', b_n, 'live', b_live, 'uplift_pp', round(b_cap * 50, 1)),
    jsonb_build_object('key', 'wholesale', 'monthly', h_val, 'basis', CASE WHEN h_val > 0 THEN 'assumed' ELSE 'none' END,
                       'buyers', coalesce((h_e ->> 'buyers')::integer, 0), 'orders', coalesce((h_e ->> 'orders')::integer, 0),
                       'hand_discount', coalesce((h_e ->> 'hand_discount')::numeric, 0), 'share', (h_e ->> 'hand_discount_share')::numeric,
                       'tier_pct', h_tier, 'tiers_set', h_tiers, 'rate', 0.5),
    jsonb_build_object('key', 'leaks', 'monthly', l_val, 'basis', CASE WHEN l_val > 0 THEN 'assumed' ELSE 'none' END,
                       'stale_products', l_stale_n, 'stale_amount', l_stale, 'below_cost', l_below,
                       'discount_members', l_disc_n, 'discount_amount', l_disc, 'discount_net', round(l_disc_net), 'rate', 0.5));
  -- 0176: what the goal counts of each tool — by the strength of its evidence (measured against a control group 100%,
  -- observed or estimated from the store's own data 50%, assumed 25%) and only when it was used in the last 90 days
  -- (a tool never used counts nothing: «if you start, up to X»). The tool's own figure stays as its potential.
  v_card := public.goal_scorecard(p_as_of, 90);
  SELECT jsonb_object_agg(t ->> 'key', t -> 'uses') INTO v_uses FROM jsonb_array_elements(v_card -> 'tools') t;
  -- 0177: what a tool really brought against what it promised (kept 90 days ago), at most 1: a tool that brought half its
  -- promise counts half from now on; no promise kept or nothing measured yet: no change
  SELECT coalesce(jsonb_object_agg(t ->> 'key', round(least(greatest((t ->> 'realized')::numeric / (t ->> 'promised')::numeric, 0), 1), 3)), '{}')
    INTO v_ratio FROM jsonb_array_elements(v_card -> 'tools') t
   WHERE t ->> 'realized' IS NOT NULL AND coalesce((t ->> 'promised')::numeric, 0) > 0;
  SELECT jsonb_agg(x || jsonb_build_object('weight', w, 'unused', unused, 'realized_ratio', v_ratio -> (x ->> 'key'),
                                           'counted_monthly', round((x ->> 'monthly')::numeric * w),
                                           'counted_once', round(coalesce((x ->> 'once')::numeric, 0) * w)))
    INTO v_levers
    FROM (SELECT x, (v_uses ->> (x ->> 'key')) = '0' AS unused,
                 CASE WHEN (v_uses ->> (x ->> 'key')) = '0' THEN 0
                      ELSE CASE x ->> 'basis' WHEN 'measured' THEN 1 WHEN 'observed' THEN 0.5 WHEN 'estimated' THEN 0.5 WHEN 'assumed' THEN 0.25 ELSE 0 END
                           * coalesce((v_ratio ->> (x ->> 'key'))::numeric, 1) END AS w
            FROM jsonb_array_elements(v_levers) x) z;
  SELECT coalesce(sum((x ->> 'counted_monthly')::numeric), 0), coalesce(sum((x ->> 'counted_once')::numeric), 0)
    INTO v_counted_m, v_counted_o FROM jsonb_array_elements(v_levers) x;
  SELECT jsonb_agg(x ORDER BY (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) DESC, x ->> 'key') INTO v_levers FROM jsonb_array_elements(v_levers) x;

  SELECT count(*), coalesce(sum(ii.on_hand * p.cost_price), 0) INTO v_dead, v_cash
    FROM public.inventory_intelligence(p_as_of) ii JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
   WHERE ii.is_dead_stock AND ii.on_hand > 0;

  RETURN jsonb_build_object('as_of', p_as_of, 'orders_90', v_n90, 'revenue_90', v_rev90, 'profit_90', v_np90, 'per_order', round(v_per_order),
    'margin', round(v_margin, 4), 'levers', v_levers,
    'monthly_total', c_val + w_val + t_val + greatest(p_val, 0) + r_val + i_val + k_val + a_val + m_val + b_val + h_val + l_val, 'once_total', d_val + pr_val,
    'counted_monthly_total', v_counted_m, 'counted_once_total', v_counted_o,
    'dead_stock', jsonb_build_object('products', v_dead, 'cash', round(v_cash)));
END
$function$;

DROP FUNCTION IF EXISTS public.goal_costs(date, date, date);
DROP FUNCTION IF EXISTS public.purchase_savings(date);
DROP FUNCTION IF EXISTS public.goal_recording(date);
DROP FUNCTION IF EXISTS app.purchase_gaps(date);
DROP FUNCTION IF EXISTS app.recording_check(date, date);
DROP FUNCTION IF EXISTS app.gs_gap_days();
DROP FUNCTION IF EXISTS app.gs_cash_over_share();
DROP FUNCTION IF EXISTS app.gs_new_store_down();
ALTER TABLE public.goal_settings DROP COLUMN IF EXISTS gap_days, DROP COLUMN IF EXISTS cash_over_pct, DROP COLUMN IF EXISTS new_store_pct;
