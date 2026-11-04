-- =============================================================================
-- 20261005000112_insight_cycle
-- Data → analysis → insight → decision → value, for every analysis that can
-- lead to an action. Until now each analysis was a table on its own page: the
-- owner had to find it, decide and act by hand, and nobody measured what the
-- act was worth.
-- - public.insights: one row per finding that calls for an action, with the
--   data it came from, the analysis (rule and evidence, GR-09), the proposed
--   action, its automation level, the expected value, the decision, what was
--   executed and the measured value. One open row per action and subject; a
--   finding that is gone expires; a rejected or undone one is not raised again
--   for 30 days, a done one not before it has been measured (28 days, GR-11).
-- - public.refresh_insights(as_of) (nightly worker, after the suggestions):
--   * pricing: a price rise that pays, or a price below today's cost (0108)
--     → set the price (owner approves);
--   * dead stock: a profitable staged markdown (0080) → set the first stage's
--     price (owner approves; GR-06 is in the plan itself);
--   * product P&L: a product that loses money after everything (0110) →
--     stop reordering it, so the buy plan leaves it out (owner approves);
--   * profit scoreboard: a kind of action that lost money against its control
--     group and is still on (0107) → switched off automatically (protective,
--     reversible; not again once the owner switched it back on);
--   * buy plan (0109) → this week's purchase list, prepared automatically
--     (nothing is ordered: buying spends cash);
--   * credit (0111): a customer whose credit costs more than their profit, or
--     whose cheque bounced → cash only: staff can no longer sell to them on
--     account, the owner still can (owner approves);
--   * competitors: price alerts → a review note (no action of its own: price
--     changes come from the pricing finding, never from a competitor alone).
--   Then measures what was done: a price change by its 28-day before/after
--   against the other products (0108); cash only by the credit cost 60 days
--   later; a switched-off kind by the suggestions it stopped. What cannot be
--   measured says so. Customer actions (segments, churn, campaigns) keep their
--   own cycle: suggestions → approval → control group → measured uplift.
-- - public.decide_insight / undo_insight (owner only): approve runs the action,
--   a rejection or an undo needs a reason; undo restores the previous state.
-- - public.insight_cycle(days): the five steps per feature for the page.
-- - customers.cash_only, products.reorder_paused: set only through these
--   functions (and set_cash_only), never by a direct edit.
-- - pending_decisions_summary: + insights waiting for the owner (the digest).
-- Down: the functions and the table are dropped and the previous versions of
-- credit_cost, buy_plan, acc_sale and pending_decisions_summary restored; the
-- two flags are dropped (refused while any is set, unless --allow-data-loss).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA app TO app_definer;

ALTER TABLE public.customers ADD COLUMN cash_only boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.customers.cash_only IS 'no sale on account by staff: credit costs more than the customer''s profit, or a cheque bounced (0112)';
ALTER TABLE public.products ADD COLUMN reorder_paused boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.products.reorder_paused IS 'left out of the buy plan: loses money after everything (0112)';
GRANT UPDATE (cash_only) ON public.customers TO app_definer;
GRANT UPDATE (reorder_paused) ON public.products TO app_definer;   -- sale_price: granted before

-- the two flags change only through the owner's decision functions (SECURITY DEFINER), never by a direct edit
CREATE OR REPLACE FUNCTION app.guard_decision_flag()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  IF current_user IN ('authenticated', 'anon')
     AND (to_jsonb(NEW) -> TG_ARGV[0]) IS DISTINCT FROM (CASE WHEN TG_OP = 'INSERT' THEN 'false'::jsonb ELSE to_jsonb(OLD) -> TG_ARGV[0] END) THEN
    RAISE EXCEPTION '% is set only by the owner''s decision', TG_ARGV[0] USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$function$;
CREATE TRIGGER customers_guard_cash_only BEFORE INSERT OR UPDATE ON public.customers
  FOR EACH ROW EXECUTE FUNCTION app.guard_decision_flag('cash_only');
CREATE TRIGGER products_guard_reorder_paused BEFORE INSERT OR UPDATE ON public.products
  FOR EACH ROW EXECUTE FUNCTION app.guard_decision_flag('reorder_paused');
CREATE TRIGGER customers_audit_cash_only AFTER UPDATE OF cash_only ON public.customers
  FOR EACH ROW WHEN (OLD.cash_only IS DISTINCT FROM NEW.cash_only) EXECUTE FUNCTION app.audit_row('customer', 'seller_id', 'cash_only');
