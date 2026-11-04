-- =============================================================================
-- 20261005000111_credit_cost
-- With prices rising every month, a sale on account or against a dated cheque
-- is paid in money that is worth less when it arrives. The books show who owes
-- what, never what the wait costs.
-- - public.credit_cost(as_of, monthly_rate): per customer with an open balance
--   or an open received cheque (owner only, read from the books):
--   * receivable: what they owe on account today and its age, oldest unpaid
--     sales first (first in, first out); value lost so far =
--     Σ unpaid part × (1 − (1 + π)^(−age in months));
--   * open received cheques: amount, average days from receipt to due date,
--     and the value lost over that wait;
--   * bounced cheques in the last 365 days;
--   * the customer's net profit in the last 365 days (valid invoices, GR-08)
--     and a verdict: credit_costs_more (the wait costs at least that profit),
--     bounced, watch (more than a quarter of it) or ok.
--   π = the owner's monthly rate when given, else the store's own price index
--   (0097, average monthly change of the last 3 periods); without either no
--   cost is put on the wait (said in the evidence). The evidence also gives
--   the surcharge that keeps a 30, 60 or 90 day credit price worth a cash
--   price: (1 + π)^(days / 30.44) − 1 (GR-09). Nothing is changed.
-- Down: the function is dropped.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE OR REPLACE FUNCTION public.credit_cost(p_as_of date, p_monthly_rate numeric DEFAULT NULL)
 RETURNS TABLE (customer_id uuid, customer_name text, phone text, receivable numeric, receivable_age_days numeric, receivable_value_lost numeric,
                open_cheques integer, open_cheques_amount numeric, cheque_wait_days numeric, cheque_value_lost numeric, bounced_cheques integer,
                profit_365 numeric, total_cost numeric, monthly_rate numeric, rate_source text, verdict text, evidence jsonb)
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
COMMENT ON FUNCTION public.credit_cost(date, numeric) IS 'what waiting for credit sales and cheques costs per customer at the monthly price rise (0111); owner only';
ALTER FUNCTION public.credit_cost(date, numeric) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.credit_cost(date, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.credit_cost(date, numeric) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.credit_cost(date, numeric);
