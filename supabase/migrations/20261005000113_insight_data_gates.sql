-- =============================================================================
-- 20261005000113_insight_data_gates
-- No insight without enough data. A finding that reaches the owner as a
-- decision must stand on enough observations, recent data and a conservative
-- estimate; what is held back is counted with its reason, never shown as an
-- analysis.
-- - app.monthly_price_rise(seller, as_of): the store's monthly price rise only
--   from 3 complete periods with at least 5 matched products each; else none.
--   The buy plan (buying ahead) and the credit cost use it (before: any one
--   period, however few products matched).
-- - price_increase_suggestions: 'raise_pays' only when the gain holds at the
--   most price-sensitive end of the 95% range; a gain only at the central
--   estimate is 'uncertain' (shown as not proven). The step is chosen among
--   the robust ones first.
-- - refresh_insights, gates per feature (the thresholds are in the evidence):
--   * fresh data: sales-based findings wait while the last valid invoice is
--     more than 14 days before as_of (an import that stopped looks like dead
--     stock and falling demand);
--   * pricing: a measured response (product or category: 12 weeks, 4 with a
--     discount), at least one unit a week, and a gain at the worst case; the
--     expected value is the worst case (the central one is in the data);
--     below cost: sold in the period, the value is the loss per unit avoided;
--   * dead stock: a measured response;
--   * product P&L: at least 10 units sold in the 90 days;
--   * scoreboard: switched off automatically only when the whole 95% range is
--     below zero (2+ measured campaigns); the rule-only "3 not positive"
--     waits for the owner;
--   * credit: credit_costs_more only at 100,000 toman or more and with 2+
--     purchases in 365 days (else the profit it is compared with is unknown);
--   * competitors: stale observations are not alerts.
-- - public.insight_runs: per night and feature, how many candidates were
--   checked, raised and held, and why (the page says it).
-- Down: the previous functions; app.monthly_price_rise and insight_runs dropped.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA app TO app_definer;

CREATE OR REPLACE FUNCTION app.monthly_price_rise(p_seller uuid, p_as_of date)
 RETURNS TABLE (pi numeric, periods integer, min_matched integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- the last 3 periods of the store's own price index (0097), each with at least 5 matched products; else no rate
  SELECT CASE WHEN count(x.change) = 3 AND min(x.matched) >= 5 THEN avg(x.change) END, count(x.change)::integer, min(x.matched)::integer
  FROM app.price_index_rows(p_as_of, 4) x
  WHERE x.seller_id = p_seller AND x.period BETWEEN 1 AND 3 AND x.change IS NOT NULL
$function$;
COMMENT ON FUNCTION app.monthly_price_rise(uuid, date) IS 'monthly price rise from 3 periods with 5+ matched products each, else NULL (0113)';
REVOKE ALL ON FUNCTION app.monthly_price_rise(uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.monthly_price_rise(uuid, date) TO authenticated, app_definer;

CREATE TABLE public.insight_runs (
  seller_id uuid NOT NULL REFERENCES public.sellers (id),
  as_of     date NOT NULL,
  feature   text NOT NULL CONSTRAINT insight_runs_feature_check
              CHECK (feature IN ('pricing', 'dead_stock', 'product_pnl', 'scoreboard', 'buy_plan', 'credit', 'competitors')),
  checked   integer NOT NULL,
  raised    integer NOT NULL,
  held      jsonb NOT NULL DEFAULT '{}',
  gates     jsonb NOT NULL DEFAULT '{}',
  ran_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, as_of, feature)
);
COMMENT ON TABLE public.insight_runs IS 'per night and feature: candidates checked, raised as insights and held back for too little data, with why (0113)';
CREATE INDEX idx_insight_runs_seller_ran ON public.insight_runs (seller_id, ran_at);
ALTER TABLE public.insight_runs ENABLE ROW LEVEL SECURITY;
CREATE POLICY insight_runs_tenant_select ON public.insight_runs FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (feature <> 'credit' OR (SELECT app.current_seller_role()) = 'owner'));
CREATE POLICY insight_runs_definer_tenant ON public.insight_runs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.insight_runs FROM anon, authenticated;
GRANT SELECT ON public.insight_runs TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.insight_runs TO app_definer;
CREATE TRIGGER insight_runs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.insight_runs
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

CREATE OR REPLACE FUNCTION app.insight_run_log(p_seller uuid, p_as_of date, p_feature text, p_checked integer, p_raised integer,
  p_held jsonb, p_gates jsonb)
 RETURNS void
 LANGUAGE sql
 SET search_path TO ''
AS $function$
  INSERT INTO public.insight_runs (seller_id, as_of, feature, checked, raised, held, gates, ran_at)
  VALUES (p_seller, p_as_of, p_feature, p_checked, p_raised, coalesce(p_held, '{}'), coalesce(p_gates, '{}'), now())
  ON CONFLICT (seller_id, as_of, feature) DO UPDATE
    SET checked = EXCLUDED.checked, raised = EXCLUDED.raised, held = EXCLUDED.held, gates = EXCLUDED.gates, ran_at = now()
$function$;
ALTER FUNCTION app.insight_run_log(uuid, date, text, integer, integer, jsonb, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.insight_run_log(uuid, date, text, integer, integer, jsonb, jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.price_increase_suggestions(p_as_of date)
 RETURNS TABLE(product_id uuid, sku text, product_name text, price numeric, cost numeric, weekly_units numeric, source text, competitor_median numeric, proposed_price numeric, step_pct numeric, delta_np_per_week numeric, worst_case_np_per_week numeric, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (
    SELECT * FROM public.product_discount_response(p_as_of, 365)
  ), comp AS (
    SELECT t.product_id, percentile_cont(0.5) WITHIN GROUP (ORDER BY t.current_price) AS med, count(*) AS n
    FROM public.competitor_tracking t
    WHERE t.status = 'active' AND t.current_price > 0 AND t.checked_at >= app.day_start(p_as_of) - interval '30 days'
    GROUP BY t.product_id
  ), base AS (
    SELECT r.product_id, r.sku, r.product_name, p.sale_price AS price, p.decision_cost AS cost, r.source,
           -- ln(1 + weekly units) at today's price, and the most price-sensitive slope (per 1% of price)
           ln(1 + r.base_weekly_units) AS y0, r.base_weekly_units AS units, greatest(r.slope, 0) AS b, greatest(r.slope_hi, 0) AS b_hi,
           c.med, c.n AS comp_n
    FROM r JOIN public.products p ON p.id = r.product_id
    LEFT JOIN comp c ON c.product_id = r.product_id
    WHERE p.is_active AND p.sale_price > 0
  ), steps AS (
    SELECT b.product_id, s.pct, round(b.price * (1 + s.pct / 100.0), -3) AS new_price,
           greatest(0, exp(b.y0 - b.b * s.pct) - 1) AS new_units, greatest(0, exp(b.y0 - b.b_hi * s.pct) - 1) AS worst_units
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15)) s(pct)
    -- no measured sensitivity (discounts added no sales) is not proof a rise costs nothing: a +5% test first
    WHERE b.source <> 'none' AND (s.pct = 5 OR b.b > 0)
  ), scored AS (
    SELECT st.*, st.new_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS dnp,
           st.worst_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS worst
    FROM steps st JOIN base b USING (product_id)
    WHERE b.med IS NULL OR st.new_price <= b.med
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, pct, new_price, new_units, dnp, worst FROM scored WHERE dnp > 0 ORDER BY product_id, (worst > 0) DESC, dnp DESC, pct
  )
  SELECT b.product_id, b.sku, b.product_name, b.price, b.cost, round(b.units, 2), b.source, round(b.med::numeric, 0),
         CASE WHEN b.price <= b.cost THEN greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) ELSE bs.new_price END,
         CASE WHEN b.price <= b.cost THEN round((greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) / b.price - 1) * 100, 1) ELSE bs.pct END,
         round(bs.dnp::numeric, 0), round(bs.worst::numeric, 0),
         CASE WHEN b.price <= b.cost THEN 'below_cost' WHEN bs.pct IS NOT NULL AND bs.worst > 0 THEN 'raise_pays' WHEN bs.pct IS NOT NULL THEN 'uncertain' WHEN b.source = 'none' THEN 'test_small_step' ELSE 'keep' END,
         jsonb_build_object(
           'model', 'weekly units after a rise of r% = exp(ln(1 + units now) - b·r) - 1, b = the measured discount response (0 if discounts did not add sales); worst case with its 95% upper bound',
           'source', b.source, 'slope_used', round(b.b::numeric, 5), 'slope_worst', round(b.b_hi::numeric, 5), 'competitors', b.comp_n,
           'rule', 'the step (+5/+10/+15%, rounded to 1,000 toman) with the largest weekly net profit gain above zero at today''s cost; +5% only without a measured positive response; never above the competitors'' median; below cost: at least cost + 5%',
           'steps', coalesce((SELECT jsonb_agg(jsonb_build_object('pct', s.pct, 'price', s.new_price, 'weekly_units', round(s.new_units::numeric, 2),
                                    'delta_np_per_week', round(s.dnp::numeric, 0), 'worst_case_np_per_week', round(s.worst::numeric, 0)) ORDER BY s.pct) FROM scored s WHERE s.product_id = b.product_id), '[]'))
  FROM base b LEFT JOIN best bs ON bs.product_id = b.product_id
  WHERE b.price <= b.cost OR bs.pct IS NOT NULL OR (b.source = 'none' AND b.units >= 1)
  ORDER BY (b.price <= b.cost) DESC, bs.dnp DESC NULLS LAST, b.sku