CREATE TRIGGER products_audit_reorder_paused AFTER UPDATE OF reorder_paused ON public.products
  FOR EACH ROW WHEN (OLD.reorder_paused IS DISTINCT FROM NEW.reorder_paused) EXECUTE FUNCTION app.audit_row('product', 'seller_id', 'reorder_paused');

CREATE TABLE public.insights (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  feature         text NOT NULL CONSTRAINT insights_feature_check
                    CHECK (feature IN ('pricing', 'dead_stock', 'product_pnl', 'scoreboard', 'buy_plan', 'credit', 'competitors')),
  action          text NOT NULL CONSTRAINT insights_action_check
                    CHECK (action IN ('set_price', 'markdown', 'pause_reorder', 'pause_action_kind', 'buy_list', 'cash_only', 'review_competitors')),
  automation      text NOT NULL CONSTRAINT insights_automation_check CHECK (automation IN ('auto', 'approval', 'info')),
  subject_type    text NOT NULL CONSTRAINT insights_subject_type_check CHECK (subject_type IN ('product', 'customer', 'action_kind', 'store')),
  subject_id      uuid,
  subject_key     text NOT NULL CONSTRAINT insights_subject_key_check CHECK (char_length(subject_key) BETWEEN 1 AND 80),
  subject_name    text,
  finding         text NOT NULL CONSTRAINT insights_finding_check CHECK (finding ~ '^[a-z_]{2,40}$'),
  data            jsonb NOT NULL,
  analysis        jsonb NOT NULL,
  proposal        jsonb NOT NULL DEFAULT '{}',
  expected_value  numeric,
  value_basis     text CONSTRAINT insights_value_basis_check CHECK (value_basis IN ('per_month', 'once')),
  status          text NOT NULL DEFAULT 'open' CONSTRAINT insights_status_check CHECK (status IN ('open', 'done', 'rejected', 'expired', 'undone')),
  first_seen      date NOT NULL,
  last_seen       date NOT NULL,
  decided_by      uuid,
  decided_at      timestamptz,
  decision_note   text CONSTRAINT insights_note_check CHECK (char_length(decision_note) <= 500),
  executed_at     timestamptz,
  execution       jsonb,
  measured_value  numeric,
  measured_at     timestamptz,
  measurement     jsonb,
  created_at      timestamptz NOT NULL DEFAULT now(),
  idempotency_key text NOT NULL,
  CONSTRAINT insights_seller_key UNIQUE (seller_id, idempotency_key),
  CONSTRAINT insights_done_executed CHECK ((status IN ('done', 'undone')) = (executed_at IS NOT NULL))
);
COMMENT ON TABLE public.insights IS 'data → analysis → insight → decision → value, per finding that calls for an action (0112)';
CREATE UNIQUE INDEX insights_one_open ON public.insights (seller_id, action, subject_key) WHERE status = 'open';
CREATE INDEX idx_insights_seller_status ON public.insights (seller_id, status, last_seen);
CREATE INDEX idx_insights_seller_created ON public.insights (seller_id, created_at);
ALTER TABLE public.insights ENABLE ROW LEVEL SECURITY;
-- what customers owe is the owner's (as in the books): staff do not see the credit findings
CREATE POLICY insights_tenant_select ON public.insights FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (feature <> 'credit' OR (SELECT app.current_seller_role()) = 'owner'));
CREATE POLICY insights_definer_tenant ON public.insights FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.insights FROM anon, authenticated;
GRANT SELECT ON public.insights TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.insights TO app_definer;
CREATE TRIGGER insights_enforce_seller_id BEFORE INSERT OR UPDATE ON public.insights
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER insights_audit AFTER UPDATE OF status ON public.insights
  FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION app.audit_row('insight', 'seller_id', 'feature,action,subject_key,status,decision_note');

