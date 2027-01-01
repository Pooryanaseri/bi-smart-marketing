-- +migrate Up
CREATE OR REPLACE FUNCTION app.price_index_rows(p_as_of date, p_periods integer DEFAULT 36)
 RETURNS TABLE (seller_id uuid, period integer, period_end date, matched integer, change numeric, to_today numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH items AS (
    SELECT i.seller_id, l.product_id, (p_as_of-(i.purchased_at AT TIME ZONE app.business_tz())::date)/30 AS period,
      sum(l.quantity) q,sum(l.unit_price*l.quantity) v
    FROM public.v_valid_invoices i JOIN public.invoice_items l USING(seller_id)
    WHERE i.id=l.invoice_id AND i.status='completed' AND i.purchased_at>=app.day_start(p_as_of-30*(p_periods+1)+1)
      AND i.purchased_at<app.day_start(p_as_of+1)
    GROUP BY 1,2,3
  ), paired AS (
    SELECT *,lag(period) OVER w newer,lag(q) OVER w nq,lag(v) OVER w nv,
      sum(v) OVER (PARTITION BY seller_id,period) basket
    FROM items WINDOW w AS (PARTITION BY seller_id,product_id ORDER BY period)
  ), links AS (
    SELECT seller_id,period,count(*)::int n,sum(v) old_sales,sum(nv) new_sales,
      sqrt((sum(nv*q/nq)/sum(v))*(sum(nv)/sum(v*nq/q))) factor
    FROM paired WHERE newer=period-1 AND v>0 AND nv>0 GROUP BY 1,2
  ), totals AS (
    SELECT seller_id,period,max(basket) amount FROM paired GROUP BY 1,2
  ), steps AS (
    SELECT s.id sid,g.k,coalesce(l.n,0) n,
      CASE WHEN l.n>=3 AND l.old_sales>=0.6*a.amount AND l.new_sales>=0.6*b.amount THEN l.factor END ratio
    FROM public.sellers s CROSS JOIN generate_series(0,p_periods) g(k)
    LEFT JOIN links l ON l.seller_id=s.id AND l.period=g.k
    LEFT JOIN totals a ON a.seller_id=s.id AND a.period=g.k
    LEFT JOIN totals b ON b.seller_id=s.id AND b.period=g.k-1
  )
  SELECT sid,k,p_as_of-30*k,n,round(ratio-1,6),
     CASE WHEN k=0 THEN 1 WHEN count(ratio) OVER w=k THEN exp(sum(ln(ratio)) OVER w) END
  FROM steps WINDOW w AS (PARTITION BY sid ORDER BY k ROWS UNBOUNDED PRECEDING)
$function$;

CREATE OR REPLACE FUNCTION public.real_sales_by_period(p_as_of date, p_periods integer DEFAULT 14)
 RETURNS TABLE (period integer, period_end date, revenue numeric, real_revenue numeric, matched integer, price_change numeric, to_today numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT (p_as_of - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30 AS period, sum(i.total_amount) AS revenue
    FROM public.v_valid_invoices i
    WHERE i.status = 'completed'
      AND i.purchased_at < app.day_start(p_as_of+1) AND i.purchased_at >= app.day_start(p_as_of - 30 * (least(p_periods, 36) + 1) + 1)
    GROUP BY 1
  )
  SELECT x.period, x.period_end, coalesce(s.revenue, 0), round(coalesce(s.revenue, 0) * x.to_today, 0), x.matched, x.change, x.to_today
  FROM app.price_index_rows(p_as_of, least(p_periods, 36)) x
  LEFT JOIN s ON s.period = x.period
  WHERE x.seller_id = (SELECT app.current_seller_id())
  ORDER BY x.period DESC
$function$;

CREATE OR REPLACE FUNCTION public.customer_rfm(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS TABLE(seller_id uuid, customer_id uuid, customer_code text, full_name text, marketing_consent boolean, first_purchase_at timestamp with time zone, last_purchase_at timestamp with time zone, lifetime_orders integer, recency_days integer, frequency integer, monetary numeric, net_profit numeric, aov numeric, ipi_days numeric, return_rate numeric, discount_ratio numeric, expected_next_purchase date, churn_probability numeric, clv numeric, satisfaction_score integer, monetary_threshold numeric, r_score integer, f_score integer, m_score integer, m_value numeric, segment text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.rfm_window_days, 365)     AS window_days,
         coalesce(s.r_recent_days, 45)        AS r_recent,
         coalesce(s.r_at_risk_days, 90)       AS r_at_risk,
         coalesce(s.r_churned_days, 180)      AS r_churned,
         coalesce(s.f_high, 4)                AS f_high,
         coalesce(s.m_high_percentile, 0.75)  AS m_pct,
         coalesce(s.new_max_orders, 2)        AS new_max,
         coalesce(s.churn_k, 2)               AS k,
         coalesce(s.clv_lifetime_years, 3)    AS life_years,
         coalesce(s.f_score_breaks, '{2,3,5,8}'::integer[]) AS fb,
         coalesce(s.m_basis, 'revenue')       AS m_basis,
         coalesce(s.m_scope, 'lifetime')      AS m_scope,
         s.ship_cost_per_order AS ship_cost, s.payment_fee_pct AS fee_pct, s.cod_fee_per_order AS cod_fee,   -- 0078
         s.return_cost_per_order AS ret_cost
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
dfl AS (
  -- 0097: with inflation_adjust, amounts in today's toman (the store's own price index); otherwise factor 1
  SELECT x.seller_id, x.period, x.to_today
  FROM app.price_index_rows(p_as_of-1, 36) x
  JOIN public.analytics_settings s ON s.seller_id = x.seller_id AND s.inflation_adjust
),
orders AS (
  SELECT inv.seller_id, inv.customer_id, inv.status, inv.purchased_at,
         inv.total_amount * coalesce(d.to_today, 1) AS total_amount, inv.net_profit * coalesce(d.to_today, 1) AS net_profit,
         inv.discount_amount * coalesce(d.to_today,1) AS discount_amount,
         inv.shipping_cost * coalesce(d.to_today, 1) AS shipping_cost,
         (inv.total_amount - inv.wallet_amount) * coalesce(d.to_today, 1) AS paid, inv.payment_method   -- 0078: cost to serve
  FROM public.v_valid_invoices inv
  CROSS JOIN params
  LEFT JOIN dfl d ON d.seller_id = inv.seller_id
   AND d.period = (p_as_of-1 - (inv.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30
  WHERE inv.customer_id IS NOT NULL
    AND inv.status IN ('completed', 'returned')
    AND inv.purchased_at < params.cutoff
),
agg AS (
  SELECT o.seller_id, o.customer_id, c.window_days, params.cutoff,
         count(*) FILTER (WHERE o.status = 'completed')::integer AS lifetime_orders,
         count(*) FILTER (WHERE o.status = 'returned')::integer  AS returned_orders,
         count(*) FILTER (WHERE o.status = 'completed' AND o.discount_amount > 0)::integer AS discounted_orders,
         min(o.purchased_at) FILTER (WHERE o.status = 'completed') AS first_at,
         max(o.purchased_at) FILTER (WHERE o.status = 'completed') AS last_at,
         count(*) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days))::integer AS freq,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS monetary,
         coalesce(sum(o.net_profit) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS net_profit,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'), 0) AS lifetime_revenue,
         coalesce(sum(o.net_profit)   FILTER (WHERE o.status = 'completed'), 0) AS lifetime_profit,
         -- 0078: shipping charged on kept orders; paid online on any order (a gateway fee is not refunded); COD orders kept
         coalesce(sum(o.shipping_cost) FILTER (WHERE o.status = 'completed'), 0) AS ship_charged,
         coalesce(sum(o.paid) FILTER (WHERE o.payment_method = 'online'), 0) AS online_paid,
         count(*) FILTER (WHERE o.status = 'completed' AND o.payment_method = 'cod')::integer AS cod_orders,
         count(*) FILTER (WHERE o.payment_method IS NULL)::integer AS unknown_pm_orders   -- no fee is guessed for these
  FROM orders o
  JOIN cfg c ON c.seller_id = o.seller_id
  CROSS JOIN params
  GROUP BY o.seller_id, o.customer_id, c.window_days, params.cutoff
),
mkt AS (
  -- 0078: messages queued to the customer before the cutoff, at the cost the campaign measurement charges (suppressed: none)
  SELECT l.seller_id, l.customer_id, count(*)::integer AS messages, sum(u.unit_cost) AS cost
  FROM public.campaign_logs l
  JOIN (SELECT c.seller_id, c.id,
               CASE c.channel WHEN 'sms' THEN coalesce(s.cost_per_message_sms, 100) * app.sms_parts(c.message, coalesce(s.sms_footer_chars, 96))
                              WHEN 'email' THEN coalesce(s.cost_per_message_email, 20) ELSE coalesce(s.cost_per_message_push, 0) END AS unit_cost
          FROM public.campaigns c LEFT JOIN public.messaging_settings s ON s.seller_id = c.seller_id) u
    ON u.seller_id = l.seller_id AND u.id = l.campaign_id
  CROSS JOIN params
  WHERE l.status <> 'suppressed' AND l.queued_at < params.cutoff
  GROUP BY l.seller_id, l.customer_id
),
base AS (
  SELECT a.*, coalesce(mk.messages, 0) AS messages, round(coalesce(mk.cost, 0), 0) AS mkt_cost,   -- 0078
         floor(extract(epoch FROM a.cutoff - a.last_at) / 86400)::integer AS recency,
         CASE WHEN a.lifetime_orders >= 2
              THEN round((extract(epoch FROM a.last_at - a.first_at) / 86400 / (a.lifetime_orders - 1))::numeric, 1)
         END AS ipi
  FROM agg a
  LEFT JOIN mkt mk ON mk.seller_id = a.seller_id AND mk.customer_id = a.customer_id
  WHERE a.lifetime_orders > 0
),
seller_stats AS (
  SELECT b.seller_id,
         percentile_cont(0.5) WITHIN GROUP (ORDER BY b.ipi) AS median_ipi,
         percentile_cont(c.m_pct) WITHIN GROUP (ORDER BY b.monetary)
           FILTER (WHERE b.freq > 0) AS m_threshold
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  GROUP BY b.seller_id, c.m_pct
),
metrics AS (
  SELECT b.*, c.r_recent, c.r_at_risk, c.r_churned, c.f_high, c.m_pct, c.new_max, c.k, c.life_years,
         c.fb, c.m_basis, c.m_scope,
         CASE WHEN c.m_scope = 'lifetime'
              THEN CASE WHEN c.m_basis = 'net_profit' THEN b.lifetime_profit ELSE b.lifetime_revenue END
              ELSE CASE WHEN c.m_basis = 'net_profit' THEN b.net_profit ELSE b.monetary END END AS m_val,
         round(ss.m_threshold::numeric, 2) AS m_threshold,
         (b.ipi IS NULL) AS ipi_is_fallback,
         coalesce(b.ipi, round(ss.median_ipi::numeric, 1)) AS ipi_eff,
         CASE WHEN b.freq > 0 THEN round(b.monetary / b.freq, 2) END AS aov_val,
         CASE WHEN b.lifetime_revenue > 0 THEN b.lifetime_profit / b.lifetime_revenue END AS margin,
         co.ship_paid, co.fees, co.ret_costs, co.ship_on, co.fee_on, co.cod_on, co.ret_on,
         -- 0078: contribution = net profit + shipping charged - shipping paid (when entered) - fees - returns - messages
         b.lifetime_profit + CASE WHEN co.ship_on THEN b.ship_charged - co.ship_paid ELSE 0 END - co.fees - co.ret_costs - b.mkt_cost AS contribution,
         round(b.returned_orders::numeric / (b.lifetime_orders + b.returned_orders), 3) AS ret_rate,
         round(b.discounted_orders::numeric / b.lifetime_orders, 3) AS disc_ratio
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  JOIN seller_stats ss ON ss.seller_id = b.seller_id
  -- 0078: cost to serve over the customer's lifetime; a cost the owner has not entered counts as 0 and is reported as such
  CROSS JOIN LATERAL (
    SELECT CASE WHEN c.ship_cost IS NOT NULL THEN c.ship_cost * (b.lifetime_orders + b.returned_orders) END AS ship_paid,
           round(coalesce(c.fee_pct, 0) / 100 * b.online_paid + coalesce(c.cod_fee, 0) * b.cod_orders, 0) AS fees,
           coalesce(c.ret_cost, 0) * b.returned_orders AS ret_costs,
           c.ship_cost IS NOT NULL AS ship_on, c.fee_pct IS NOT NULL AS fee_on, c.cod_fee IS NOT NULL AS cod_on, c.ret_cost IS NOT NULL AS ret_on
  ) co
),
ranked AS (
  -- PDF §5: scores 1..5 per seller. R and M by quantile (percent_rank, so equal
  -- values get equal scores and the lowest value always scores 1); F by
  -- configurable thresholds, because purchase counts tie heavily (most
  -- customers buy once) and a quantile would give one-time buyers F=3.
  SELECT m.*,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.recency DESC)))::integer AS r_sc,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.m_val)))::integer AS m_sc,
         (1 + (m.freq >= m.fb[1])::integer + (m.freq >= m.fb[2])::integer
            + (m.freq >= m.fb[3])::integer + (m.freq >= m.fb[4])::integer) AS f_sc
  FROM metrics m
),
scored AS (
  SELECT r.*,
         min(r.m_val) FILTER (WHERE r.m_sc >= 4) OVER (PARTITION BY r.seller_id) AS m4_min,
         -- 0166: every customer in one of the five groups, on the store's own boundaries (set from its kind of store,
         -- 0093, and re-proposed from its own sales, 0094): first match wins
         CASE
           WHEN r.recency >= r.r_churned THEN 'Churned'
           WHEN r.recency >= r.r_at_risk THEN 'At Risk'
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold THEN 'VIP'
           WHEN r.lifetime_orders <= r.new_max THEN 'New'
           ELSE 'Opportunity'
         END AS seg,
         format('R=%s F=%s M=%s → %s', r.r_sc, r.f_sc, r.m_sc, CASE
           WHEN r.recency >= r.r_churned THEN format('Churned: %s days since the last purchase >= %s (the store''s churned boundary)', r.recency, r.r_churned)
           WHEN r.recency >= r.r_at_risk THEN format('At Risk: %s days since the last purchase >= %s (the store''s at-risk boundary)', r.recency, r.r_at_risk)
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold
             THEN format('VIP: %s purchases in the window >= %s and %s >= %s (the store''s top %s%% by spend)', r.freq, r.f_high, round(r.monetary), round(r.m_threshold), round((1 - r.m_pct) * 100))
           WHEN r.lifetime_orders <= r.new_max THEN format('New: %s purchase(s) <= %s, still active', r.lifetime_orders, r.new_max)
           ELSE format('Opportunity: active, %s purchases in the window and %s spent: not yet frequent and big', r.freq, round(r.monetary)) END) AS seg_reason,
         CASE WHEN r.ipi_eff > 0
              THEN round(greatest(0, least(1, r.recency / (r.k * r.ipi_eff) - 1)), 3)
         END AS churn_p
  FROM ranked r
)
SELECT
  s.seller_id, s.customer_id, cu.code,
  nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
  cu.marketing_consent AND NOT cu.archived_for_marketing,
  s.first_at, s.last_at, s.lifetime_orders, s.recency, s.freq,
  s.monetary, s.net_profit, s.aov_val, s.ipi_eff, s.ret_rate, s.disc_ratio,
  CASE WHEN s.ipi_eff IS NOT NULL THEN (s.last_at AT TIME ZONE app.business_tz())::date + ceil(s.ipi_eff)::integer END,
  s.churn_p,
  -- 0078: CLV on the contribution margin (after the cost to serve), not the gross margin
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.lifetime_revenue > 0
       THEN round(s.aov_val * 365 / s.ipi_eff * (s.contribution / s.lifetime_revenue) * s.life_years, 0) END,
  round(100 * (1 - s.ret_rate))::integer,
  round(s.m4_min, 2),
  s.r_sc, s.f_sc, s.m_sc, s.m_val,
  s.seg,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed; returned only for return_rate)',
    'segment', jsonb_build_object('name', s.seg, 'rule', s.seg_reason),
    'values', jsonb_build_object(
      'recency_days', s.recency, 'frequency', s.freq, 'monetary', s.monetary,
      'lifetime_orders', s.lifetime_orders, 'returned_orders', s.returned_orders,
      'ipi_days', s.ipi_eff, 'ipi_is_seller_median_fallback', s.ipi_is_fallback,
      'avg_margin', round(s.margin, 4),
      'contribution_margin', CASE WHEN s.lifetime_revenue > 0 THEN round(s.contribution / s.lifetime_revenue, 4) END,
      'cost_to_serve', jsonb_build_object(
        'lifetime_revenue', s.lifetime_revenue, 'lifetime_net_profit', s.lifetime_profit,
        'shipping_charged', CASE WHEN s.ship_on THEN s.ship_charged END, 'shipping_paid', s.ship_paid,
        'payment_fees', s.fees, 'orders_without_payment_method', s.unknown_pm_orders, 'return_costs', s.ret_costs, 'marketing_cost', s.mkt_cost, 'messages', s.messages,
        'contribution', round(s.contribution, 0),
        'entered', jsonb_build_object('shipping', s.ship_on, 'payment_fee', s.fee_on, 'cod_fee', s.cod_on, 'return_cost', s.ret_on)),
      'r_score', s.r_sc, 'f_score', s.f_sc, 'm_score', s.m_sc, 'm_value', s.m_val),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'inflation_adjusted', coalesce((SELECT a.inflation_adjust FROM public.analytics_settings a WHERE a.seller_id = s.seller_id), false), 'f_score_breaks', to_jsonb(s.fb), 'm_basis', s.m_basis, 'm_scope', s.m_scope,
      'm_score4_min', round(s.m4_min, 2), 'r_score_method', 'percent_rank of recency per seller (5 = most recent)', 'r_at_risk_days', s.r_at_risk, 'r_churned_days', s.r_churned, 'f_high', s.f_high, 'new_max_orders', s.new_max, 'm_high_threshold', s.m_threshold,
      'm_score_method', 'percent_rank of m_value per seller (1 = lowest)',
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'segments (0166): churned / at risk past the store''s day boundaries, VIP = frequent and top spend, new = first purchases, else opportunity; every customer is in one',
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model',
      'CLV uses the contribution margin: net profit after shipping, payment fees, returns and messages (costs the owner has not entered count as 0)'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION app.price_index_rows(p_as_of date, p_periods integer DEFAULT 36)
 RETURNS TABLE (seller_id uuid, period integer, period_end date, matched integer, change numeric, to_today numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH it AS (
    SELECT i.seller_id, it.product_id, (p_as_of - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30 AS period,
           sum(it.unit_price * it.quantity) / sum(it.quantity) AS price
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE it.product_id IS NOT NULL AND it.quantity > 0 AND it.unit_price > 0
      AND i.purchased_at < (p_as_of + 1)::timestamptz AND i.purchased_at >= (p_as_of - 30 * (p_periods + 1) + 1)::timestamptz
    GROUP BY 1, 2, 3
  ), step AS (
    -- a.period (older) -> a.period - 1 (newer): ln(newer price / older price), per product. 0154: the newer period
    -- by lag() over the product's periods instead of joining the list to itself (estimated at two rows, the join
    -- ran as a nested loop: 7.6k x 7.6k on a 150k-invoice store, 5-8 s); the same pairs, so the same medians.
    SELECT x.seller_id, x.period, count(*)::integer AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY ln(x.newer_price / x.price)) AS med
    FROM (SELECT it.*, lag(it.period) OVER w AS newer_period, lag(it.price) OVER w AS newer_price
            FROM it WINDOW w AS (PARTITION BY it.seller_id, it.product_id ORDER BY it.period)) x
    WHERE x.newer_period = x.period - 1
    GROUP BY x.seller_id, x.period
  ), g AS (
    SELECT s.id AS seller_id, p.period
    FROM public.sellers s CROSS JOIN generate_series(0, p_periods) AS p(period)
  )
  SELECT g.seller_id, g.period, p_as_of - 30 * g.period, coalesce(st.n, 0),
         CASE WHEN st.n >= 3 THEN round(exp(greatest(ln(0.7), least(ln(1.5), st.med)))::numeric - 1, 4) END,
         round(exp(coalesce(sum(CASE WHEN st.n >= 3 THEN greatest(ln(0.7), least(ln(1.5), st.med)) END)
           OVER (PARTITION BY g.seller_id ORDER BY g.period ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW), 0))::numeric, 4)
  FROM g LEFT JOIN step st ON st.seller_id = g.seller_id AND st.period = g.period