$function$;

CREATE OR REPLACE FUNCTION public.buy_plan(p_as_of date, p_cash numeric DEFAULT NULL::numeric, p_lead_days integer DEFAULT 7)
 RETURNS TABLE(product_id uuid, sku text, product_name text, on_hand integer, weekly_demand numeric, demand_source text, cover_weeks numeric, need_qty integer, ahead_qty integer, ahead_months integer, unit_cost numeric, cash_needed numeric, expected_saving numeric, in_cash_limit boolean, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(s.restock_cover_days, 14) AS cover_days, s.holding_cost_pct_month / 100.0 AS h
    FROM (SELECT 1) one LEFT JOIN public.analytics_settings s ON true
  ), infl AS (
    -- 0113: only a rate from 3 periods with 5+ matched products each
    SELECT g.pi, g.periods AS n FROM app.monthly_price_rise((SELECT app.current_seller_id()), p_as_of) g
  ), fc AS (
    SELECT f.scope_id AS product_id, avg(f.yhat) AS wk
    FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.week_start >= p_as_of
      AND f.as_of = (SELECT max(g.as_of) FROM public.sales_forecasts g WHERE g.scope = 'product' AND g.as_of <= p_as_of)
    GROUP BY f.scope_id
  ), base AS (
    SELECT i.product_id, i.sku, i.product_name, greatest(i.on_hand, 0) AS on_hand,
           coalesce(fc.wk, i.velocity * 7) AS d, CASE WHEN fc.wk IS NOT NULL THEN 'forecast' ELSE 'velocity' END AS src,
           i.trend, i.is_low_velocity, p.decision_cost AS cost
    FROM public.inventory_intelligence(p_as_of) i
    JOIN public.products p ON p.id = i.product_id AND p.is_active
      -- 0112: a product that loses money after everything and the owner stopped reordering
      AND NOT p.reorder_paused
    LEFT JOIN fc ON fc.product_id = i.product_id
    WHERE NOT i.is_dead_stock
  ), plan AS (
    SELECT b.*, c.cover_days, c.h, f.pi, f.n AS pi_periods,
           ceil(greatest(0, b.d * (c.cover_days + p_lead_days) / 7.0 - b.on_hand))::integer AS need,
           CASE WHEN c.h IS NULL OR f.pi IS NULL OR b.d <= 0 OR b.is_low_velocity OR b.trend = 'down' THEN 0
                WHEN f.pi - c.h > 0.015 THEN 2
                WHEN f.pi - c.h > 0.005 THEN 1 ELSE 0 END AS m
    FROM base b CROSS JOIN cfg c CROSS JOIN infl f
  ), lines AS (
    SELECT p.*, ceil(p.d * 4.345 * p.m)::integer AS ahead,
           -- one month's demand bought k months early saves cost × ((1 + π)^k − 1 − h·k)
           CASE WHEN p.m > 0 THEN round(p.d * 4.345 * p.cost * (SELECT sum(power(1 + p.pi, k) - 1 - p.h * k) FROM generate_series(1, p.m) k), 0) ELSE 0 END AS saving
    FROM plan p
  ), ranked AS (
    SELECT l.*, (l.need + l.ahead) * l.cost AS cash,
           sum(l.need * l.cost) OVER () AS need_cash_total,
           sum(l.need * l.cost) OVER (ORDER BY l.on_hand / nullif(l.d, 0) NULLS LAST, l.sku ROWS UNBOUNDED PRECEDING) AS need_cum,
           sum(l.ahead * l.cost) OVER (ORDER BY l.saving / nullif(l.ahead * l.cost, 0) DESC NULLS LAST, l.sku ROWS UNBOUNDED PRECEDING) AS ahead_cum
    FROM lines l WHERE l.need > 0 OR l.ahead > 0
  )
  SELECT r.product_id, r.sku, r.product_name, r.on_hand, round(r.d, 2), r.src,
         round(r.on_hand / nullif(r.d, 0), 1), r.need, r.ahead, r.m, r.cost, round(r.cash, 0), r.saving,
         p_cash IS NULL OR (r.need > 0 AND r.need_cum <= p_cash) OR (r.need = 0 AND r.need_cash_total + r.ahead_cum <= p_cash),
         CASE WHEN r.need > 0 AND r.ahead > 0 THEN 'need_and_ahead' WHEN r.need > 0 THEN 'need' ELSE 'buy_ahead' END,
         jsonb_build_object('demand', r.src, 'cover_days', r.cover_days, 'lead_days', p_lead_days,
           'monthly_price_rise', round(r.pi::numeric, 4), 'price_periods', r.pi_periods, 'holding_cost_month', r.h, 'trend', r.trend,
           'rule', 'need = demand × (cover + lead) − stock; ahead 1 month if price rise − holding > 0.5%/month, 2 if > 1.5%; not for falling or slow products',
           'no_ahead_reason', CASE WHEN r.h IS NULL THEN 'holding_cost_not_entered' WHEN r.pi IS NULL THEN 'no_price_index'
                                   WHEN r.trend = 'down' THEN 'demand_falling' WHEN r.is_low_velocity THEN 'slow_seller'
                                   WHEN r.m = 0 THEN 'prices_not_rising_faster_than_holding' END)
  FROM ranked r
  ORDER BY (r.need > 0) DESC, r.on_hand / nullif(r.d, 0) NULLS LAST, r.saving DESC, r.sku
$function$;