-- the analyses the cycle reads run as app_definer inside refresh_insights (RLS: the worker's store)
GRANT EXECUTE ON FUNCTION public.price_increase_suggestions(date), public.product_pnl(date, integer),
  public.action_scoreboard(integer), public.buy_plan(date, numeric, integer), public.competitor_alerts(date),
  public.price_change_results(date) TO app_definer;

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
ALTER FUNCTION app.credit_cost_rows(date, numeric) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.credit_cost_rows(date, numeric) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.credit_cost(p_as_of date, p_monthly_rate numeric DEFAULT NULL::numeric)
 RETURNS TABLE(customer_id uuid, customer_name text, phone text, receivable numeric, receivable_age_days numeric, receivable_value_lost numeric, open_cheques integer, open_cheques_amount numeric, cheque_wait_days numeric, cheque_value_lost numeric, bounced_cheques integer, profit_365 numeric, total_cost numeric, monthly_rate numeric, rate_source text, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  PERFORM app.acc_require_owner();
  RETURN QUERY SELECT * FROM app.credit_cost_rows(p_as_of, p_monthly_rate);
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

CREATE OR REPLACE FUNCTION public.acc_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_key text := 'sale:' || coalesce(p ->> 'idempotency_key', ''); v_date date := app.acc_date(p);
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; x jsonb; pr public.products%ROWTYPE;
  v_q integer; v_price numeric; v_idisc numeric; v_sub numeric := 0; v_ldisc numeric := 0; v_cogs numeric := 0; v_profit numeric := 0;
  v_disc numeric := app.acc_amount(p, 'discount_amount'); v_ship numeric := app.acc_amount(p, 'shipping'); v_tax numeric := app.acc_amount(p, 'tax');
  v_goods numeric; v_total numeric; pay record; v_due numeric; v_no integer; v_number text; v_inv uuid; v_entry uuid; v_at timestamptz;
  v_items jsonb := '[]';
BEGIN
  IF length(v_key) < 12 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT i.id, i.order_number, i.total_amount INTO v_inv, v_number, v_total
    FROM public.acc_entries e JOIN public.invoices i ON i.seller_id = e.seller_id AND i.id = e.source_id
   WHERE e.seller_id = v_seller AND e.idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'total', v_total, 'reused', true); END IF;
  IF v_cust IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN
    RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002';
  END IF;
  IF jsonb_array_length(coalesce(p -> 'items', '[]')) = 0 THEN RAISE EXCEPTION 'an invoice needs at least one item' USING ERRCODE = '22023'; END IF;
  -- 0063: lock the products (in a fixed order) before reading their stock and average cost
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(p -> 'items') li) ORDER BY id FOR UPDATE;
  FOR x IN SELECT value FROM jsonb_array_elements(p -> 'items') LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_idisc := app.acc_amount(x, 'discount_amount');
    IF v_q IS NULL OR v_q <= 0 THEN RAISE EXCEPTION 'quantity must be a positive whole number' USING ERRCODE = '22023'; END IF;
    IF v_price < 0 OR v_idisc > v_q * v_price THEN RAISE EXCEPTION 'invalid price or discount for %', pr.name USING ERRCODE = '22023'; END IF;
    v_sub := v_sub + v_q * v_price; v_ldisc := v_ldisc + v_idisc;
    v_cogs := v_cogs + v_q * pr.cost_price;
    v_profit := v_profit + v_q * v_price - v_idisc - v_q * pr.cost_price;
    v_items := v_items || jsonb_build_object('product_id', pr.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', pr.cost_price);
  END LOOP;
  v_goods := v_sub - v_ldisc - v_disc;
  IF v_goods < 0 THEN RAISE EXCEPTION 'the discount is larger than the goods' USING ERRCODE = '22023'; END IF;
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'debit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the invoice total (enter the change as less)' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;
  IF v_due > 0 AND v_cust IS NULL THEN RAISE EXCEPTION 'a sale on credit needs a customer' USING ERRCODE = '22023'; END IF;
  -- 0112: cash-only customers buy on account only when the owner records the sale
  IF v_due > 0 AND coalesce(app.current_seller_role(), '') <> 'owner'
     AND EXISTS (SELECT 1 FROM public.customers c WHERE c.seller_id = v_seller AND c.id = v_cust AND c.cash_only) THEN
    RAISE EXCEPTION 'this customer is cash only: no sale on account' USING ERRCODE = '22023';
  END IF;

  LOOP   -- invoice number S-000001.. (skips a number an import already used)
    v_no := app.acc_next_no(v_seller, 'sale');
    v_number := 'S-' || lpad(v_no::text, 6, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND order_number = v_number);
  END LOOP;
  v_at := CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END;
  PERFORM set_config('app.acc_posting', 'on', true);
  INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount,
                               total_amount, net_profit, purchased_at)
  VALUES (v_seller, v_cust, v_number, 'completed', v_sub, v_ldisc + v_disc, v_ship, v_tax, v_total, v_profit - v_disc, v_at)
  RETURNING id INTO v_inv;
  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT v_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric, (i ->> 'cost')::numeric,
         (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;
  INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
  SELECT v_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'accounting', v_inv
  FROM jsonb_array_elements(v_items) i;
  v_entry := app.acc_post(v_seller, 'sale', v_date, 'فاکتور فروش ' || v_number || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''),
    'invoice', v_inv,
    pay.lines || jsonb_build_array(
      jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', v_due, 'customer_id', v_cust),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'sales'), 'credit', v_goods),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'shipping_income'), 'credit', v_ship),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'tax_payable'), 'credit', v_tax),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'cogs'), 'debit', round(v_cogs, 0)),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', round(v_cogs, 0))),
    v_key);
  UPDATE public.invoices SET posted_entry_id = v_entry WHERE seller_id = v_seller AND id = v_inv;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'entry_id', v_entry, 'total', v_total,
                            'paid', pay.total, 'due', v_due, 'cost_of_goods', round(v_cogs, 0), 'reused', false);