$function$;

CREATE OR REPLACE FUNCTION public.real_sales_by_period(p_as_of date, p_periods integer DEFAULT 14)
 RETURNS TABLE (period integer, period_end date, revenue numeric, real_revenue numeric, matched integer, price_change numeric, to_today numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT (p_as_of - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30 AS period, sum(i.total_amount) AS revenue
    FROM public.v_valid_invoices i
    WHERE i.status = 'completed'
      AND i.purchased_at < (p_as_of + 1)::timestamptz AND i.purchased_at >= (p_as_of - 30 * (least(p_periods, 36) + 1) + 1)::timestamptz
    GROUP BY 1
  )
  SELECT x.period, x.period_end, coalesce(s.revenue, 0), round(coalesce(s.revenue, 0) * x.to_today, 0), x.matched, x.change, x.to_today
  FROM app.price_index_rows(p_as_of, least(p_periods, 36)) x
  LEFT JOIN s ON s.period = x.period
  WHERE x.seller_id = (SELECT app.current_seller_id())
  ORDER BY x.period DESC
$function$;

CREATE OR REPLACE FUNCTION public.customer_rfm(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS TABLE(seller_id uuid, customer_id uuid, customer_code text, full_name text, marketing_consent boolean, first_purchase_at timestamp with time zone, last_purchase_at timestamp with time zone, lifetime_orders integer, recency_days integer, frequency integer, monetary numeric, net_profit numeric, aov numeric, ipi_days numeric, return_rate numeric, discount_ratio numeric, expected_next_purchase date, churn_probability numeric, clv numeric, satisfaction_score integer, monetary_threshold numeric, r_score integer, f_score integer, m_score integer, m_value numeric, segment text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.rfm_window_days, 365)     AS window_days,
         coalesce(s.r_recent_days, 45)        AS r_recent,
         coalesce(s.r_at_risk_days, 90)       AS r_at_risk,
         coalesce(s.r_churned_days, 180)      AS r_churned,
         coalesce(s.f_high, 4)                AS f_high,
         coalesce(s.m_high_percentile, 0.75)  AS m_pct,
         coalesce(s.new_max_orders, 2)        AS new_max,
         coalesce(s.churn_k, 2)               AS k,
         coalesce(s.clv_lifetime_years, 3)    AS life_years,
         coalesce(s.f_score_breaks, '{2,3,5,8}'::integer[]) AS fb,
         coalesce(s.m_basis, 'revenue')       AS m_basis,
         coalesce(s.m_scope, 'lifetime')      AS m_scope,
         s.ship_cost_per_order AS ship_cost, s.payment_fee_pct AS fee_pct, s.cod_fee_per_order AS cod_fee,   -- 0078
         s.return_cost_per_order AS ret_cost
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
dfl AS (
  -- 0097: with inflation_adjust, amounts in today's toman (the store's own price index); otherwise factor 1
  SELECT x.seller_id, x.period, x.to_today
  FROM app.price_index_rows(p_as_of, 36) x
  JOIN public.analytics_settings s ON s.seller_id = x.seller_id AND s.inflation_adjust
),
orders AS (
  SELECT inv.seller_id, inv.customer_id, inv.status, inv.purchased_at,
         inv.total_amount * coalesce(d.to_today, 1) AS total_amount, inv.net_profit * coalesce(d.to_today, 1) AS net_profit,
         inv.discount_amount,
         inv.shipping_cost * coalesce(d.to_today, 1) AS shipping_cost,
         (inv.total_amount - inv.wallet_amount) * coalesce(d.to_today, 1) AS paid, inv.payment_method   -- 0078: cost to serve
  FROM public.v_valid_invoices inv
  CROSS JOIN params
  LEFT JOIN dfl d ON d.seller_id = inv.seller_id
   AND d.period = least(36, (p_as_of - (inv.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30)
  WHERE inv.customer_id IS NOT NULL
    AND inv.status IN ('completed', 'returned')
    AND inv.purchased_at < params.cutoff
),
agg AS (
  SELECT o.seller_id, o.customer_id, c.window_days, params.cutoff,
         count(*) FILTER (WHERE o.status = 'completed')::integer AS lifetime_orders,
         count(*) FILTER (WHERE o.status = 'returned')::integer  AS returned_orders,
         count(*) FILTER (WHERE o.status = 'completed' AND o.discount_amount > 0)::integer AS discounted_orders,
         min(o.purchased_at) FILTER (WHERE o.status = 'completed') AS first_at,
         max(o.purchased_at) FILTER (WHERE o.status = 'completed') AS last_at,
         count(*) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days))::integer AS freq,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS monetary,
         coalesce(sum(o.net_profit) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS net_profit,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'), 0) AS lifetime_revenue,
         coalesce(sum(o.net_profit)   FILTER (WHERE o.status = 'completed'), 0) AS lifetime_profit,
         -- 0078: shipping charged on kept orders; paid online on any order (a gateway fee is not refunded); COD orders kept
         coalesce(sum(o.shipping_cost) FILTER (WHERE o.status = 'completed'), 0) AS ship_charged,
         coalesce(sum(o.paid) FILTER (WHERE o.payment_method = 'online'), 0) AS online_paid,
         count(*) FILTER (WHERE o.status = 'completed' AND o.payment_method = 'cod')::integer AS cod_orders,
         count(*) FILTER (WHERE o.payment_method IS NULL)::integer AS unknown_pm_orders   -- no fee is guessed for these
  FROM orders o
  JOIN cfg c ON c.seller_id = o.seller_id
  CROSS JOIN params
  GROUP BY o.seller_id, o.customer_id, c.window_days, params.cutoff
),
mkt AS (
  -- 0078: messages queued to the customer before the cutoff, at the cost the campaign measurement charges (suppressed: none)
  SELECT l.seller_id, l.customer_id, count(*)::integer AS messages, sum(u.unit_cost) AS cost
  FROM public.campaign_logs l
  JOIN (SELECT c.seller_id, c.id,
               CASE c.channel WHEN 'sms' THEN coalesce(s.cost_per_message_sms, 100) * app.sms_parts(c.message, coalesce(s.sms_footer_chars, 96))
                              WHEN 'email' THEN coalesce(s.cost_per_message_email, 20) ELSE coalesce(s.cost_per_message_push, 0) END AS unit_cost
          FROM public.campaigns c LEFT JOIN public.messaging_settings s ON s.seller_id = c.seller_id) u
    ON u.seller_id = l.seller_id AND u.id = l.campaign_id
  CROSS JOIN params
  WHERE l.status <> 'suppressed' AND l.queued_at < params.cutoff
  GROUP BY l.seller_id, l.customer_id
),
base AS (
  SELECT a.*, coalesce(mk.messages, 0) AS messages, round(coalesce(mk.cost, 0), 0) AS mkt_cost,   -- 0078
         floor(extract(epoch FROM a.cutoff - a.last_at) / 86400)::integer AS recency,
         CASE WHEN a.lifetime_orders >= 2
              THEN round((extract(epoch FROM a.last_at - a.first_at) / 86400 / (a.lifetime_orders - 1))::numeric, 1)
         END AS ipi
  FROM agg a
  LEFT JOIN mkt mk ON mk.seller_id = a.seller_id AND mk.customer_id = a.customer_id
  WHERE a.lifetime_orders > 0
),
seller_stats AS (
  SELECT b.seller_id,
         percentile_cont(0.5) WITHIN GROUP (ORDER BY b.ipi) AS median_ipi,
         percentile_cont(c.m_pct) WITHIN GROUP (ORDER BY b.monetary)
           FILTER (WHERE b.freq > 0) AS m_threshold
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  GROUP BY b.seller_id, c.m_pct
),
metrics AS (
  SELECT b.*, c.r_recent, c.r_at_risk, c.r_churned, c.f_high, c.m_pct, c.new_max, c.k, c.life_years,
         c.fb, c.m_basis, c.m_scope,
         CASE WHEN c.m_scope = 'lifetime'
              THEN CASE WHEN c.m_basis = 'net_profit' THEN b.lifetime_profit ELSE b.lifetime_revenue END
              ELSE CASE WHEN c.m_basis = 'net_profit' THEN b.net_profit ELSE b.monetary END END AS m_val,
         round(ss.m_threshold::numeric, 2) AS m_threshold,
         (b.ipi IS NULL) AS ipi_is_fallback,
         coalesce(b.ipi, round(ss.median_ipi::numeric, 1)) AS ipi_eff,
         CASE WHEN b.freq > 0 THEN round(b.monetary / b.freq, 2) END AS aov_val,
         CASE WHEN b.lifetime_revenue > 0 THEN b.lifetime_profit / b.lifetime_revenue END AS margin,
         co.ship_paid, co.fees, co.ret_costs, co.ship_on, co.fee_on, co.cod_on, co.ret_on,
         -- 0078: contribution = net profit + shipping charged - shipping paid (when entered) - fees - returns - messages
         b.lifetime_profit + CASE WHEN co.ship_on THEN b.ship_charged - co.ship_paid ELSE 0 END - co.fees - co.ret_costs - b.mkt_cost AS contribution,
         round(b.returned_orders::numeric / (b.lifetime_orders + b.returned_orders), 3) AS ret_rate,
         round(b.discounted_orders::numeric / b.lifetime_orders, 3) AS disc_ratio
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  JOIN seller_stats ss ON ss.seller_id = b.seller_id
  -- 0078: cost to serve over the customer's lifetime; a cost the owner has not entered counts as 0 and is reported as such
  CROSS JOIN LATERAL (
    SELECT CASE WHEN c.ship_cost IS NOT NULL THEN c.ship_cost * (b.lifetime_orders + b.returned_orders) END AS ship_paid,
           round(coalesce(c.fee_pct, 0) / 100 * b.online_paid + coalesce(c.cod_fee, 0) * b.cod_orders, 0) AS fees,
           coalesce(c.ret_cost, 0) * b.returned_orders AS ret_costs,
           c.ship_cost IS NOT NULL AS ship_on, c.fee_pct IS NOT NULL AS fee_on, c.cod_fee IS NOT NULL AS cod_on, c.ret_cost IS NOT NULL AS ret_on
  ) co
),
ranked AS (
  -- PDF §5: scores 1..5 per seller. R and M by quantile (percent_rank, so equal
  -- values get equal scores and the lowest value always scores 1); F by
  -- configurable thresholds, because purchase counts tie heavily (most
  -- customers buy once) and a quantile would give one-time buyers F=3.
  SELECT m.*,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.recency DESC)))::integer AS r_sc,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.m_val)))::integer AS m_sc,
         (1 + (m.freq >= m.fb[1])::integer + (m.freq >= m.fb[2])::integer
            + (m.freq >= m.fb[3])::integer + (m.freq >= m.fb[4])::integer) AS f_sc
  FROM metrics m
),
scored AS (
  SELECT r.*,
         min(r.m_val) FILTER (WHERE r.m_sc >= 4) OVER (PARTITION BY r.seller_id) AS m4_min,
         -- 0166: every customer in one of the five groups, on the store's own boundaries (set from its kind of store,
         -- 0093, and re-proposed from its own sales, 0094): first match wins
         CASE
           WHEN r.recency >= r.r_churned THEN 'Churned'
           WHEN r.recency >= r.r_at_risk THEN 'At Risk'
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold THEN 'VIP'
           WHEN r.lifetime_orders <= r.new_max THEN 'New'
           ELSE 'Opportunity'
         END AS seg,
         format('R=%s F=%s M=%s → %s', r.r_sc, r.f_sc, r.m_sc, CASE
           WHEN r.recency >= r.r_churned THEN format('Churned: %s days since the last purchase >= %s (the store''s churned boundary)', r.recency, r.r_churned)
           WHEN r.recency >= r.r_at_risk THEN format('At Risk: %s days since the last purchase >= %s (the store''s at-risk boundary)', r.recency, r.r_at_risk)
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold
             THEN format('VIP: %s purchases in the window >= %s and %s >= %s (the store''s top %s%% by spend)', r.freq, r.f_high, round(r.monetary), round(r.m_threshold), round((1 - r.m_pct) * 100))
           WHEN r.lifetime_orders <= r.new_max THEN format('New: %s purchase(s) <= %s, still active', r.lifetime_orders, r.new_max)
           ELSE format('Opportunity: active, %s purchases in the window and %s spent: not yet frequent and big', r.freq, round(r.monetary)) END) AS seg_reason,
         CASE WHEN r.ipi_eff > 0
              THEN round(greatest(0, least(1, r.recency / (r.k * r.ipi_eff) - 1)), 3)
         END AS churn_p
  FROM ranked r
)
SELECT
  s.seller_id, s.customer_id, cu.code,
  nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
  cu.marketing_consent AND NOT cu.archived_for_marketing,
  s.first_at, s.last_at, s.lifetime_orders, s.recency, s.freq,
  s.monetary, s.net_profit, s.aov_val, s.ipi_eff, s.ret_rate, s.disc_ratio,
  CASE WHEN s.ipi_eff IS NOT NULL THEN (s.last_at AT TIME ZONE app.business_tz())::date + ceil(s.ipi_eff)::integer END,
  s.churn_p,
  -- 0078: CLV on the contribution margin (after the cost to serve), not the gross margin
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.lifetime_revenue > 0
       THEN round(s.aov_val * 365 / s.ipi_eff * (s.contribution / s.lifetime_revenue) * s.life_years, 0) END,
  round(100 * (1 - s.ret_rate))::integer,
  round(s.m4_min, 2),
  s.r_sc, s.f_sc, s.m_sc, s.m_val,
  s.seg,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed; returned only for return_rate)',
    'segment', jsonb_build_object('name', s.seg, 'rule', s.seg_reason),
    'values', jsonb_build_object(
      'recency_days', s.recency, 'frequency', s.freq, 'monetary', s.monetary,
      'lifetime_orders', s.lifetime_orders, 'returned_orders', s.returned_orders,
      'ipi_days', s.ipi_eff, 'ipi_is_seller_median_fallback', s.ipi_is_fallback,
      'avg_margin', round(s.margin, 4),
      'contribution_margin', CASE WHEN s.lifetime_revenue > 0 THEN round(s.contribution / s.lifetime_revenue, 4) END,
      'cost_to_serve', jsonb_build_object(
        'lifetime_revenue', s.lifetime_revenue, 'lifetime_net_profit', s.lifetime_profit,
        'shipping_charged', CASE WHEN s.ship_on THEN s.ship_charged END, 'shipping_paid', s.ship_paid,
        'payment_fees', s.fees, 'orders_without_payment_method', s.unknown_pm_orders, 'return_costs', s.ret_costs, 'marketing_cost', s.mkt_cost, 'messages', s.messages,
        'contribution', round(s.contribution, 0),
        'entered', jsonb_build_object('shipping', s.ship_on, 'payment_fee', s.fee_on, 'cod_fee', s.cod_on, 'return_cost', s.ret_on)),
      'r_score', s.r_sc, 'f_score', s.f_sc, 'm_score', s.m_sc, 'm_value', s.m_val),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'inflation_adjusted', coalesce((SELECT a.inflation_adjust FROM public.analytics_settings a WHERE a.seller_id = s.seller_id), false), 'f_score_breaks', to_jsonb(s.fb), 'm_basis', s.m_basis, 'm_scope', s.m_scope,
      'm_score4_min', round(s.m4_min, 2), 'r_score_method', 'percent_rank of recency per seller (5 = most recent)', 'r_at_risk_days', s.r_at_risk, 'r_churned_days', s.r_churned, 'f_high', s.f_high, 'new_max_orders', s.new_max, 'm_high_threshold', s.m_threshold,
      'm_score_method', 'percent_rank of m_value per seller (1 = lowest)',
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'segments (0166): churned / at risk past the store''s day boundaries, VIP = frequent and top spend, new = first purchases, else opportunity; every customer is in one',
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model',
      'CLV uses the contribution margin: net profit after shipping, payment fees, returns and messages (costs the owner has not entered count as 0)'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$function$;