CREATE OR REPLACE FUNCTION app.credit_cost_rows(p_as_of date, p_monthly_rate numeric DEFAULT NULL::numeric)
 RETURNS TABLE(customer_id uuid, customer_name text, phone text, receivable numeric, receivable_age_days numeric, receivable_value_lost numeric, open_cheques integer, open_cheques_amount numeric, cheque_wait_days numeric, cheque_value_lost numeric, bounced_cheques integer, profit_365 numeric, total_cost numeric, monthly_rate numeric, rate_source text, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_pi numeric; v_src text;
BEGIN
  IF p_monthly_rate IS NOT NULL AND (p_monthly_rate < 0 OR p_monthly_rate > 0.2) THEN
    RAISE EXCEPTION 'monthly rate must be between 0 and 20%%' USING ERRCODE = '22023';
  END IF;
  IF p_monthly_rate IS NOT NULL THEN
    v_pi := p_monthly_rate; v_src := 'owner';
  ELSE
    -- 0113: only a rate from 3 periods with 5+ matched products each
    SELECT g.pi INTO v_pi FROM app.monthly_price_rise(v_seller, p_as_of) g;
    v_pi := greatest(v_pi, 0);
    v_src := CASE WHEN v_pi IS NULL THEN 'none' ELSE 'price_index' END;
  END IF;

  RETURN QUERY
  WITH moves AS (
    SELECT l.customer_id, e.entry_date, l.debit, l.credit
    FROM public.acc_lines l
    JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id AND a.kind = 'receivable'
    JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
    WHERE l.seller_id = v_seller AND l.customer_id IS NOT NULL AND e.entry_date <= p_as_of
  ), bal AS (
    SELECT m.customer_id, sum(m.debit - m.credit) AS b FROM moves m GROUP BY m.customer_id HAVING sum(m.debit - m.credit) > 0
  ), debits AS (
    -- newest debits first: the open balance is made of the latest unpaid sales (first in, first out)
    SELECT m.customer_id, m.entry_date, m.debit, bal.b,
           sum(m.debit) OVER (PARTITION BY m.customer_id ORDER BY m.entry_date DESC ROWS UNBOUNDED PRECEDING) AS cum
    FROM moves m JOIN bal ON bal.customer_id = m.customer_id WHERE m.debit > 0
  ), unpaid AS (
    SELECT d.customer_id, d.entry_date, least(d.debit, d.b - (d.cum - d.debit)) AS part, (p_as_of - d.entry_date) AS age
    FROM debits d WHERE d.cum - d.debit < d.b
  ), rec AS (
    SELECT u.customer_id, sum(u.part) AS amount, sum(u.part * u.age) / nullif(sum(u.part), 0) AS age,
           sum(u.part * (1 - power(1 + v_pi, -u.age / 30.4375))) AS lost
    FROM unpaid u GROUP BY u.customer_id
  ), chq AS (
    SELECT c.customer_id,
           count(*) FILTER (WHERE c.status = 'open')::integer AS n_open,
           coalesce(sum(c.amount) FILTER (WHERE c.status = 'open'), 0) AS amount,
           sum(c.amount * greatest(c.due_date - (c.created_at AT TIME ZONE 'Asia/Tehran')::date, 0)) FILTER (WHERE c.status = 'open')
             / nullif(sum(c.amount) FILTER (WHERE c.status = 'open'), 0) AS wait,
           sum(c.amount * (1 - power(1 + v_pi, -greatest(c.due_date - (c.created_at AT TIME ZONE 'Asia/Tehran')::date, 0) / 30.4375)))
             FILTER (WHERE c.status = 'open') AS lost,
           count(*) FILTER (WHERE c.status = 'bounced' AND c.settled_on > p_as_of - 365)::integer AS bounced
    FROM public.acc_cheques c
    WHERE c.seller_id = v_seller AND c.direction = 'received' AND c.status IN ('open', 'bounced')
    GROUP BY c.customer_id
  ), who AS (
    SELECT r.customer_id FROM rec r UNION SELECT q.customer_id FROM chq q WHERE q.n_open > 0 OR q.bounced > 0
  ), prof AS (
    SELECT i.customer_id, sum(i.net_profit) AS np
    FROM public.v_valid_invoices i
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IN (SELECT w.customer_id FROM who w)
      AND i.purchased_at >= app.day_start(p_as_of - 365) AND i.purchased_at < app.day_start(p_as_of + 1)
    GROUP BY i.customer_id
  ), rows AS (
    SELECT w.customer_id, cu.first_name, cu.last_name, cu.code, cu.phone,
           coalesce(r.amount, 0) AS rec_amount, r.age AS rec_age, coalesce(r.lost, 0) AS rec_lost,
           coalesce(q.n_open, 0) AS n_open, coalesce(q.amount, 0) AS chq_amount, q.wait, coalesce(q.lost, 0) AS chq_lost,
           coalesce(q.bounced, 0) AS bounced, coalesce(p.np, 0) AS np
    FROM who w
    JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = w.customer_id
    LEFT JOIN rec r ON r.customer_id = w.customer_id
    LEFT JOIN chq q ON q.customer_id = w.customer_id
    LEFT JOIN prof p ON p.customer_id = w.customer_id
  )
  SELECT x.customer_id, coalesce(nullif(btrim(concat_ws(' ', x.first_name, x.last_name)), ''), x.code), x.phone,
         x.rec_amount, round(x.rec_age, 0), round(x.rec_lost, 0), x.n_open, x.chq_amount, round(x.wait, 0), round(x.chq_lost, 0),
         x.bounced, round(x.np, 0),
         round(x.rec_lost + x.chq_lost, 0),
         round(v_pi, 4), v_src,
         CASE WHEN v_pi IS NOT NULL AND x.rec_lost + x.chq_lost > 0 AND x.rec_lost + x.chq_lost >= x.np THEN 'credit_costs_more'
              WHEN x.bounced > 0 THEN 'bounced'
              WHEN v_pi IS NOT NULL AND x.rec_lost + x.chq_lost > 0.25 * x.np THEN 'watch'
              ELSE 'ok' END,
         jsonb_build_object('monthly_rate', round(v_pi, 4), 'rate_source', v_src,
           'rule', 'value lost = amount × (1 − (1 + π)^(−months waited)); receivable: oldest unpaid sales first, age to as_of; cheques: receipt to due date',
           'surcharge_to_break_even', CASE WHEN v_pi IS NOT NULL THEN jsonb_build_object(
             '30', round(power(1 + v_pi, 30 / 30.4375) - 1, 4), '60', round(power(1 + v_pi, 60 / 30.4375) - 1, 4),
             '90', round(power(1 + v_pi, 90 / 30.4375) - 1, 4)) END,
           'verdict_rule', 'credit_costs_more: cost ≥ net profit of the last 365 days; bounced: a cheque bounced in 365 days; watch: cost > 25% of that profit',
           'notes', jsonb_build_array('cheque status is as of today, balances as of as_of'))
  FROM rows x
  ORDER BY (x.rec_lost + x.chq_lost) - x.np DESC, x.rec_amount + x.chq_amount DESC, x.customer_id;
END $function$;

CREATE OR REPLACE FUNCTION public.refresh_insights(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  r record; v_id uuid; v_n integer;
  v_found integer := 0; v_auto integer := 0; v_expired integer := 0; v_measured integer := 0; v_held_total integer := 0;
  v_errors jsonb := '[]';
  v_seen uuid[] := '{}';   -- every open insight raised or refreshed tonight
  v_week text := 'week:' || to_char(p_as_of, 'IYYY-IW');
  -- the gates (0113): written into every run log, so the page can say what "enough" means
  c_fresh_days     constant integer := 14;
  c_min_weekly     constant numeric := 1;        -- pricing: at least one unit a week
  c_min_pnl_units  constant integer := 10;       -- product P&L: units sold in the 90 days
  c_min_credit     constant numeric := 100000;   -- credit: the wait must cost at least this (toman)
  c_min_purchases  constant integer := 2;        -- credit: purchases in 365 days to know the profit it is compared with
  v_last_sale date; v_stale boolean;
  v_checked integer; v_raised integer; v_held jsonb; v_reason text;
BEGIN
  -- fresh data: sales-based findings wait while the last valid invoice is older than 14 days
  SELECT (max(i.purchased_at) AT TIME ZONE 'Asia/Tehran')::date INTO v_last_sale
  FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.purchased_at < app.day_start(p_as_of + 1);
  v_stale := v_last_sale IS NULL OR v_last_sale < p_as_of - c_fresh_days;

  -- pricing (0108): a rise that pays even at the most price-sensitive end, or a price under today's cost
  BEGIN
    v_checked := 0; v_raised := 0; v_held := '{}';
    FOR r IN SELECT s.* FROM public.price_increase_suggestions(p_as_of) s
             WHERE s.reason IN ('raise_pays', 'uncertain', 'below_cost') AND s.proposed_price IS NOT NULL AND s.proposed_price <> s.price LOOP
      v_checked := v_checked + 1;
      v_reason := CASE WHEN v_stale THEN 'stale_data'
                       WHEN coalesce(r.weekly_units, 0) < c_min_weekly THEN 'too_few_sales'
                       WHEN r.reason = 'below_cost' THEN NULL
                       WHEN r.source NOT IN ('product', 'category') THEN 'no_measured_response'
                       WHEN r.reason = 'uncertain' OR coalesce(r.worst_case_np_per_week, 0) <= 0 THEN 'not_robust' END;
      IF v_reason IS NOT NULL THEN
        v_held := v_held || jsonb_build_object(v_reason, coalesce((v_held ->> v_reason)::integer, 0) + 1);
        CONTINUE;
      END IF;
      v_id := app.insight_upsert(v_seller, p_as_of, 'pricing', 'set_price', 'approval', 'product', r.product_id, r.product_id::text,
        r.product_name, r.reason,
        jsonb_build_object('price', r.price, 'cost', r.cost, 'weekly_units', r.weekly_units, 'competitor_median', r.competitor_median, 'source', r.source,
                           'expected_central_per_month', round(r.delta_np_per_week * 4.345, 0)),
        r.evidence || jsonb_build_object('gates', jsonb_build_object('min_weekly_units', c_min_weekly, 'fresh_days', c_fresh_days,
                                                                     'rule', 'the gain must hold at the worst case of the 95% range')),
        jsonb_build_object('new_price', r.proposed_price, 'step_pct', r.step_pct, 'worst_case_np_per_week', r.worst_case_np_per_week),
        -- the conservative value: the worst case; below cost: the loss per unit no longer sold under cost
        CASE WHEN r.reason = 'below_cost' THEN greatest(r.cost - r.price, 0) * r.weekly_units * 4.345
             ELSE r.worst_case_np_per_week * 4.345 END, 'per_month');
      IF v_id IS NOT NULL THEN v_raised := v_raised + 1; v_seen := v_seen || v_id;
      ELSE v_held := v_held || jsonb_build_object('recently_decided', coalesce((v_held ->> 'recently_decided')::integer, 0) + 1); END IF;
    END LOOP;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'pricing', v_checked, v_raised, v_held,
      jsonb_build_object('min_weekly_units', c_min_weekly, 'fresh_days', c_fresh_days, 'response', '12 weeks, 4 with a discount', 'robust', 'worst case > 0'));
    v_found := v_found + v_raised; v_held_total := v_held_total + v_checked - v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'pricing', 'error', SQLERRM);
  END;

  -- dead stock (0080): the first stage of a profitable markdown with a measured response
  BEGIN
    v_checked := 0; v_raised := 0; v_held := '{}';
    FOR r IN SELECT m.*, (m.stages -> 0 ->> 'depth_pct')::numeric AS depth FROM public.markdown_plan(p_as_of) m WHERE m.verdict = 'plan' LOOP
      v_checked := v_checked + 1;
      v_reason := CASE WHEN v_stale THEN 'stale_data'
                       WHEN r.source NOT IN ('product', 'category') OR r.depth IS NULL THEN 'no_measured_response'
                       WHEN EXISTS (SELECT 1 FROM public.insights i WHERE i.seller_id = v_seller AND i.status = 'open'
                                      AND i.action = 'set_price' AND i.subject_key = r.product_id::text) THEN 'price_finding_open' END;
      IF v_reason IS NOT NULL THEN
        v_held := v_held || jsonb_build_object(v_reason, coalesce((v_held ->> v_reason)::integer, 0) + 1);
        CONTINUE;
      END IF;
      v_id := app.insight_upsert(v_seller, p_as_of, 'dead_stock', 'markdown', 'approval', 'product', r.product_id, r.product_id::text,
        r.product_name, 'plan',
        jsonb_build_object('price', r.price, 'cost', r.cost, 'on_hand', r.on_hand, 'source', r.source),
        r.evidence || jsonb_build_object('stages', r.stages),
        jsonb_build_object('new_price', greatest(round(r.price * (1 - r.depth / 100), -3), r.cost), 'depth_pct', r.depth, 'stage', 1),
        r.expected_delta_np, 'once');
      IF v_id IS NOT NULL THEN v_raised := v_raised + 1; v_seen := v_seen || v_id;
      ELSE v_held := v_held || jsonb_build_object('recently_decided', coalesce((v_held ->> 'recently_decided')::integer, 0) + 1); END IF;
    END LOOP;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'dead_stock', v_checked, v_raised, v_held,
      jsonb_build_object('fresh_days', c_fresh_days, 'response', 'measured (product or category), its low end of the 95% range'));
    v_found := v_found + v_raised; v_held_total := v_held_total + v_checked - v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'dead_stock', 'error', SQLERRM);
  END;

  -- product P&L (0110): loses money after everything, on enough sales
  BEGIN
    v_checked := 0; v_raised := 0; v_held := '{}';
    FOR r IN SELECT x.* FROM public.product_pnl(p_as_of, 90) x JOIN public.products p ON p.id = x.product_id
             WHERE x.verdict = 'loss' AND NOT p.reorder_paused LOOP
      v_checked := v_checked + 1;
      v_reason := CASE WHEN v_stale THEN 'stale_data' WHEN r.units < c_min_pnl_units THEN 'too_few_sales' END;
      IF v_reason IS NOT NULL THEN
        v_held := v_held || jsonb_build_object(v_reason, coalesce((v_held ->> v_reason)::integer, 0) + 1);
        CONTINUE;
      END IF;
      v_id := app.insight_upsert(v_seller, p_as_of, 'product_pnl', 'pause_reorder', 'approval', 'product', r.product_id, r.product_id::text,
        r.product_name, 'loss',
        jsonb_build_object('units', r.units, 'revenue', r.revenue, 'net_profit', r.net_profit, 'discounts', r.discounts, 'return_costs', r.return_costs,
                           'holding_cost', r.holding_cost, 'replacement_gap', r.replacement_gap, 'profit_after_all', r.profit_after_all, 'days', 90),
        r.evidence || jsonb_build_object('gates', jsonb_build_object('min_units', c_min_pnl_units)), '{}'::jsonb, -r.profit_after_all / 3.0, 'per_month');
      IF v_id IS NOT NULL THEN v_raised := v_raised + 1; v_seen := v_seen || v_id;
      ELSE v_held := v_held || jsonb_build_object('recently_decided', coalesce((v_held ->> 'recently_decided')::integer, 0) + 1); END IF;
    END LOOP;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'product_pnl', v_checked, v_raised, v_held,
      jsonb_build_object('min_units_90_days', c_min_pnl_units, 'fresh_days', c_fresh_days));
    v_found := v_found + v_raised; v_held_total := v_held_total + v_checked - v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'product_pnl', 'error', SQLERRM);
  END;

  -- profit scoreboard (0107): automatic only when the whole 95% range is below zero; never against the owner's own "on"
  BEGIN
    v_checked := 0; v_raised := 0; v_held := '{}';
    FOR r IN SELECT s.* FROM public.action_scoreboard(365) s
             WHERE s.verdict = 'loses' AND s.enabled AND s.kind ~ '^[a-z][a-z_]{2,40}$' AND s.kind NOT LIKE 'manual\_%' LOOP
      v_checked := v_checked + 1;
      IF EXISTS (SELECT 1 FROM public.action_kind_switches k WHERE k.seller_id = v_seller AND k.kind = r.kind AND k.enabled AND k.decided_by IS NOT NULL) THEN
        v_held := v_held || jsonb_build_object('owner_kept_on', coalesce((v_held ->> 'owner_kept_on')::integer, 0) + 1);
        CONTINUE;
      END IF;
      v_id := app.insight_upsert(v_seller, p_as_of, 'scoreboard', 'pause_action_kind',
        CASE WHEN r.high_95 < 0 AND r.measured >= 2 THEN 'auto' ELSE 'approval' END,
        'action_kind', NULL, r.kind, r.kind, 'loses',
        jsonb_build_object('campaigns', r.campaigns, 'measured', r.measured, 'positive', r.positive, 'incremental_net_profit', r.incremental_net_profit,
                           'low_95', r.low_95, 'high_95', r.high_95, 'cost', r.cost, 'treated', r.treated),
        jsonb_build_object('rule', 'loses: the 95% range is below zero, or 3+ measured campaigns, none positive, total not above zero (0107)',
                           'automatic', 'only when the whole 95% range is below zero, on 2+ measured campaigns', 'days', 365),
        '{}'::jsonb, -r.incremental_net_profit * 30 / 365.0, 'per_month');
      IF v_id IS NOT NULL THEN v_raised := v_raised + 1; v_seen := v_seen || v_id;
      ELSE v_held := v_held || jsonb_build_object('recently_decided', coalesce((v_held ->> 'recently_decided')::integer, 0) + 1); END IF;
    END LOOP;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'scoreboard', v_checked, v_raised, v_held,
      jsonb_build_object('automatic', 'high_95 < 0 and 2+ measured', 'else', 'owner decides'));
    v_found := v_found + v_raised; v_held_total := v_held_total + v_checked - v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'scoreboard', 'error', SQLERRM);
  END;

  -- buy plan (0109): this week's list, from fresh sales only
  BEGIN
    v_checked := 0; v_raised := 0; v_held := '{}';
    SELECT count(*) AS n, sum(b.cash_needed) AS cash, sum(b.expected_saving) AS saving,
           jsonb_agg(jsonb_build_object('product_id', b.product_id, 'sku', b.sku, 'name', b.product_name, 'need', b.need_qty, 'ahead', b.ahead_qty,
                                        'cash', b.cash_needed, 'saving', b.expected_saving, 'reason', b.reason, 'demand', b.demand_source)
                     ORDER BY (b.need_qty > 0) DESC, b.cover_weeks NULLS LAST, b.sku) AS lines
      INTO r FROM public.buy_plan(p_as_of) b;
    IF r.n > 0 THEN
      v_checked := 1;
      IF v_stale THEN
        v_held := jsonb_build_object('stale_data', 1);
      ELSE
        v_id := app.insight_upsert(v_seller, p_as_of, 'buy_plan', 'buy_list', 'auto', 'store', NULL, v_week, NULL, 'need',
          jsonb_build_object('lines', (SELECT jsonb_agg(x) FROM (SELECT x FROM jsonb_array_elements(r.lines) x LIMIT 40) y),
                             'products', r.n, 'cash_needed', r.cash),
          jsonb_build_object('rule', 'need = demand × (cover + lead) − stock; buy ahead only on a price index of 3 periods with 5+ matched products each (0109, 0113)'),
          '{}'::jsonb, nullif(r.saving, 0), 'once');
        IF v_id IS NOT NULL THEN v_raised := 1; v_seen := v_seen || v_id;
        ELSE v_held := v_held || jsonb_build_object('recently_decided', 1); END IF;
      END IF;
    END IF;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'buy_plan', v_checked, v_raised, v_held,
      jsonb_build_object('fresh_days', c_fresh_days, 'price_index', '3 periods, 5+ matched products each'));
    v_found := v_found + v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'buy_plan', 'error', SQLERRM);
  END;

  -- credit (0111): a bounced cheque, or a wait that costs more than the customer's known profit
  BEGIN
    v_checked := 0; v_raised := 0; v_held := '{}';
    FOR r IN SELECT c.*,
                    (SELECT count(*) FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = c.customer_id AND i.status = 'completed'
                       AND i.purchased_at >= app.day_start(p_as_of - 365) AND i.purchased_at < app.day_start(p_as_of + 1)) AS purchases
             FROM app.credit_cost_rows(p_as_of, NULL) c JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = c.customer_id
             WHERE c.verdict IN ('credit_costs_more', 'bounced') AND NOT cu.cash_only LOOP
      v_checked := v_checked + 1;
      v_reason := CASE WHEN r.verdict = 'bounced' THEN NULL
                       WHEN r.total_cost < c_min_credit THEN 'amount_too_small'
                       WHEN r.purchases < c_min_purchases THEN 'too_few_purchases' END;
      IF v_reason IS NOT NULL THEN
        v_held := v_held || jsonb_build_object(v_reason, coalesce((v_held ->> v_reason)::integer, 0) + 1);
        CONTINUE;
      END IF;
      v_id := app.insight_upsert(v_seller, p_as_of, 'credit', 'cash_only', 'approval', 'customer', r.customer_id, r.customer_id::text,
        r.customer_name, r.verdict,
        jsonb_build_object('receivable', r.receivable, 'receivable_age_days', r.receivable_age_days, 'open_cheques_amount', r.open_cheques_amount,
                           'bounced_cheques', r.bounced_cheques, 'profit_365', r.profit_365, 'purchases_365', r.purchases, 'total_cost', r.total_cost,
                           'monthly_rate', r.monthly_rate, 'rate_source', r.rate_source),
        r.evidence || jsonb_build_object('gates', jsonb_build_object('min_cost', c_min_credit, 'min_purchases', c_min_purchases)),
        '{}'::jsonb, nullif(r.total_cost, 0), 'once');
      IF v_id IS NOT NULL THEN v_raised := v_raised + 1; v_seen := v_seen || v_id;
      ELSE v_held := v_held || jsonb_build_object('recently_decided', coalesce((v_held ->> 'recently_decided')::integer, 0) + 1); END IF;
    END LOOP;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'credit', v_checked, v_raised, v_held,
      jsonb_build_object('min_cost_toman', c_min_credit, 'min_purchases_365', c_min_purchases, 'price_index', '3 periods, 5+ matched products each'));
    v_found := v_found + v_raised; v_held_total := v_held_total + v_checked - v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'credit', 'error', SQLERRM);
  END;

  -- competitors: a review note for the week, from fresh observations only
  BEGIN
    SELECT count(*) FILTER (WHERE a.alert NOT IN ('none', 'stale')) AS n, count(*) FILTER (WHERE a.alert = 'stale') AS stale,
           jsonb_agg(jsonb_build_object('sku', a.sku, 'competitor', a.competitor_name, 'alert', a.alert, 'gap_pct', a.gap_pct))
             FILTER (WHERE a.alert NOT IN ('none', 'stale')) AS lines
      INTO r FROM public.competitor_alerts(p_as_of) a;
    v_raised := 0; v_held := '{}';
    IF r.n > 0 THEN
      v_id := app.insight_upsert(v_seller, p_as_of, 'competitors', 'review_competitors', 'info', 'store', NULL, v_week, NULL, 'price_alerts',
        jsonb_build_object('alerts', r.n, 'lines', (SELECT jsonb_agg(x) FROM (SELECT x FROM jsonb_array_elements(r.lines) x LIMIT 20) y)),
        jsonb_build_object('rule', 'a competitor price change or gap on a fresh observation (0026); prices change only through the pricing finding'),
        '{}'::jsonb, NULL, NULL);
      IF v_id IS NOT NULL THEN v_raised := 1; v_seen := v_seen || v_id;
        ELSE v_held := v_held || jsonb_build_object('recently_decided', 1); END IF;
    END IF;
    PERFORM app.insight_run_log(v_seller, p_as_of, 'competitors', (r.n + r.stale)::integer, v_raised,
      v_held || CASE WHEN r.stale > 0 THEN jsonb_build_object('stale_prices', r.stale) ELSE '{}'::jsonb END, jsonb_build_object('fresh', 'the store''s stale_days'));
    v_found := v_found + v_raised;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'competitors', 'error', SQLERRM);
  END;

  -- a finding not raised tonight (gone, or no longer passing its gates) expires; only when its analysis ran
  UPDATE public.insights i SET status = 'expired'
   WHERE i.seller_id = v_seller AND i.status = 'open' AND NOT (i.id = ANY (v_seen))
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_errors) e WHERE e ->> 'feature' = i.feature);
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- decision: what is safe runs now
  FOR r IN SELECT i.id FROM public.insights i WHERE i.seller_id = v_seller AND i.status = 'open' AND i.automation = 'auto' ORDER BY i.created_at LOOP
    PERFORM app.insight_execute(r.id, NULL);
    v_auto := v_auto + 1;
  END LOOP;

  -- value: what was done, measured once it can be
  FOR r IN SELECT i.* FROM public.insights i
           WHERE i.seller_id = v_seller AND i.status = 'done' AND i.measured_at IS NULL AND i.executed_at <= app.day_start(p_as_of) - interval '28 days' LOOP
    IF r.action IN ('set_price', 'markdown') THEN
      UPDATE public.insights i SET measured_at = now(),
             measured_value = CASE WHEN c.verdict <> 'too_few_sales' THEN round(c.profit_effect_per_day * 30, 0) END,
             measurement = jsonb_build_object('method', 'net profit per day 28 days before and after, against the other products (0108)',
                                              'verdict', c.verdict, 'units_effect_pct', c.units_effect_pct, 'profit_effect_per_day', c.profit_effect_per_day,
                                              'basis', 'per_month')
        FROM (SELECT * FROM public.price_change_results(p_as_of) x
              WHERE x.product_id = r.subject_id AND x.changed_at BETWEEN r.executed_at - interval '1 minute' AND r.executed_at + interval '1 minute'
              ORDER BY x.changed_at LIMIT 1) c
       WHERE i.id = r.id;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      IF v_n = 0 THEN
        UPDATE public.insights SET measured_at = now(), measurement = jsonb_build_object('method', 'price change not found in the audit log') WHERE id = r.id;
      END IF;
    ELSIF r.action = 'cash_only' THEN
      CONTINUE WHEN r.executed_at > app.day_start(p_as_of) - interval '60 days';
      UPDATE public.insights i SET measured_at = now(),
             measured_value = round((r.data ->> 'total_cost')::numeric - coalesce(c.total_cost, 0), 0),
             measurement = jsonb_build_object('method', 'credit cost at the decision minus 60 days later (0111)', 'now', coalesce(c.total_cost, 0),
                                              'receivable_now', coalesce(c.receivable, 0), 'basis', 'once')
        FROM (SELECT 1) one LEFT JOIN (SELECT * FROM app.credit_cost_rows(p_as_of, (r.data ->> 'monthly_rate')::numeric) x WHERE x.customer_id = r.subject_id) c ON true
       WHERE i.id = r.id;
    ELSIF r.action = 'pause_action_kind' THEN
      UPDATE public.insights SET measured_at = now(), measurement = jsonb_build_object(
               'method', 'suggestions of the kind stopped since the switch (their loss is avoided; its size is the expected value)',
               'suggestions_stopped', (SELECT count(*) FROM public.smart_suggestions s WHERE s.seller_id = v_seller AND s.suggestion_type = r.subject_key
                                         AND s.status = 'cancelled' AND s.decision_note = 'switched off by the owner (profit scoreboard)'
                                         AND s.updated_at >= r.executed_at))
       WHERE id = r.id;
    ELSE
      UPDATE public.insights SET measured_at = now(), measurement = jsonb_build_object('method', 'not measurable',
               'reason', CASE r.action WHEN 'buy_list' THEN 'the list is advice: what was bought is not known'
                                       ELSE 'what was not bought cannot be observed' END)
       WHERE id = r.id;
    END IF;
    v_measured := v_measured + 1;
  END LOOP;

  RETURN jsonb_build_object('found', v_found, 'held_for_data', v_held_total, 'stale_data', v_stale, 'last_sale', v_last_sale,
    'auto_executed', v_auto, 'expired', v_expired, 'measured', v_measured,
    'waiting_for_owner', (SELECT count(*) FROM public.insights i WHERE i.seller_id = v_seller AND i.status = 'open' AND i.automation = 'approval'),
    'errors', v_errors);