END $function$;

CREATE OR REPLACE FUNCTION public.pending_decisions_summary()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'campaigns', (SELECT count(*) FROM public.campaigns WHERE seller_id = (SELECT app.require_seller()) AND status = 'pending_approval'),
    'suggestions', (SELECT count(*) FROM public.smart_suggestions WHERE seller_id = (SELECT app.require_seller()) AND status = 'pending_approval' AND expires_at > now()),
    'bundles', (SELECT count(*) FROM public.bundle_offers WHERE seller_id = (SELECT app.require_seller()) AND status = 'proposed'),
    'corrections', (SELECT count(*) FROM public.uplift_corrections WHERE seller_id = (SELECT app.require_seller()) AND status = 'proposed'),
    'referrals', (SELECT count(*) FROM public.referral_logs WHERE seller_id = (SELECT app.require_seller()) AND status = 'review'),
    'held_back', (SELECT count(*) FROM public.campaigns WHERE seller_id = (SELECT app.require_seller()) AND status = 'approved' AND decision_note = 'regate_non_incremental_profit'),
    -- 0112: findings of the insight cycle waiting for the owner's approval
    'insights', (SELECT count(*) FROM public.insights WHERE seller_id = (SELECT app.require_seller()) AND status = 'open' AND automation = 'approval'))
$function$;