END
$function$;

REVOKE CREATE ON SCHEMA app FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.refresh_insights(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  r record; v_id uuid; v_n integer;
  v_found integer := 0; v_auto integer := 0; v_expired integer := 0; v_measured integer := 0;
  v_errors jsonb := '[]';
  v_week text := 'week:' || to_char(p_as_of, 'IYYY-IW');
BEGIN
  -- pricing (0108): a rise that pays, or a price under today's cost
  BEGIN
    FOR r IN SELECT * FROM public.price_increase_suggestions(p_as_of)
             WHERE reason IN ('raise_pays', 'below_cost') AND proposed_price IS NOT NULL AND proposed_price <> price LOOP
      v_id := app.insight_upsert(v_seller, p_as_of, 'pricing', 'set_price', 'approval', 'product', r.product_id, r.product_id::text,
        r.product_name, r.reason,
        jsonb_build_object('price', r.price, 'cost', r.cost, 'weekly_units', r.weekly_units, 'competitor_median', r.competitor_median, 'source', r.source),
        r.evidence, jsonb_build_object('new_price', r.proposed_price, 'step_pct', r.step_pct, 'worst_case_np_per_week', r.worst_case_np_per_week),
        coalesce(r.delta_np_per_week, (r.proposed_price - r.price) * r.weekly_units) * 4.345, 'per_month');
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END LOOP;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'pricing', 'error', SQLERRM);
  END;
  -- dead stock (0080): the first stage of a profitable markdown, unless a price finding is already open for it
  BEGIN
    FOR r IN SELECT m.*, (m.stages -> 0 ->> 'depth_pct')::numeric AS depth FROM public.markdown_plan(p_as_of) m WHERE m.verdict = 'plan' LOOP
      CONTINUE WHEN r.depth IS NULL OR EXISTS (SELECT 1 FROM public.insights i WHERE i.seller_id = v_seller AND i.status = 'open'
                                                AND i.action = 'set_price' AND i.subject_key = r.product_id::text);
      v_id := app.insight_upsert(v_seller, p_as_of, 'dead_stock', 'markdown', 'approval', 'product', r.product_id, r.product_id::text,
        r.product_name, 'plan',
        jsonb_build_object('price', r.price, 'cost', r.cost, 'on_hand', r.on_hand, 'source', r.source),
        r.evidence || jsonb_build_object('stages', r.stages),
        jsonb_build_object('new_price', greatest(round(r.price * (1 - r.depth / 100), -3), r.cost), 'depth_pct', r.depth, 'stage', 1),
        r.expected_delta_np, 'once');
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END LOOP;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'dead_stock', 'error', SQLERRM);
  END;
  -- product P&L (0110): loses money after returns, holding and today's cost → stop buying it again
  BEGIN
    FOR r IN SELECT x.* FROM public.product_pnl(p_as_of, 90) x JOIN public.products p ON p.id = x.product_id
             WHERE x.verdict = 'loss' AND NOT p.reorder_paused LOOP
      v_id := app.insight_upsert(v_seller, p_as_of, 'product_pnl', 'pause_reorder', 'approval', 'product', r.product_id, r.product_id::text,
        r.product_name, 'loss',
        jsonb_build_object('revenue', r.revenue, 'net_profit', r.net_profit, 'discounts', r.discounts, 'return_costs', r.return_costs,
                           'holding_cost', r.holding_cost, 'replacement_gap', r.replacement_gap, 'profit_after_all', r.profit_after_all, 'days', 90),
        r.evidence, '{}'::jsonb, -r.profit_after_all / 3.0, 'per_month');
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END LOOP;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'product_pnl', 'error', SQLERRM);
  END;
  -- profit scoreboard (0107): a kind that lost money against its control group and is on; never against the owner's own "on"
  BEGIN
    FOR r IN SELECT s.* FROM public.action_scoreboard(365) s
             WHERE s.verdict = 'loses' AND s.enabled AND s.kind ~ '^[a-z][a-z_]{2,40}$' AND s.kind NOT LIKE 'manual\_%'
               AND NOT EXISTS (SELECT 1 FROM public.action_kind_switches k WHERE k.seller_id = v_seller AND k.kind = s.kind
                                 AND k.enabled AND k.decided_by IS NOT NULL) LOOP
      v_id := app.insight_upsert(v_seller, p_as_of, 'scoreboard', 'pause_action_kind', 'auto', 'action_kind', NULL, r.kind, r.kind, 'loses',
        jsonb_build_object('campaigns', r.campaigns, 'measured', r.measured, 'positive', r.positive, 'incremental_net_profit', r.incremental_net_profit,
                           'low_95', r.low_95, 'high_95', r.high_95, 'cost', r.cost, 'treated', r.treated),
        jsonb_build_object('rule', 'at least 3 measured campaigns, none positive, total incremental net profit not above zero (0107)', 'days', 365),
        '{}'::jsonb, -r.incremental_net_profit * 30 / 365.0, 'per_month');
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END LOOP;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'scoreboard', 'error', SQLERRM);
  END;
  -- buy plan (0109): this week's list
  BEGIN
    SELECT count(*) AS n, sum(b.cash_needed) AS cash, sum(b.expected_saving) AS saving,
           jsonb_agg(jsonb_build_object('product_id', b.product_id, 'sku', b.sku, 'name', b.product_name, 'need', b.need_qty, 'ahead', b.ahead_qty,
                                        'cash', b.cash_needed, 'saving', b.expected_saving, 'reason', b.reason)
                     ORDER BY (b.need_qty > 0) DESC, b.cover_weeks NULLS LAST, b.sku) AS lines
      INTO r FROM public.buy_plan(p_as_of) b;
    IF r.n > 0 THEN
      v_id := app.insight_upsert(v_seller, p_as_of, 'buy_plan', 'buy_list', 'auto', 'store', NULL, v_week, NULL, 'need',
        jsonb_build_object('lines', (SELECT jsonb_agg(x) FROM (SELECT x FROM jsonb_array_elements(r.lines) x LIMIT 40) y),
                           'products', r.n, 'cash_needed', r.cash),
        jsonb_build_object('rule', 'need = demand × (cover + lead) − stock; buy ahead when prices rise faster than holding (0109)'),
        '{}'::jsonb, nullif(r.saving, 0), 'once');
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END IF;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'buy_plan', 'error', SQLERRM);
  END;
  -- credit (0111): credit costs more than the customer's profit, or a cheque bounced → cash only
  BEGIN
    FOR r IN SELECT c.* FROM app.credit_cost_rows(p_as_of, NULL) c JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = c.customer_id
             WHERE c.verdict IN ('credit_costs_more', 'bounced') AND NOT cu.cash_only LOOP
      v_id := app.insight_upsert(v_seller, p_as_of, 'credit', 'cash_only', 'approval', 'customer', r.customer_id, r.customer_id::text,
        r.customer_name, r.verdict,
        jsonb_build_object('receivable', r.receivable, 'receivable_age_days', r.receivable_age_days, 'open_cheques_amount', r.open_cheques_amount,
                           'bounced_cheques', r.bounced_cheques, 'profit_365', r.profit_365, 'total_cost', r.total_cost,
                           'monthly_rate', r.monthly_rate, 'rate_source', r.rate_source),
        r.evidence, '{}'::jsonb, nullif(r.total_cost, 0), 'once');
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END LOOP;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'credit', 'error', SQLERRM);
  END;
  -- competitors: a review note for the week
  BEGIN
    SELECT count(*) FILTER (WHERE a.alert <> 'none') AS n,
           jsonb_agg(jsonb_build_object('sku', a.sku, 'competitor', a.competitor_name, 'alert', a.alert, 'gap_pct', a.gap_pct))
             FILTER (WHERE a.alert <> 'none') AS lines
      INTO r FROM public.competitor_alerts(p_as_of) a;
    IF r.n > 0 THEN
      v_id := app.insight_upsert(v_seller, p_as_of, 'competitors', 'review_competitors', 'info', 'store', NULL, v_week, NULL, 'price_alerts',
        jsonb_build_object('alerts', r.n, 'lines', (SELECT jsonb_agg(x) FROM (SELECT x FROM jsonb_array_elements(r.lines) x LIMIT 20) y)),
        jsonb_build_object('rule', 'a competitor price change or gap (0026); prices change only through the pricing finding'), '{}'::jsonb, NULL, NULL);
      v_found := v_found + (v_id IS NOT NULL)::integer;
    END IF;
  EXCEPTION WHEN OTHERS THEN v_errors := v_errors || jsonb_build_object('feature', 'competitors', 'error', SQLERRM);
  END;

  -- a finding gone tonight expires (only when its analysis ran)
  UPDATE public.insights i SET status = 'expired'
   WHERE i.seller_id = v_seller AND i.status = 'open' AND i.last_seen < p_as_of
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_errors) e WHERE e ->> 'feature' = i.feature);
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- decision: what is safe runs now
  FOR r IN SELECT i.id FROM public.insights i WHERE i.seller_id = v_seller AND i.status = 'open' AND i.automation = 'auto' ORDER BY i.created_at LOOP
    PERFORM app.insight_execute(r.id, NULL);
    v_auto := v_auto + 1;
  END LOOP;

  -- value: what was done, measured once it can be
  FOR r IN SELECT i.* FROM public.insights i
           WHERE i.seller_id = v_seller AND i.status = 'done' AND i.measured_at IS NULL AND i.executed_at <= app.day_start(p_as_of) - interval '28 days' LOOP
    IF r.action IN ('set_price', 'markdown') THEN
      UPDATE public.insights i SET measured_at = now(),
             measured_value = CASE WHEN c.verdict <> 'too_few_sales' THEN round(c.profit_effect_per_day * 30, 0) END,
             measurement = jsonb_build_object('method', 'net profit per day 28 days before and after, against the other products (0108)',
                                              'verdict', c.verdict, 'units_effect_pct', c.units_effect_pct, 'profit_effect_per_day', c.profit_effect_per_day,
                                              'basis', 'per_month')
        FROM (SELECT * FROM public.price_change_results(p_as_of) x
              WHERE x.product_id = r.subject_id AND x.changed_at BETWEEN r.executed_at - interval '1 minute' AND r.executed_at + interval '1 minute'
              ORDER BY x.changed_at LIMIT 1) c
       WHERE i.id = r.id;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      IF v_n = 0 THEN
        UPDATE public.insights SET measured_at = now(), measurement = jsonb_build_object('method', 'price change not found in the audit log') WHERE id = r.id;
      END IF;
    ELSIF r.action = 'cash_only' THEN
      CONTINUE WHEN r.executed_at > app.day_start(p_as_of) - interval '60 days';
      UPDATE public.insights i SET measured_at = now(),
             measured_value = round((r.data ->> 'total_cost')::numeric - coalesce(c.total_cost, 0), 0),
             measurement = jsonb_build_object('method', 'credit cost at the decision minus 60 days later (0111)', 'now', coalesce(c.total_cost, 0),
                                              'receivable_now', coalesce(c.receivable, 0), 'basis', 'once')
        FROM (SELECT 1) one LEFT JOIN (SELECT * FROM app.credit_cost_rows(p_as_of, (r.data ->> 'monthly_rate')::numeric) x WHERE x.customer_id = r.subject_id) c ON true
       WHERE i.id = r.id;
    ELSIF r.action = 'pause_action_kind' THEN
      UPDATE public.insights SET measured_at = now(), measurement = jsonb_build_object(
               'method', 'suggestions of the kind stopped since the switch (their loss is avoided; its size is the expected value)',
               'suggestions_stopped', (SELECT count(*) FROM public.smart_suggestions s WHERE s.seller_id = v_seller AND s.suggestion_type = r.subject_key
                                         AND s.status = 'cancelled' AND s.decision_note = 'switched off by the owner (profit scoreboard)'
                                         AND s.updated_at >= r.executed_at))
       WHERE id = r.id;
    ELSE
      UPDATE public.insights SET measured_at = now(), measurement = jsonb_build_object('method', 'not measurable',
               'reason', CASE r.action WHEN 'buy_list' THEN 'the list is advice: what was bought is not known'
                                       ELSE 'what was not bought cannot be observed' END)
       WHERE id = r.id;
    END IF;
    v_measured := v_measured + 1;
  END LOOP;

  RETURN jsonb_build_object('found', v_found, 'auto_executed', v_auto, 'expired', v_expired, 'measured', v_measured,
    'waiting_for_owner', (SELECT count(*) FROM public.insights i WHERE i.seller_id = v_seller AND i.status = 'open' AND i.automation = 'approval'),
    'errors', v_errors);
END
$function$;

CREATE OR REPLACE FUNCTION app.credit_cost_rows(p_as_of date, p_monthly_rate numeric DEFAULT NULL::numeric)
 RETURNS TABLE(customer_id uuid, customer_name text, phone text, receivable numeric, receivable_age_days numeric, receivable_value_lost numeric, open_cheques integer, open_cheques_amount numeric, cheque_wait_days numeric, cheque_value_lost numeric, bounced_cheques integer, profit_365 numeric, total_cost numeric, monthly_rate numeric, rate_source text, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_pi numeric; v_src text;
BEGIN
  IF p_monthly_rate IS NOT NULL AND (p_monthly_rate < 0 OR p_monthly_rate > 0.2) THEN
    RAISE EXCEPTION 'monthly rate must be between 0 and 20%%' USING ERRCODE = '22023';
  END IF;
  IF p_monthly_rate IS NOT NULL THEN
    v_pi := p_monthly_rate; v_src := 'owner';
  ELSE
    SELECT avg(x.change) INTO v_pi FROM app.price_index_rows(p_as_of, 4) x
    WHERE x.seller_id = v_seller AND x.period BETWEEN 1 AND 3 AND x.change IS NOT NULL;
    v_pi := greatest(v_pi, 0);
    v_src := CASE WHEN v_pi IS NULL THEN 'none' ELSE 'price_index' END;
  END IF;

  RETURN QUERY
  WITH moves AS (
    SELECT l.customer_id, e.entry_date, l.debit, l.credit
    FROM public.acc_lines l
    JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id AND a.kind = 'receivable'
    JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
    WHERE l.seller_id = v_seller AND l.customer_id IS NOT NULL AND e.entry_date <= p_as_of
  ), bal AS (
    SELECT m.customer_id, sum(m.debit - m.credit) AS b FROM moves m GROUP BY m.customer_id HAVING sum(m.debit - m.credit) > 0
  ), debits AS (
    -- newest debits first: the open balance is made of the latest unpaid sales (first in, first out)
    SELECT m.customer_id, m.entry_date, m.debit, bal.b,
           sum(m.debit) OVER (PARTITION BY m.customer_id ORDER BY m.entry_date DESC ROWS UNBOUNDED PRECEDING) AS cum
    FROM moves m JOIN bal ON bal.customer_id = m.customer_id WHERE m.debit > 0
  ), unpaid AS (
    SELECT d.customer_id, d.entry_date, least(d.debit, d.b - (d.cum - d.debit)) AS part, (p_as_of - d.entry_date) AS age
    FROM debits d WHERE d.cum - d.debit < d.b
  ), rec AS (
    SELECT u.customer_id, sum(u.part) AS amount, sum(u.part * u.age) / nullif(sum(u.part), 0) AS age,
           sum(u.part * (1 - power(1 + v_pi, -u.age / 30.4375))) AS lost
    FROM unpaid u GROUP BY u.customer_id
  ), chq AS (
    SELECT c.customer_id,
           count(*) FILTER (WHERE c.status = 'open')::integer AS n_open,
           coalesce(sum(c.amount) FILTER (WHERE c.status = 'open'), 0) AS amount,
           sum(c.amount * greatest(c.due_date - (c.created_at AT TIME ZONE 'Asia/Tehran')::date, 0)) FILTER (WHERE c.status = 'open')
             / nullif(sum(c.amount) FILTER (WHERE c.status = 'open'), 0) AS wait,
           sum(c.amount * (1 - power(1 + v_pi, -greatest(c.due_date - (c.created_at AT TIME ZONE 'Asia/Tehran')::date, 0) / 30.4375)))
             FILTER (WHERE c.status = 'open') AS lost,
           count(*) FILTER (WHERE c.status = 'bounced' AND c.settled_on > p_as_of - 365)::integer AS bounced
    FROM public.acc_cheques c
    WHERE c.seller_id = v_seller AND c.direction = 'received' AND c.status IN ('open', 'bounced')
    GROUP BY c.customer_id
  ), who AS (
    SELECT r.customer_id FROM rec r UNION SELECT q.customer_id FROM chq q WHERE q.n_open > 0 OR q.bounced > 0
  ), prof AS (
    SELECT i.customer_id, sum(i.net_profit) AS np
    FROM public.v_valid_invoices i
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IN (SELECT w.customer_id FROM who w)
      AND i.purchased_at >= app.day_start(p_as_of - 365) AND i.purchased_at < app.day_start(p_as_of + 1)
    GROUP BY i.customer_id
  ), rows AS (
    SELECT w.customer_id, cu.first_name, cu.last_name, cu.code, cu.phone,
           coalesce(r.amount, 0) AS rec_amount, r.age AS rec_age, coalesce(r.lost, 0) AS rec_lost,
           coalesce(q.n_open, 0) AS n_open, coalesce(q.amount, 0) AS chq_amount, q.wait, coalesce(q.lost, 0) AS chq_lost,
           coalesce(q.bounced, 0) AS bounced, coalesce(p.np, 0) AS np
    FROM who w
    JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = w.customer_id
    LEFT JOIN rec r ON r.customer_id = w.customer_id
    LEFT JOIN chq q ON q.customer_id = w.customer_id
    LEFT JOIN prof p ON p.customer_id = w.customer_id
  )
  SELECT x.customer_id, coalesce(nullif(btrim(concat_ws(' ', x.first_name, x.last_name)), ''), x.code), x.phone,
         x.rec_amount, round(x.rec_age, 0), round(x.rec_lost, 0), x.n_open, x.chq_amount, round(x.wait, 0), round(x.chq_lost, 0),
         x.bounced, round(x.np, 0),
         round(x.rec_lost + x.chq_lost, 0),
         round(v_pi, 4), v_src,
         CASE WHEN v_pi IS NOT NULL AND x.rec_lost + x.chq_lost > 0 AND x.rec_lost + x.chq_lost >= x.np THEN 'credit_costs_more'
              WHEN x.bounced > 0 THEN 'bounced'
              WHEN v_pi IS NOT NULL AND x.rec_lost + x.chq_lost > 0.25 * x.np THEN 'watch'
              ELSE 'ok' END,
         jsonb_build_object('monthly_rate', round(v_pi, 4), 'rate_source', v_src,
           'rule', 'value lost = amount × (1 − (1 + π)^(−months waited)); receivable: oldest unpaid sales first, age to as_of; cheques: receipt to due date',
           'surcharge_to_break_even', CASE WHEN v_pi IS NOT NULL THEN jsonb_build_object(
             '30', round(power(1 + v_pi, 30 / 30.4375) - 1, 4), '60', round(power(1 + v_pi, 60 / 30.4375) - 1, 4),
             '90', round(power(1 + v_pi, 90 / 30.4375) - 1, 4)) END,
           'verdict_rule', 'credit_costs_more: cost ≥ net profit of the last 365 days; bounced: a cheque bounced in 365 days; watch: cost > 25% of that profit',
           'notes', jsonb_build_array('cheque status is as of today, balances as of as_of'))
  FROM rows x
  ORDER BY (x.rec_lost + x.chq_lost) - x.np DESC, x.rec_amount + x.chq_amount DESC, x.customer_id;
END $function$;

CREATE OR REPLACE FUNCTION public.buy_plan(p_as_of date, p_cash numeric DEFAULT NULL::numeric, p_lead_days integer DEFAULT 7)
 RETURNS TABLE(product_id uuid, sku text, product_name text, on_hand integer, weekly_demand numeric, demand_source text, cover_weeks numeric, need_qty integer, ahead_qty integer, ahead_months integer, unit_cost numeric, cash_needed numeric, expected_saving numeric, in_cash_limit boolean, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(s.restock_cover_days, 14) AS cover_days, s.holding_cost_pct_month / 100.0 AS h
    FROM (SELECT 1) one LEFT JOIN public.analytics_settings s ON true
  ), infl AS (
    SELECT avg(x.change) AS pi, count(x.change) AS n
    FROM app.price_index_rows(p_as_of, 4) x
    WHERE x.seller_id = (SELECT app.current_seller_id()) AND x.period BETWEEN 1 AND 3 AND x.change IS NOT NULL
  ), fc AS (
    SELECT f.scope_id AS product_id, avg(f.yhat) AS wk
    FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.week_start >= p_as_of
      AND f.as_of = (SELECT max(g.as_of) FROM public.sales_forecasts g WHERE g.scope = 'product' AND g.as_of <= p_as_of)
    GROUP BY f.scope_id
  ), base AS (
    SELECT i.product_id, i.sku, i.product_name, greatest(i.on_hand, 0) AS on_hand,
           coalesce(fc.wk, i.velocity * 7) AS d, CASE WHEN fc.wk IS NOT NULL THEN 'forecast' ELSE 'velocity' END AS src,
           i.trend, i.is_low_velocity, p.decision_cost AS cost
    FROM public.inventory_intelligence(p_as_of) i
    JOIN public.products p ON p.id = i.product_id AND p.is_active
      -- 0112: a product that loses money after everything and the owner stopped reordering
      AND NOT p.reorder_paused
    LEFT JOIN fc ON fc.product_id = i.product_id
    WHERE NOT i.is_dead_stock
  ), plan AS (
    SELECT b.*, c.cover_days, c.h, f.pi, f.n AS pi_periods,
           ceil(greatest(0, b.d * (c.cover_days + p_lead_days) / 7.0 - b.on_hand))::integer AS need,
           CASE WHEN c.h IS NULL OR f.pi IS NULL OR b.d <= 0 OR b.is_low_velocity OR b.trend = 'down' THEN 0
                WHEN f.pi - c.h > 0.015 THEN 2
                WHEN f.pi - c.h > 0.005 THEN 1 ELSE 0 END AS m
    FROM base b CROSS JOIN cfg c CROSS JOIN infl f
  ), lines AS (
    SELECT p.*, ceil(p.d * 4.345 * p.m)::integer AS ahead,
           -- one month's demand bought k months early saves cost × ((1 + π)^k − 1 − h·k)
           CASE WHEN p.m > 0 THEN round(p.d * 4.345 * p.cost * (SELECT sum(power(1 + p.pi, k) - 1 - p.h * k) FROM generate_series(1, p.m) k), 0) ELSE 0 END AS saving
    FROM plan p
  ), ranked AS (
    SELECT l.*, (l.need + l.ahead) * l.cost AS cash,
           sum(l.need * l.cost) OVER () AS need_cash_total,
           sum(l.need * l.cost) OVER (ORDER BY l.on_hand / nullif(l.d, 0) NULLS LAST, l.sku ROWS UNBOUNDED PRECEDING) AS need_cum,
           sum(l.ahead * l.cost) OVER (ORDER BY l.saving / nullif(l.ahead * l.cost, 0) DESC NULLS LAST, l.sku ROWS UNBOUNDED PRECEDING) AS ahead_cum
    FROM lines l WHERE l.need > 0 OR l.ahead > 0
  )
  SELECT r.product_id, r.sku, r.product_name, r.on_hand, round(r.d, 2), r.src,
         round(r.on_hand / nullif(r.d, 0), 1), r.need, r.ahead, r.m, r.cost, round(r.cash, 0), r.saving,
         p_cash IS NULL OR (r.need > 0 AND r.need_cum <= p_cash) OR (r.need = 0 AND r.need_cash_total + r.ahead_cum <= p_cash),
         CASE WHEN r.need > 0 AND r.ahead > 0 THEN 'need_and_ahead' WHEN r.need > 0 THEN 'need' ELSE 'buy_ahead' END,
         jsonb_build_object('demand', r.src, 'cover_days', r.cover_days, 'lead_days', p_lead_days,
           'monthly_price_rise', round(r.pi::numeric, 4), 'price_periods', r.pi_periods, 'holding_cost_month', r.h, 'trend', r.trend,
           'rule', 'need = demand × (cover + lead) − stock; ahead 1 month if price rise − holding > 0.5%/month, 2 if > 1.5%; not for falling or slow products',
           'no_ahead_reason', CASE WHEN r.h IS NULL THEN 'holding_cost_not_entered' WHEN r.pi IS NULL THEN 'no_price_index'
                                   WHEN r.trend = 'down' THEN 'demand_falling' WHEN r.is_low_velocity THEN 'slow_seller'
                                   WHEN r.m = 0 THEN 'prices_not_rising_faster_than_holding' END)
  FROM ranked r
  ORDER BY (r.need > 0) DESC, r.on_hand / nullif(r.d, 0) NULLS LAST, r.saving DESC, r.sku
$function$;

CREATE OR REPLACE FUNCTION public.price_increase_suggestions(p_as_of date)
 RETURNS TABLE(product_id uuid, sku text, product_name text, price numeric, cost numeric, weekly_units numeric, source text, competitor_median numeric, proposed_price numeric, step_pct numeric, delta_np_per_week numeric, worst_case_np_per_week numeric, reason text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH r AS (
    SELECT * FROM public.product_discount_response(p_as_of, 365)
  ), comp AS (
    SELECT t.product_id, percentile_cont(0.5) WITHIN GROUP (ORDER BY t.current_price) AS med, count(*) AS n
    FROM public.competitor_tracking t
    WHERE t.status = 'active' AND t.current_price > 0 AND t.checked_at >= app.day_start(p_as_of) - interval '30 days'
    GROUP BY t.product_id
  ), base AS (
    SELECT r.product_id, r.sku, r.product_name, p.sale_price AS price, p.decision_cost AS cost, r.source,
           -- ln(1 + weekly units) at today's price, and the most price-sensitive slope (per 1% of price)
           ln(1 + r.base_weekly_units) AS y0, r.base_weekly_units AS units, greatest(r.slope, 0) AS b, greatest(r.slope_hi, 0) AS b_hi,
           c.med, c.n AS comp_n
    FROM r JOIN public.products p ON p.id = r.product_id
    LEFT JOIN comp c ON c.product_id = r.product_id
    WHERE p.is_active AND p.sale_price > 0
  ), steps AS (
    SELECT b.product_id, s.pct, round(b.price * (1 + s.pct / 100.0), -3) AS new_price,
           greatest(0, exp(b.y0 - b.b * s.pct) - 1) AS new_units, greatest(0, exp(b.y0 - b.b_hi * s.pct) - 1) AS worst_units
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15)) s(pct)
    -- no measured sensitivity (discounts added no sales) is not proof a rise costs nothing: a +5% test first
    WHERE b.source <> 'none' AND (s.pct = 5 OR b.b > 0)
  ), scored AS (
    SELECT st.*, st.new_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS dnp,
           st.worst_units * (st.new_price - b.cost) - b.units * (b.price - b.cost) AS worst
    FROM steps st JOIN base b USING (product_id)
    WHERE b.med IS NULL OR st.new_price <= b.med
  ), best AS (
    SELECT DISTINCT ON (product_id) product_id, pct, new_price, new_units, dnp, worst FROM scored WHERE dnp > 0 ORDER BY product_id, dnp DESC, pct
  )
  SELECT b.product_id, b.sku, b.product_name, b.price, b.cost, round(b.units, 2), b.source, round(b.med::numeric, 0),
         CASE WHEN b.price <= b.cost THEN greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) ELSE bs.new_price END,
         CASE WHEN b.price <= b.cost THEN round((greatest(coalesce(bs.new_price, 0), round(b.cost * 1.05, -3)) / b.price - 1) * 100, 1) ELSE bs.pct END,
         round(bs.dnp::numeric, 0), round(bs.worst::numeric, 0),
         CASE WHEN b.price <= b.cost THEN 'below_cost' WHEN bs.pct IS NOT NULL THEN 'raise_pays' WHEN b.source = 'none' THEN 'test_small_step' ELSE 'keep' END,
         jsonb_build_object(
           'model', 'weekly units after a rise of r% = exp(ln(1 + units now) - b·r) - 1, b = the measured discount response (0 if discounts did not add sales); worst case with its 95% upper bound',
           'source', b.source, 'slope_used', round(b.b::numeric, 5), 'slope_worst', round(b.b_hi::numeric, 5), 'competitors', b.comp_n,
           'rule', 'the step (+5/+10/+15%, rounded to 1,000 toman) with the largest weekly net profit gain above zero at today''s cost; +5% only without a measured positive response; never above the competitors'' median; below cost: at least cost + 5%',
           'steps', coalesce((SELECT jsonb_agg(jsonb_build_object('pct', s.pct, 'price', s.new_price, 'weekly_units', round(s.new_units::numeric, 2),
                                    'delta_np_per_week', round(s.dnp::numeric, 0), 'worst_case_np_per_week', round(s.worst::numeric, 0)) ORDER BY s.pct) FROM scored s WHERE s.product_id = b.product_id), '[]'))
  FROM base b LEFT JOIN best bs ON bs.product_id = b.product_id
  WHERE b.price <= b.cost OR bs.pct IS NOT NULL OR (b.source = 'none' AND b.units >= 1)
  ORDER BY (b.price <= b.cost) DESC, bs.dnp DESC NULLS LAST, b.sku
$function$;

DROP FUNCTION IF EXISTS app.insight_run_log(uuid, date, text, integer, integer, jsonb, jsonb);
DROP TABLE IF EXISTS public.insight_runs;
DROP FUNCTION IF EXISTS app.monthly_price_rise(uuid, date);