-- one finding: refresh the open row, or open one unless the same action on the same subject was rejected or undone
-- in the last 30 days, or done and not yet 28 days old (measured first, never repeated blindly: GR-11)
CREATE OR REPLACE FUNCTION app.insight_upsert(p_seller uuid, p_as_of date, p_feature text, p_action text, p_automation text,
  p_subject_type text, p_subject_id uuid, p_subject_key text, p_subject_name text, p_finding text, p_data jsonb, p_analysis jsonb,
  p_proposal jsonb, p_expected numeric, p_basis text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_id uuid;
BEGIN
  UPDATE public.insights i
     SET finding = p_finding, data = p_data, analysis = p_analysis, proposal = p_proposal, expected_value = round(p_expected, 0),
         value_basis = p_basis, automation = p_automation, subject_name = p_subject_name, last_seen = greatest(i.last_seen, p_as_of)
   WHERE i.seller_id = p_seller AND i.action = p_action AND i.subject_key = p_subject_key AND i.status = 'open'
  RETURNING i.id INTO v_id;
  IF v_id IS NOT NULL THEN RETURN v_id; END IF;
  IF EXISTS (SELECT 1 FROM public.insights i WHERE i.seller_id = p_seller AND i.action = p_action AND i.subject_key = p_subject_key
               AND ((i.status IN ('rejected', 'undone') AND i.decided_at > app.day_start(p_as_of) - interval '30 days')
                 OR (i.status = 'done' AND i.executed_at > app.day_start(p_as_of) - interval '28 days'))) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.insights (seller_id, feature, action, automation, subject_type, subject_id, subject_key, subject_name, finding,
                               data, analysis, proposal, expected_value, value_basis, first_seen, last_seen, idempotency_key)
  VALUES (p_seller, p_feature, p_action, p_automation, p_subject_type, p_subject_id, p_subject_key, p_subject_name, p_finding,
          p_data, p_analysis, p_proposal, round(p_expected, 0), p_basis, p_as_of, p_as_of,
          p_feature || ':' || p_action || ':' || p_subject_key || ':' || p_as_of)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  RETURN v_id;
END
$function$;
ALTER FUNCTION app.insight_upsert(uuid, date, text, text, text, text, uuid, text, text, text, jsonb, jsonb, jsonb, numeric, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.insight_upsert(uuid, date, text, text, text, text, uuid, text, text, text, jsonb, jsonb, jsonb, numeric, text) FROM PUBLIC;

-- run the action of one open insight (the worker for auto ones, the owner's approval for the others)
CREATE OR REPLACE FUNCTION app.insight_execute(p_id uuid, p_user uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  i public.insights%ROWTYPE;
  v_old numeric; v_new numeric; v_prev boolean; v_exec jsonb;
BEGIN
  SELECT * INTO i FROM public.insights WHERE id = p_id AND seller_id = v_seller AND status = 'open' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'this insight is not open' USING ERRCODE = 'P0002'; END IF;
  IF i.automation = 'info' THEN RAISE EXCEPTION 'an information note has no action to run' USING ERRCODE = '22023'; END IF;
  IF i.action IN ('set_price', 'markdown') THEN
    SELECT sale_price INTO v_old FROM public.products WHERE seller_id = v_seller AND id = i.subject_id FOR UPDATE;
    IF v_old IS DISTINCT FROM (i.data ->> 'price')::numeric THEN
      RAISE EXCEPTION 'the price changed since the analysis; it is analysed again tonight' USING ERRCODE = '22023';
    END IF;
    v_new := (i.proposal ->> 'new_price')::numeric;
    UPDATE public.products SET sale_price = v_new WHERE seller_id = v_seller AND id = i.subject_id;
    v_exec := jsonb_build_object('old_price', v_old, 'new_price', v_new);
  ELSIF i.action = 'pause_reorder' THEN
    UPDATE public.products SET reorder_paused = true WHERE seller_id = v_seller AND id = i.subject_id;
    v_exec := jsonb_build_object('reorder_paused', true);
  ELSIF i.action = 'pause_action_kind' THEN
    SELECT enabled INTO v_prev FROM public.action_kind_switches WHERE seller_id = v_seller AND kind = i.subject_key;
    INSERT INTO public.action_kind_switches (seller_id, kind, enabled, note, decided_by, decided_at)
    VALUES (v_seller, i.subject_key, false, 'خاموش خودکار: با گروه کنترل سود نداد (چرخه بینش)', p_user, now())
    ON CONFLICT (seller_id, kind) DO UPDATE SET enabled = false, note = EXCLUDED.note, decided_by = EXCLUDED.decided_by, decided_at = now();
    v_exec := jsonb_build_object('previously_enabled', coalesce(v_prev, true));
  ELSIF i.action = 'cash_only' THEN
    UPDATE public.customers SET cash_only = true WHERE seller_id = v_seller AND id = i.subject_id;
    v_exec := jsonb_build_object('cash_only', true);
  ELSIF i.action = 'buy_list' THEN
    -- the list is the action: prepared for the owner; nothing is ordered or paid
    v_exec := jsonb_build_object('lines', jsonb_array_length(coalesce(i.data -> 'lines', '[]')), 'ordered', false);
  END IF;
  UPDATE public.insights SET status = 'done', executed_at = now(), execution = v_exec,
         decided_by = p_user, decided_at = CASE WHEN p_user IS NOT NULL THEN now() END
   WHERE id = p_id;
  RETURN v_exec;
END
$function$;
ALTER FUNCTION app.insight_execute(uuid, uuid) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.insight_execute(uuid, uuid) FROM PUBLIC;

-- the nightly cycle for the worker's store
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
ALTER FUNCTION public.refresh_insights(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.refresh_insights(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_insights(date) TO app_worker;

CREATE OR REPLACE FUNCTION public.decide_insight(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_note text := nullif(btrim(p_note), ''); v_exec jsonb; i public.insights%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner decides' USING ERRCODE = '42501'; END IF;
  SELECT * INTO i FROM public.insights WHERE id = p_id AND seller_id = v_seller AND status = 'open';
  IF NOT FOUND THEN RAISE EXCEPTION 'this insight is not open' USING ERRCODE = 'P0002'; END IF;
  IF NOT p_approve THEN
    IF v_note IS NULL THEN RAISE EXCEPTION 'reason is required' USING ERRCODE = '22023'; END IF;
    UPDATE public.insights SET status = 'rejected', decided_by = app.current_user_id(), decided_at = now(), decision_note = left(v_note, 500) WHERE id = p_id;
    RETURN jsonb_build_object('status', 'rejected');
  END IF;
  IF i.automation <> 'approval' THEN RAISE EXCEPTION 'nothing to approve on this insight' USING ERRCODE = '22023'; END IF;
  v_exec := app.insight_execute(p_id, app.current_user_id());
  UPDATE public.insights SET decision_note = left(v_note, 500) WHERE id = p_id;
  RETURN jsonb_build_object('status', 'done', 'execution', v_exec);
END
$function$;
ALTER FUNCTION public.decide_insight(uuid, boolean, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.decide_insight(uuid, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_insight(uuid, boolean, text) TO authenticated;

-- back to the state before the action (a reason is needed); the price only when nobody changed it since
CREATE OR REPLACE FUNCTION public.undo_insight(p_id uuid, p_note text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_note text := nullif(btrim(p_note), ''); i public.insights%ROWTYPE; v_now numeric;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner decides' USING ERRCODE = '42501'; END IF;
  IF v_note IS NULL THEN RAISE EXCEPTION 'reason is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO i FROM public.insights WHERE id = p_id AND seller_id = v_seller AND status = 'done' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'only a done action can be undone' USING ERRCODE = 'P0002'; END IF;
  IF i.action IN ('set_price', 'markdown') THEN
    SELECT sale_price INTO v_now FROM public.products WHERE seller_id = v_seller AND id = i.subject_id FOR UPDATE;
    IF v_now IS DISTINCT FROM (i.execution ->> 'new_price')::numeric THEN
      RAISE EXCEPTION 'the price changed again since; change it on the product' USING ERRCODE = '22023';
    END IF;
    UPDATE public.products SET sale_price = (i.execution ->> 'old_price')::numeric WHERE seller_id = v_seller AND id = i.subject_id;
  ELSIF i.action = 'pause_reorder' THEN
    UPDATE public.products SET reorder_paused = false WHERE seller_id = v_seller AND id = i.subject_id;
  ELSIF i.action = 'pause_action_kind' THEN
    UPDATE public.action_kind_switches SET enabled = true, note = left(v_note, 500), decided_by = app.current_user_id(), decided_at = now()
     WHERE seller_id = v_seller AND kind = i.subject_key;
  ELSIF i.action = 'cash_only' THEN
    UPDATE public.customers SET cash_only = false WHERE seller_id = v_seller AND id = i.subject_id;
  ELSE
    RAISE EXCEPTION 'nothing to undo for this action' USING ERRCODE = '22023';
  END IF;
  UPDATE public.insights SET status = 'undone', decided_by = app.current_user_id(), decided_at = now(), decision_note = left(v_note, 500) WHERE id = p_id;
  RETURN jsonb_build_object('status', 'undone');
END
$function$;
ALTER FUNCTION public.undo_insight(uuid, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.undo_insight(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.undo_insight(uuid, text) TO authenticated;

-- the owner lifts (or sets) cash only on the customer's page
CREATE OR REPLACE FUNCTION public.set_cash_only(p_customer uuid, p_on boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner decides' USING ERRCODE = '42501'; END IF;
  UPDATE public.customers SET cash_only = p_on WHERE seller_id = (SELECT app.require_seller()) AND id = p_customer;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002'; END IF;
  RETURN p_on;
END
$function$;
ALTER FUNCTION public.set_cash_only(uuid, boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.set_cash_only(uuid, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_cash_only(uuid, boolean) TO authenticated;

-- the five steps per feature over the last p_days (RLS: the caller's store; credit for the owner only)
CREATE OR REPLACE FUNCTION public.insight_cycle(p_days integer DEFAULT 90)
 RETURNS TABLE (feature text, findings integer, open_approval integer, open_info integer, auto_done integer, approved integer, rejected integer,
                expired integer, undone integer, expected_value numeric, measured integer, measured_value numeric, last_seen date)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT i.feature, count(*)::integer,
         count(*) FILTER (WHERE i.status = 'open' AND i.automation = 'approval')::integer,
         count(*) FILTER (WHERE i.status = 'open' AND i.automation = 'info')::integer,
         count(*) FILTER (WHERE i.status IN ('done', 'undone') AND i.decided_by IS NULL)::integer,
         count(*) FILTER (WHERE i.status IN ('done', 'undone') AND i.decided_by IS NOT NULL AND i.automation = 'approval')::integer,
         count(*) FILTER (WHERE i.status = 'rejected')::integer,
         count(*) FILTER (WHERE i.status = 'expired')::integer,
         count(*) FILTER (WHERE i.status = 'undone')::integer,
         round(sum(i.expected_value) FILTER (WHERE i.status = 'done'), 0),
         count(*) FILTER (WHERE i.measured_value IS NOT NULL)::integer,
         round(sum(i.measured_value), 0),
         max(i.last_seen)
  FROM public.insights i
  WHERE i.created_at >= now() - make_interval(days => p_days) OR i.status = 'open'
  GROUP BY i.feature
$function$;
REVOKE ALL ON FUNCTION public.insight_cycle(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.insight_cycle(integer) TO authenticated;

REVOKE CREATE ON SCHEMA app FROM app_definer;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.pending_decisions_summary()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'campaigns', (SELECT count(*) FROM public.campaigns WHERE seller_id = (SELECT app.require_seller()) AND status = 'pending_approval'),
    'suggestions', (SELECT count(*) FROM public.smart_suggestions WHERE seller_id = (SELECT app.require_seller()) AND status = 'pending_approval' AND expires_at > now()),
    'bundles', (SELECT count(*) FROM public.bundle_offers WHERE seller_id = (SELECT app.require_seller()) AND status = 'proposed'),
    'corrections', (SELECT count(*) FROM public.uplift_corrections WHERE seller_id = (SELECT app.require_seller()) AND status = 'proposed'),
    'referrals', (SELECT count(*) FROM public.referral_logs WHERE seller_id = (SELECT app.require_seller()) AND status = 'review'),
    'held_back', (SELECT count(*) FROM public.campaigns WHERE seller_id = (SELECT app.require_seller()) AND status = 'approved' AND decision_note = 'regate_non_incremental_profit'))
$function$;

CREATE OR REPLACE FUNCTION public.acc_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_key text := 'sale:' || coalesce(p ->> 'idempotency_key', ''); v_date date := app.acc_date(p);
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; x jsonb; pr public.products%ROWTYPE;
  v_q integer; v_price numeric; v_idisc numeric; v_sub numeric := 0; v_ldisc numeric := 0; v_cogs numeric := 0; v_profit numeric := 0;
  v_disc numeric := app.acc_amount(p, 'discount_amount'); v_ship numeric := app.acc_amount(p, 'shipping'); v_tax numeric := app.acc_amount(p, 'tax');
  v_goods numeric; v_total numeric; pay record; v_due numeric; v_no integer; v_number text; v_inv uuid; v_entry uuid; v_at timestamptz;
  v_items jsonb := '[]';
BEGIN
  IF length(v_key) < 12 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT i.id, i.order_number, i.total_amount INTO v_inv, v_number, v_total
    FROM public.acc_entries e JOIN public.invoices i ON i.seller_id = e.seller_id AND i.id = e.source_id
   WHERE e.seller_id = v_seller AND e.idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'total', v_total, 'reused', true); END IF;
  IF v_cust IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN
    RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002';
  END IF;
  IF jsonb_array_length(coalesce(p -> 'items', '[]')) = 0 THEN RAISE EXCEPTION 'an invoice needs at least one item' USING ERRCODE = '22023'; END IF;
  -- 0063: lock the products (in a fixed order) before reading their stock and average cost
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(p -> 'items') li) ORDER BY id FOR UPDATE;
  FOR x IN SELECT value FROM jsonb_array_elements(p -> 'items') LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_idisc := app.acc_amount(x, 'discount_amount');
    IF v_q IS NULL OR v_q <= 0 THEN RAISE EXCEPTION 'quantity must be a positive whole number' USING ERRCODE = '22023'; END IF;
    IF v_price < 0 OR v_idisc > v_q * v_price THEN RAISE EXCEPTION 'invalid price or discount for %', pr.name USING ERRCODE = '22023'; END IF;
    v_sub := v_sub + v_q * v_price; v_ldisc := v_ldisc + v_idisc;
    v_cogs := v_cogs + v_q * pr.cost_price;
    v_profit := v_profit + v_q * v_price - v_idisc - v_q * pr.cost_price;
    v_items := v_items || jsonb_build_object('product_id', pr.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', pr.cost_price);
  END LOOP;
  v_goods := v_sub - v_ldisc - v_disc;
  IF v_goods < 0 THEN RAISE EXCEPTION 'the discount is larger than the goods' USING ERRCODE = '22023'; END IF;
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'debit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the invoice total (enter the change as less)' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;
  IF v_due > 0 AND v_cust IS NULL THEN RAISE EXCEPTION 'a sale on credit needs a customer' USING ERRCODE = '22023'; END IF;

  LOOP   -- invoice number S-000001.. (skips a number an import already used)
    v_no := app.acc_next_no(v_seller, 'sale');
    v_number := 'S-' || lpad(v_no::text, 6, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND order_number = v_number);
  END LOOP;
  v_at := CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END;
  PERFORM set_config('app.acc_posting', 'on', true);
  INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount,
                               total_amount, net_profit, purchased_at)
  VALUES (v_seller, v_cust, v_number, 'completed', v_sub, v_ldisc + v_disc, v_ship, v_tax, v_total, v_profit - v_disc, v_at)
  RETURNING id INTO v_inv;
  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT v_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric, (i ->> 'cost')::numeric,
         (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;
  INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
  SELECT v_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'accounting', v_inv
  FROM jsonb_array_elements(v_items) i;
  v_entry := app.acc_post(v_seller, 'sale', v_date, 'فاکتور فروش ' || v_number || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''),
    'invoice', v_inv,
    pay.lines || jsonb_build_array(
      jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', v_due, 'customer_id', v_cust),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'sales'), 'credit', v_goods),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'shipping_income'), 'credit', v_ship),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'tax_payable'), 'credit', v_tax),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'cogs'), 'debit', round(v_cogs, 0)),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', round(v_cogs, 0))),
    v_key);
  UPDATE public.invoices SET posted_entry_id = v_entry WHERE seller_id = v_seller AND id = v_inv;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'entry_id', v_entry, 'total', v_total,
                            'paid', pay.total, 'due', v_due, 'cost_of_goods', round(v_cogs, 0), 'reused', false);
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

CREATE OR REPLACE FUNCTION public.credit_cost(p_as_of date, p_monthly_rate numeric DEFAULT NULL::numeric)
 RETURNS TABLE(customer_id uuid, customer_name text, phone text, receivable numeric, receivable_age_days numeric, receivable_value_lost numeric, open_cheques integer, open_cheques_amount numeric, cheque_wait_days numeric, cheque_value_lost numeric, bounced_cheques integer, profit_365 numeric, total_cost numeric, monthly_rate numeric, rate_source text, verdict text, evidence jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_pi numeric; v_src text;
BEGIN
  PERFORM app.acc_require_owner();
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

DROP FUNCTION IF EXISTS public.insight_cycle(integer);
DROP FUNCTION IF EXISTS public.set_cash_only(uuid, boolean);
DROP FUNCTION IF EXISTS public.undo_insight(uuid, text);
DROP FUNCTION IF EXISTS public.decide_insight(uuid, boolean, text);
DROP FUNCTION IF EXISTS public.refresh_insights(date);
DROP FUNCTION IF EXISTS app.insight_execute(uuid, uuid);
DROP FUNCTION IF EXISTS app.insight_upsert(uuid, date, text, text, text, text, uuid, text, text, text, jsonb, jsonb, jsonb, numeric, text);
DROP FUNCTION IF EXISTS app.credit_cost_rows(date, numeric);
REVOKE EXECUTE ON FUNCTION public.price_increase_suggestions(date), public.product_pnl(date, integer),
  public.action_scoreboard(integer), public.buy_plan(date, numeric, integer), public.competitor_alerts(date),
  public.price_change_results(date) FROM app_definer;
DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.insights) OR EXISTS (SELECT 1 FROM public.customers WHERE cash_only)
      OR EXISTS (SELECT 1 FROM public.products WHERE reorder_paused))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'insights or decision flags exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP TABLE IF EXISTS public.insights;
DROP TRIGGER IF EXISTS products_audit_reorder_paused ON public.products;
DROP TRIGGER IF EXISTS customers_audit_cash_only ON public.customers;
DROP TRIGGER IF EXISTS products_guard_reorder_paused ON public.products;
DROP TRIGGER IF EXISTS customers_guard_cash_only ON public.customers;
DROP FUNCTION IF EXISTS app.guard_decision_flag();
REVOKE UPDATE (reorder_paused) ON public.products FROM app_definer;
REVOKE UPDATE (cash_only) ON public.customers FROM app_definer;
ALTER TABLE public.products DROP COLUMN IF EXISTS reorder_paused;
ALTER TABLE public.customers DROP COLUMN IF EXISTS cash_only;
