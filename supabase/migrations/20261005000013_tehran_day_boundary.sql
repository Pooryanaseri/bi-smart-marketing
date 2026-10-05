-- =============================================================================
-- 20261005000013_tehran_day_boundary
-- Review F5: analysis days ended at 00:00 UTC (= 03:30 Tehran), so purchases
-- between 00:00 and 03:30 Tehran on the as_of day counted as "before as_of",
-- shifting recency, windows and expected next purchase by 3.5 hours.
--
-- An analysis day now follows the business calendar (Asia/Tehran; Iran has
-- no DST since 2022): p_as_of covers data strictly before 00:00 Tehran of
-- that date. Affected: inventory_intelligence, customer_rfm (incl. the
-- expected next purchase date), market_basket_rules, app.measure_campaign_at.
-- Existing nightly snapshots were computed with the old boundary: rebuild
-- them with `npm run job:analytics -- --force`.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION app.business_tz() RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT 'Asia/Tehran'::text $$;

-- Start of a business day as an absolute instant.
CREATE FUNCTION app.day_start(p_day date) RETURNS timestamptz
LANGUAGE sql STABLE
SET search_path = ''
AS $$ SELECT p_day::timestamp AT TIME ZONE app.business_tz() $$;

REVOKE ALL ON FUNCTION app.business_tz(), app.day_start(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.business_tz(), app.day_start(date) TO authenticated, app_definer, app_worker;

CREATE OR REPLACE FUNCTION public.inventory_intelligence(p_as_of date DEFAULT current_date)
RETURNS TABLE (
  seller_id          uuid,
  product_id         uuid,
  sku                text,
  product_name       text,
  category_id        uuid,
  on_hand            integer,
  units_sold_window  integer,
  window_days        integer,
  velocity           numeric,
  days_of_cover      numeric,
  last_sale_at       timestamptz,
  days_no_sale       integer,
  days_in_stock      integer,
  dead_ratio         numeric,
  trend              text,
  velocity_threshold numeric,
  is_dead_stock      boolean,
  needs_restock      boolean,
  is_low_velocity    boolean,
  primary_signal     text,
  evidence           jsonb
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
prod AS (
  SELECT p.seller_id, p.id, p.sku, p.name, p.category_id,
         coalesce(s.velocity_window_days, 30)     AS w,
         coalesce(s.dead_stock_days, 60)          AS dead_days,
         coalesce(s.restock_cover_days, 14)       AS restock_days,
         coalesce(s.low_velocity_percentile, 0.2) AS q
  FROM public.products p
  LEFT JOIN public.analytics_settings s ON s.seller_id = p.seller_id
  WHERE p.is_active
),
sales AS (
  SELECT it.seller_id, it.product_id, inv.purchased_at, it.quantity
  FROM public.v_valid_invoices inv
  JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  CROSS JOIN params
  WHERE inv.status = 'completed'
    AND inv.purchased_at < params.cutoff
),
stock AS (
  SELECT e.seller_id, e.product_id,
         sum(e.quantity)::integer                         AS on_hand,
         min(e.occurred_at) FILTER (WHERE e.quantity > 0) AS first_in
  FROM public.inventory_events e
  CROSS JOIN params
  WHERE e.occurred_at < params.cutoff
  GROUP BY e.seller_id, e.product_id
),
metrics AS (
  SELECT pr.seller_id, pr.id AS product_id, pr.sku, pr.name, pr.category_id,
         pr.w, pr.dead_days, pr.restock_days, pr.q, params.cutoff,
         coalesce(st.on_hand, 0) AS on_hand,
         st.first_in,
         coalesce(sum(sa.quantity) FILTER (
           WHERE sa.purchased_at >= params.cutoff - make_interval(days => pr.w)), 0)::integer AS units_window,
         coalesce(sum(sa.quantity) FILTER (
           WHERE sa.purchased_at >= params.cutoff - make_interval(secs => pr.w * 43200)), 0)::integer AS units_recent_half,
         coalesce(sum(sa.quantity) FILTER (
           WHERE sa.purchased_at >= params.cutoff - make_interval(days => pr.w)
             AND sa.purchased_at <  params.cutoff - make_interval(secs => pr.w * 43200)), 0)::integer AS units_earlier_half,
         max(sa.purchased_at) AS last_sale_at
  FROM prod pr
  CROSS JOIN params
  LEFT JOIN stock st ON st.seller_id = pr.seller_id AND st.product_id = pr.id
  LEFT JOIN sales sa ON sa.seller_id = pr.seller_id AND sa.product_id = pr.id
  GROUP BY pr.seller_id, pr.id, pr.sku, pr.name, pr.category_id,
           pr.w, pr.dead_days, pr.restock_days, pr.q, params.cutoff, st.on_hand, st.first_in
),
derived AS (
  SELECT m.*,
         round(m.units_window::numeric / m.w, 4) AS vel,
         floor(extract(epoch FROM m.cutoff - coalesce(m.last_sale_at, m.first_in)) / 86400)::integer AS no_sale_days,
         floor(extract(epoch FROM m.cutoff - m.first_in) / 86400)::integer AS in_stock_days,
         CASE
           WHEN m.units_recent_half > m.units_earlier_half * 1.1 THEN 'up'
           WHEN m.units_recent_half < m.units_earlier_half * 0.9 THEN 'down'
           ELSE 'flat'
         END AS trend_dir
  FROM metrics m
),
flagged AS (
  SELECT d.*,
         (d.on_hand > 0 AND d.no_sale_days >= d.dead_days) AS dead,
         CASE WHEN d.vel > 0 THEN round(d.on_hand / d.vel, 1) END AS doc
  FROM derived d
),
pct AS (
  SELECT f.seller_id, f.q,
         percentile_cont(f.q) WITHIN GROUP (ORDER BY f.vel) AS p_q
  FROM flagged f
  WHERE f.on_hand > 0 AND NOT f.dead
  GROUP BY f.seller_id, f.q
),
final AS (
  SELECT f.*,
         round(pct.p_q::numeric, 4) AS p_q,
         (f.vel > 0 AND (f.on_hand <= 0 OR f.doc <= f.restock_days)
          AND f.trend_dir IN ('up', 'flat')) AS restock,
         (f.on_hand > 0 AND NOT f.dead AND pct.p_q IS NOT NULL AND f.vel < pct.p_q) AS low_vel
  FROM flagged f
  LEFT JOIN pct ON pct.seller_id = f.seller_id
)
SELECT
  x.seller_id, x.product_id, x.sku, x.name, x.category_id,
  x.on_hand, x.units_window, x.w, x.vel, x.doc, x.last_sale_at,
  x.no_sale_days, x.in_stock_days,
  CASE WHEN x.in_stock_days > 0 THEN round(x.no_sale_days::numeric / x.in_stock_days, 3) END,
  x.trend_dir, x.p_q,
  x.dead, x.restock, x.low_vel,
  CASE WHEN x.restock THEN 'restock'
       WHEN x.dead THEN 'dead_stock'
       WHEN x.low_vel THEN 'low_velocity'
       ELSE 'healthy' END,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed)',
    'window', jsonb_build_object('days', x.w, 'from', x.cutoff - make_interval(days => x.w), 'to', x.cutoff),
    'values', jsonb_build_object(
      'on_hand', x.on_hand, 'units_sold_window', x.units_window, 'velocity_per_day', x.vel,
      'days_of_cover', x.doc, 'days_no_sale', x.no_sale_days, 'days_in_stock', x.in_stock_days,
      'units_recent_half', x.units_recent_half, 'units_earlier_half', x.units_earlier_half,
      'trend', x.trend_dir, 'last_sale_at', x.last_sale_at),
    'thresholds', jsonb_build_object(
      'dead_stock_days', x.dead_days, 'restock_cover_days', x.restock_days,
      'low_velocity_percentile', x.q, 'low_velocity_cutoff', x.p_q),
    'rules', jsonb_build_array(
      jsonb_build_object('rule', 'stock_dead', 'fired', x.dead,
        'condition', 'on_hand > 0 AND days_no_sale >= dead_stock_days'),
      jsonb_build_object('rule', 'restock_alert', 'fired', x.restock,
        'condition', 'velocity > 0 AND (on_hand <= 0 OR days_of_cover <= restock_cover_days) AND trend IN (up, flat)'),
      jsonb_build_object('rule', 'velocity_low', 'fired', x.low_vel,
        'condition', 'on_hand > 0 AND NOT stock_dead AND velocity < P_q(velocity)')))
FROM final x
ORDER BY x.seller_id, x.sku
$$;

CREATE OR REPLACE FUNCTION public.customer_rfm(p_as_of date DEFAULT current_date)
RETURNS TABLE (
  seller_id              uuid,
  customer_id            uuid,
  customer_code          text,
  full_name              text,
  marketing_consent      boolean,
  first_purchase_at      timestamptz,
  last_purchase_at       timestamptz,
  lifetime_orders        integer,
  recency_days           integer,
  frequency              integer,
  monetary               numeric,
  net_profit             numeric,
  aov                    numeric,
  ipi_days               numeric,
  return_rate            numeric,
  discount_ratio         numeric,
  expected_next_purchase date,
  churn_probability      numeric,
  clv                    numeric,
  satisfaction_score     integer,
  monetary_threshold     numeric,
  segment                text,
  evidence               jsonb
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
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
         coalesce(s.clv_lifetime_years, 3)    AS life_years
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
orders AS (
  SELECT inv.seller_id, inv.customer_id, inv.status, inv.purchased_at,
         inv.total_amount, inv.net_profit, inv.discount_amount
  FROM public.v_valid_invoices inv
  CROSS JOIN params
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
         coalesce(sum(o.net_profit)   FILTER (WHERE o.status = 'completed'), 0) AS lifetime_profit
  FROM orders o
  JOIN cfg c ON c.seller_id = o.seller_id
  CROSS JOIN params
  GROUP BY o.seller_id, o.customer_id, c.window_days, params.cutoff
),
base AS (
  SELECT a.*,
         floor(extract(epoch FROM a.cutoff - a.last_at) / 86400)::integer AS recency,
         CASE WHEN a.lifetime_orders >= 2
              THEN round((extract(epoch FROM a.last_at - a.first_at) / 86400 / (a.lifetime_orders - 1))::numeric, 1)
         END AS ipi
  FROM agg a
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
         round(ss.m_threshold::numeric, 2) AS m_threshold,
         (b.ipi IS NULL) AS ipi_is_fallback,
         coalesce(b.ipi, round(ss.median_ipi::numeric, 1)) AS ipi_eff,
         CASE WHEN b.freq > 0 THEN round(b.monetary / b.freq, 2) END AS aov_val,
         CASE WHEN b.lifetime_revenue > 0 THEN b.lifetime_profit / b.lifetime_revenue END AS margin,
         round(b.returned_orders::numeric / (b.lifetime_orders + b.returned_orders), 3) AS ret_rate,
         round(b.discounted_orders::numeric / b.lifetime_orders, 3) AS disc_ratio
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  JOIN seller_stats ss ON ss.seller_id = b.seller_id
),
scored AS (
  SELECT m.*,
         CASE
           WHEN m.recency > m.r_churned THEN 'Churned'
           WHEN m.recency > m.r_at_risk THEN 'At Risk'
           WHEN m.lifetime_orders <= m.new_max THEN 'New'
           WHEN m.recency <= m.r_recent AND m.freq >= m.f_high
                AND m.m_threshold IS NOT NULL AND m.monetary >= m.m_threshold THEN 'VIP'
           ELSE 'Opportunity'
         END AS seg,
         CASE
           WHEN m.recency > m.r_churned THEN format('recency_days %s > r_churned_days %s', m.recency, m.r_churned)
           WHEN m.recency > m.r_at_risk THEN format('recency_days %s > r_at_risk_days %s', m.recency, m.r_at_risk)
           WHEN m.lifetime_orders <= m.new_max THEN format('lifetime_orders %s <= new_max_orders %s', m.lifetime_orders, m.new_max)
           WHEN m.recency <= m.r_recent AND m.freq >= m.f_high
                AND m.m_threshold IS NOT NULL AND m.monetary >= m.m_threshold
             THEN format('recency_days %s <= %s AND frequency %s >= %s AND monetary %s >= P%s %s',
                         m.recency, m.r_recent, m.freq, m.f_high, m.monetary, round(m.m_pct * 100), m.m_threshold)
           ELSE 'no earlier rule matched (active, not VIP)'
         END AS seg_reason,
         CASE WHEN m.ipi_eff > 0
              THEN round(greatest(0, least(1, m.recency / (m.k * m.ipi_eff) - 1)), 3)
         END AS churn_p
  FROM metrics m
)
SELECT
  s.seller_id, s.customer_id, cu.code,
  nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
  cu.marketing_consent AND NOT cu.archived_for_marketing,
  s.first_at, s.last_at, s.lifetime_orders, s.recency, s.freq,
  s.monetary, s.net_profit, s.aov_val, s.ipi_eff, s.ret_rate, s.disc_ratio,
  CASE WHEN s.ipi_eff IS NOT NULL THEN (s.last_at AT TIME ZONE app.business_tz())::date + ceil(s.ipi_eff)::integer END,
  s.churn_p,
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.margin IS NOT NULL
       THEN round(s.aov_val * 365 / s.ipi_eff * s.margin * s.life_years, 0) END,
  round(100 * (1 - s.ret_rate))::integer,
  s.m_threshold,
  s.seg,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed; returned only for return_rate)',
    'segment', jsonb_build_object('name', s.seg, 'rule', s.seg_reason),
    'values', jsonb_build_object(
      'recency_days', s.recency, 'frequency', s.freq, 'monetary', s.monetary,
      'lifetime_orders', s.lifetime_orders, 'returned_orders', s.returned_orders,
      'ipi_days', s.ipi_eff, 'ipi_is_seller_median_fallback', s.ipi_is_fallback,
      'avg_margin', round(s.margin, 4)),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'r_recent_days', s.r_recent, 'r_at_risk_days', s.r_at_risk,
      'r_churned_days', s.r_churned, 'f_high', s.f_high, 'm_high_percentile', s.m_pct,
      'monetary_threshold', s.m_threshold, 'new_max_orders', s.new_max,
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$$;

CREATE OR REPLACE FUNCTION public.market_basket_rules(p_as_of date DEFAULT current_date)
RETURNS TABLE (
  seller_id             uuid,
  antecedent_product_id uuid,
  antecedent_sku        text,
  antecedent_name       text,
  consequent_product_id uuid,
  consequent_sku        text,
  consequent_name       text,
  transactions          integer,
  antecedent_count      integer,
  consequent_count      integer,
  pair_count            integer,
  support               numeric,
  confidence            numeric,
  lift                  numeric,
  consequent_unit_profit numeric,
  consequent_in_stock   boolean,
  is_active             boolean,
  score                 numeric,
  evidence              jsonb
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.mb_window_days, 180)    AS w,
         coalesce(s.mb_min_pair_count, 5)   AS n_min,
         coalesce(s.mb_w_profit, 0.4)       AS w_profit,
         coalesce(s.mb_w_confidence, 0.4)   AS w_conf,
         coalesce(s.mb_w_stock, 0.2)        AS w_stock
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
lines AS (
  SELECT it.seller_id, it.invoice_id, it.product_id, it.quantity, it.net_profit
  FROM public.v_valid_invoices inv
  JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  JOIN cfg c ON c.seller_id = inv.seller_id
  CROSS JOIN params
  WHERE inv.status = 'completed'
    AND inv.purchased_at <  params.cutoff
    AND inv.purchased_at >= params.cutoff - make_interval(days => c.w)
),
tx AS (
  SELECT DISTINCT l.seller_id, l.invoice_id, l.product_id FROM lines l
),
n_tx AS (
  SELECT t.seller_id, count(DISTINCT t.invoice_id)::integer AS n FROM tx t GROUP BY t.seller_id
),
item_n AS (
  SELECT t.seller_id, t.product_id, count(*)::integer AS n FROM tx t GROUP BY t.seller_id, t.product_id
),
pairs AS (
  SELECT a.seller_id, a.product_id AS ant, b.product_id AS con, count(*)::integer AS n_ab
  FROM tx a
  JOIN tx b ON b.seller_id = a.seller_id AND b.invoice_id = a.invoice_id AND b.product_id <> a.product_id
  GROUP BY a.seller_id, a.product_id, b.product_id
),
unit_profit AS (
  SELECT l.seller_id, l.product_id, sum(l.net_profit) / nullif(sum(l.quantity), 0) AS up
  FROM lines l GROUP BY l.seller_id, l.product_id
),
stock AS (
  SELECT e.seller_id, e.product_id, sum(e.quantity) AS on_hand
  FROM public.inventory_events e CROSS JOIN params
  WHERE e.occurred_at < params.cutoff
  GROUP BY e.seller_id, e.product_id
),
metrics AS (
  SELECT p.seller_id, p.ant, p.con, p.n_ab,
         nt.n AS n_t, ia.n AS n_a, ib.n AS n_b,
         c.w, c.n_min, c.w_profit, c.w_conf, c.w_stock,
         p.n_ab::numeric / nt.n                                 AS sup,
         p.n_ab::numeric / ia.n                                 AS conf,
         (p.n_ab::numeric / ia.n) / (ib.n::numeric / nt.n)      AS lft,
         round(coalesce(up.up, 0), 0)                           AS unit_profit,
         coalesce(st.on_hand, 0) > 0                            AS in_stock
  FROM pairs p
  JOIN n_tx nt   ON nt.seller_id = p.seller_id
  JOIN item_n ia ON ia.seller_id = p.seller_id AND ia.product_id = p.ant
  JOIN item_n ib ON ib.seller_id = p.seller_id AND ib.product_id = p.con
  JOIN cfg c     ON c.seller_id = p.seller_id
  LEFT JOIN unit_profit up ON up.seller_id = p.seller_id AND up.product_id = p.con
  LEFT JOIN stock st       ON st.seller_id = p.seller_id AND st.product_id = p.con
),
ranked AS (
  SELECT m.*,
         (m.n_ab >= m.n_min AND m.lft > 1) AS active,
         max(greatest(m.unit_profit, 0)) OVER (PARTITION BY m.seller_id) AS max_profit
  FROM metrics m
)
SELECT
  r.seller_id, r.ant, pa.sku, pa.name, r.con, pb.sku, pb.name,
  r.n_t, r.n_a, r.n_b, r.n_ab,
  round(r.sup, 6), round(r.conf, 6), round(r.lft, 4),
  r.unit_profit, r.in_stock, r.active,
  round(
    r.w_profit * CASE WHEN r.max_profit > 0 THEN greatest(r.unit_profit, 0) / r.max_profit ELSE 0 END
    + r.w_conf * r.conf
    + r.w_stock * CASE WHEN r.in_stock THEN 1 ELSE 0 END, 4),
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed)',
    'window_days', r.w,
    'counts', jsonb_build_object('transactions', r.n_t, 'antecedent', r.n_a, 'consequent', r.n_b, 'pair', r.n_ab),
    'formulas', jsonb_build_object(
      'support', format('%s / %s', r.n_ab, r.n_t),
      'confidence', format('%s / %s', r.n_ab, r.n_a),
      'lift', format('(%s / %s) / (%s / %s)', r.n_ab, r.n_a, r.n_b, r.n_t)),
    'activation', jsonb_build_object(
      'min_pair_count', r.n_min, 'pair_count_ok', r.n_ab >= r.n_min, 'lift_above_1', r.lft > 1),
    'score_weights', jsonb_build_object('profit', r.w_profit, 'confidence', r.w_conf, 'in_stock', r.w_stock),
    'consequent_unit_net_profit', r.unit_profit,
    'consequent_in_stock', r.in_stock)
FROM ranked r
JOIN public.products pa ON pa.seller_id = r.seller_id AND pa.id = r.ant
JOIN public.products pb ON pb.seller_id = r.seller_id AND pb.id = r.con
ORDER BY r.seller_id, r.active DESC, 18 DESC, pa.sku, pb.sku
$$;

CREATE OR REPLACE FUNCTION app.measure_campaign_at(p_campaign_id uuid, p_as_of date DEFAULT current_date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := app.day_start(p_as_of);
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.inventory_intelligence(p_as_of date DEFAULT current_date)
RETURNS TABLE (
  seller_id          uuid,
  product_id         uuid,
  sku                text,
  product_name       text,
  category_id        uuid,
  on_hand            integer,
  units_sold_window  integer,
  window_days        integer,
  velocity           numeric,
  days_of_cover      numeric,
  last_sale_at       timestamptz,
  days_no_sale       integer,
  days_in_stock      integer,
  dead_ratio         numeric,
  trend              text,
  velocity_threshold numeric,
  is_dead_stock      boolean,
  needs_restock      boolean,
  is_low_velocity    boolean,
  primary_signal     text,
  evidence           jsonb
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
WITH params AS (
  SELECT (p_as_of::timestamp AT TIME ZONE 'UTC') AS cutoff
),
prod AS (
  SELECT p.seller_id, p.id, p.sku, p.name, p.category_id,
         coalesce(s.velocity_window_days, 30)     AS w,
         coalesce(s.dead_stock_days, 60)          AS dead_days,
         coalesce(s.restock_cover_days, 14)       AS restock_days,
         coalesce(s.low_velocity_percentile, 0.2) AS q
  FROM public.products p
  LEFT JOIN public.analytics_settings s ON s.seller_id = p.seller_id
  WHERE p.is_active
),
sales AS (
  SELECT it.seller_id, it.product_id, inv.purchased_at, it.quantity
  FROM public.v_valid_invoices inv
  JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  CROSS JOIN params
  WHERE inv.status = 'completed'
    AND inv.purchased_at < params.cutoff
),
stock AS (
  SELECT e.seller_id, e.product_id,
         sum(e.quantity)::integer                         AS on_hand,
         min(e.occurred_at) FILTER (WHERE e.quantity > 0) AS first_in
  FROM public.inventory_events e
  CROSS JOIN params
  WHERE e.occurred_at < params.cutoff
  GROUP BY e.seller_id, e.product_id
),
metrics AS (
  SELECT pr.seller_id, pr.id AS product_id, pr.sku, pr.name, pr.category_id,
         pr.w, pr.dead_days, pr.restock_days, pr.q, params.cutoff,
         coalesce(st.on_hand, 0) AS on_hand,
         st.first_in,
         coalesce(sum(sa.quantity) FILTER (
           WHERE sa.purchased_at >= params.cutoff - make_interval(days => pr.w)), 0)::integer AS units_window,
         coalesce(sum(sa.quantity) FILTER (
           WHERE sa.purchased_at >= params.cutoff - make_interval(secs => pr.w * 43200)), 0)::integer AS units_recent_half,
         coalesce(sum(sa.quantity) FILTER (
           WHERE sa.purchased_at >= params.cutoff - make_interval(days => pr.w)
             AND sa.purchased_at <  params.cutoff - make_interval(secs => pr.w * 43200)), 0)::integer AS units_earlier_half,
         max(sa.purchased_at) AS last_sale_at
  FROM prod pr
  CROSS JOIN params
  LEFT JOIN stock st ON st.seller_id = pr.seller_id AND st.product_id = pr.id
  LEFT JOIN sales sa ON sa.seller_id = pr.seller_id AND sa.product_id = pr.id
  GROUP BY pr.seller_id, pr.id, pr.sku, pr.name, pr.category_id,
           pr.w, pr.dead_days, pr.restock_days, pr.q, params.cutoff, st.on_hand, st.first_in
),
derived AS (
  SELECT m.*,
         round(m.units_window::numeric / m.w, 4) AS vel,
         floor(extract(epoch FROM m.cutoff - coalesce(m.last_sale_at, m.first_in)) / 86400)::integer AS no_sale_days,
         floor(extract(epoch FROM m.cutoff - m.first_in) / 86400)::integer AS in_stock_days,
         CASE
           WHEN m.units_recent_half > m.units_earlier_half * 1.1 THEN 'up'
           WHEN m.units_recent_half < m.units_earlier_half * 0.9 THEN 'down'
           ELSE 'flat'
         END AS trend_dir
  FROM metrics m
),
flagged AS (
  SELECT d.*,
         (d.on_hand > 0 AND d.no_sale_days >= d.dead_days) AS dead,
         CASE WHEN d.vel > 0 THEN round(d.on_hand / d.vel, 1) END AS doc
  FROM derived d
),
pct AS (
  SELECT f.seller_id, f.q,
         percentile_cont(f.q) WITHIN GROUP (ORDER BY f.vel) AS p_q
  FROM flagged f
  WHERE f.on_hand > 0 AND NOT f.dead
  GROUP BY f.seller_id, f.q
),
final AS (
  SELECT f.*,
         round(pct.p_q::numeric, 4) AS p_q,
         (f.vel > 0 AND (f.on_hand <= 0 OR f.doc <= f.restock_days)
          AND f.trend_dir IN ('up', 'flat')) AS restock,
         (f.on_hand > 0 AND NOT f.dead AND pct.p_q IS NOT NULL AND f.vel < pct.p_q) AS low_vel
  FROM flagged f
  LEFT JOIN pct ON pct.seller_id = f.seller_id
)
SELECT
  x.seller_id, x.product_id, x.sku, x.name, x.category_id,
  x.on_hand, x.units_window, x.w, x.vel, x.doc, x.last_sale_at,
  x.no_sale_days, x.in_stock_days,
  CASE WHEN x.in_stock_days > 0 THEN round(x.no_sale_days::numeric / x.in_stock_days, 3) END,
  x.trend_dir, x.p_q,
  x.dead, x.restock, x.low_vel,
  CASE WHEN x.restock THEN 'restock'
       WHEN x.dead THEN 'dead_stock'
       WHEN x.low_vel THEN 'low_velocity'
       ELSE 'healthy' END,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed)',
    'window', jsonb_build_object('days', x.w, 'from', x.cutoff - make_interval(days => x.w), 'to', x.cutoff),
    'values', jsonb_build_object(
      'on_hand', x.on_hand, 'units_sold_window', x.units_window, 'velocity_per_day', x.vel,
      'days_of_cover', x.doc, 'days_no_sale', x.no_sale_days, 'days_in_stock', x.in_stock_days,
      'units_recent_half', x.units_recent_half, 'units_earlier_half', x.units_earlier_half,
      'trend', x.trend_dir, 'last_sale_at', x.last_sale_at),
    'thresholds', jsonb_build_object(
      'dead_stock_days', x.dead_days, 'restock_cover_days', x.restock_days,
      'low_velocity_percentile', x.q, 'low_velocity_cutoff', x.p_q),
    'rules', jsonb_build_array(
      jsonb_build_object('rule', 'stock_dead', 'fired', x.dead,
        'condition', 'on_hand > 0 AND days_no_sale >= dead_stock_days'),
      jsonb_build_object('rule', 'restock_alert', 'fired', x.restock,
        'condition', 'velocity > 0 AND (on_hand <= 0 OR days_of_cover <= restock_cover_days) AND trend IN (up, flat)'),
      jsonb_build_object('rule', 'velocity_low', 'fired', x.low_vel,
        'condition', 'on_hand > 0 AND NOT stock_dead AND velocity < P_q(velocity)')))
FROM final x
ORDER BY x.seller_id, x.sku
$$;

CREATE OR REPLACE FUNCTION public.customer_rfm(p_as_of date DEFAULT current_date)
RETURNS TABLE (
  seller_id              uuid,
  customer_id            uuid,
  customer_code          text,
  full_name              text,
  marketing_consent      boolean,
  first_purchase_at      timestamptz,
  last_purchase_at       timestamptz,
  lifetime_orders        integer,
  recency_days           integer,
  frequency              integer,
  monetary               numeric,
  net_profit             numeric,
  aov                    numeric,
  ipi_days               numeric,
  return_rate            numeric,
  discount_ratio         numeric,
  expected_next_purchase date,
  churn_probability      numeric,
  clv                    numeric,
  satisfaction_score     integer,
  monetary_threshold     numeric,
  segment                text,
  evidence               jsonb
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
WITH params AS (
  SELECT (p_as_of::timestamp AT TIME ZONE 'UTC') AS cutoff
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
         coalesce(s.clv_lifetime_years, 3)    AS life_years
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
orders AS (
  SELECT inv.seller_id, inv.customer_id, inv.status, inv.purchased_at,
         inv.total_amount, inv.net_profit, inv.discount_amount
  FROM public.v_valid_invoices inv
  CROSS JOIN params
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
         coalesce(sum(o.net_profit)   FILTER (WHERE o.status = 'completed'), 0) AS lifetime_profit
  FROM orders o
  JOIN cfg c ON c.seller_id = o.seller_id
  CROSS JOIN params
  GROUP BY o.seller_id, o.customer_id, c.window_days, params.cutoff
),
base AS (
  SELECT a.*,
         floor(extract(epoch FROM a.cutoff - a.last_at) / 86400)::integer AS recency,
         CASE WHEN a.lifetime_orders >= 2
              THEN round((extract(epoch FROM a.last_at - a.first_at) / 86400 / (a.lifetime_orders - 1))::numeric, 1)
         END AS ipi
  FROM agg a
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
         round(ss.m_threshold::numeric, 2) AS m_threshold,
         (b.ipi IS NULL) AS ipi_is_fallback,
         coalesce(b.ipi, round(ss.median_ipi::numeric, 1)) AS ipi_eff,
         CASE WHEN b.freq > 0 THEN round(b.monetary / b.freq, 2) END AS aov_val,
         CASE WHEN b.lifetime_revenue > 0 THEN b.lifetime_profit / b.lifetime_revenue END AS margin,
         round(b.returned_orders::numeric / (b.lifetime_orders + b.returned_orders), 3) AS ret_rate,
         round(b.discounted_orders::numeric / b.lifetime_orders, 3) AS disc_ratio
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  JOIN seller_stats ss ON ss.seller_id = b.seller_id
),
scored AS (
  SELECT m.*,
         CASE
           WHEN m.recency > m.r_churned THEN 'Churned'
           WHEN m.recency > m.r_at_risk THEN 'At Risk'
           WHEN m.lifetime_orders <= m.new_max THEN 'New'
           WHEN m.recency <= m.r_recent AND m.freq >= m.f_high
                AND m.m_threshold IS NOT NULL AND m.monetary >= m.m_threshold THEN 'VIP'
           ELSE 'Opportunity'
         END AS seg,
         CASE
           WHEN m.recency > m.r_churned THEN format('recency_days %s > r_churned_days %s', m.recency, m.r_churned)
           WHEN m.recency > m.r_at_risk THEN format('recency_days %s > r_at_risk_days %s', m.recency, m.r_at_risk)
           WHEN m.lifetime_orders <= m.new_max THEN format('lifetime_orders %s <= new_max_orders %s', m.lifetime_orders, m.new_max)
           WHEN m.recency <= m.r_recent AND m.freq >= m.f_high
                AND m.m_threshold IS NOT NULL AND m.monetary >= m.m_threshold
             THEN format('recency_days %s <= %s AND frequency %s >= %s AND monetary %s >= P%s %s',
                         m.recency, m.r_recent, m.freq, m.f_high, m.monetary, round(m.m_pct * 100), m.m_threshold)
           ELSE 'no earlier rule matched (active, not VIP)'
         END AS seg_reason,
         CASE WHEN m.ipi_eff > 0
              THEN round(greatest(0, least(1, m.recency / (m.k * m.ipi_eff) - 1)), 3)
         END AS churn_p
  FROM metrics m
)
SELECT
  s.seller_id, s.customer_id, cu.code,
  nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
  cu.marketing_consent AND NOT cu.archived_for_marketing,
  s.first_at, s.last_at, s.lifetime_orders, s.recency, s.freq,
  s.monetary, s.net_profit, s.aov_val, s.ipi_eff, s.ret_rate, s.disc_ratio,
  CASE WHEN s.ipi_eff IS NOT NULL THEN (s.last_at AT TIME ZONE 'UTC')::date + ceil(s.ipi_eff)::integer END,
  s.churn_p,
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.margin IS NOT NULL
       THEN round(s.aov_val * 365 / s.ipi_eff * s.margin * s.life_years, 0) END,
  round(100 * (1 - s.ret_rate))::integer,
  s.m_threshold,
  s.seg,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed; returned only for return_rate)',
    'segment', jsonb_build_object('name', s.seg, 'rule', s.seg_reason),
    'values', jsonb_build_object(
      'recency_days', s.recency, 'frequency', s.freq, 'monetary', s.monetary,
      'lifetime_orders', s.lifetime_orders, 'returned_orders', s.returned_orders,
      'ipi_days', s.ipi_eff, 'ipi_is_seller_median_fallback', s.ipi_is_fallback,
      'avg_margin', round(s.margin, 4)),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'r_recent_days', s.r_recent, 'r_at_risk_days', s.r_at_risk,
      'r_churned_days', s.r_churned, 'f_high', s.f_high, 'm_high_percentile', s.m_pct,
      'monetary_threshold', s.m_threshold, 'new_max_orders', s.new_max,
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$$;

CREATE OR REPLACE FUNCTION public.market_basket_rules(p_as_of date DEFAULT current_date)
RETURNS TABLE (
  seller_id             uuid,
  antecedent_product_id uuid,
  antecedent_sku        text,
  antecedent_name       text,
  consequent_product_id uuid,
  consequent_sku        text,
  consequent_name       text,
  transactions          integer,
  antecedent_count      integer,
  consequent_count      integer,
  pair_count            integer,
  support               numeric,
  confidence            numeric,
  lift                  numeric,
  consequent_unit_profit numeric,
  consequent_in_stock   boolean,
  is_active             boolean,
  score                 numeric,
  evidence              jsonb
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
WITH params AS (
  SELECT (p_as_of::timestamp AT TIME ZONE 'UTC') AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.mb_window_days, 180)    AS w,
         coalesce(s.mb_min_pair_count, 5)   AS n_min,
         coalesce(s.mb_w_profit, 0.4)       AS w_profit,
         coalesce(s.mb_w_confidence, 0.4)   AS w_conf,
         coalesce(s.mb_w_stock, 0.2)        AS w_stock
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
lines AS (
  SELECT it.seller_id, it.invoice_id, it.product_id, it.quantity, it.net_profit
  FROM public.v_valid_invoices inv
  JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
  JOIN cfg c ON c.seller_id = inv.seller_id
  CROSS JOIN params
  WHERE inv.status = 'completed'
    AND inv.purchased_at <  params.cutoff
    AND inv.purchased_at >= params.cutoff - make_interval(days => c.w)
),
tx AS (
  SELECT DISTINCT l.seller_id, l.invoice_id, l.product_id FROM lines l
),
n_tx AS (
  SELECT t.seller_id, count(DISTINCT t.invoice_id)::integer AS n FROM tx t GROUP BY t.seller_id
),
item_n AS (
  SELECT t.seller_id, t.product_id, count(*)::integer AS n FROM tx t GROUP BY t.seller_id, t.product_id
),
pairs AS (
  SELECT a.seller_id, a.product_id AS ant, b.product_id AS con, count(*)::integer AS n_ab
  FROM tx a
  JOIN tx b ON b.seller_id = a.seller_id AND b.invoice_id = a.invoice_id AND b.product_id <> a.product_id
  GROUP BY a.seller_id, a.product_id, b.product_id
),
unit_profit AS (
  SELECT l.seller_id, l.product_id, sum(l.net_profit) / nullif(sum(l.quantity), 0) AS up
  FROM lines l GROUP BY l.seller_id, l.product_id
),
stock AS (
  SELECT e.seller_id, e.product_id, sum(e.quantity) AS on_hand
  FROM public.inventory_events e CROSS JOIN params
  WHERE e.occurred_at < params.cutoff
  GROUP BY e.seller_id, e.product_id
),
metrics AS (
  SELECT p.seller_id, p.ant, p.con, p.n_ab,
         nt.n AS n_t, ia.n AS n_a, ib.n AS n_b,
         c.w, c.n_min, c.w_profit, c.w_conf, c.w_stock,
         p.n_ab::numeric / nt.n                                 AS sup,
         p.n_ab::numeric / ia.n                                 AS conf,
         (p.n_ab::numeric / ia.n) / (ib.n::numeric / nt.n)      AS lft,
         round(coalesce(up.up, 0), 0)                           AS unit_profit,
         coalesce(st.on_hand, 0) > 0                            AS in_stock
  FROM pairs p
  JOIN n_tx nt   ON nt.seller_id = p.seller_id
  JOIN item_n ia ON ia.seller_id = p.seller_id AND ia.product_id = p.ant
  JOIN item_n ib ON ib.seller_id = p.seller_id AND ib.product_id = p.con
  JOIN cfg c     ON c.seller_id = p.seller_id
  LEFT JOIN unit_profit up ON up.seller_id = p.seller_id AND up.product_id = p.con
  LEFT JOIN stock st       ON st.seller_id = p.seller_id AND st.product_id = p.con
),
ranked AS (
  SELECT m.*,
         (m.n_ab >= m.n_min AND m.lft > 1) AS active,
         max(greatest(m.unit_profit, 0)) OVER (PARTITION BY m.seller_id) AS max_profit
  FROM metrics m
)
SELECT
  r.seller_id, r.ant, pa.sku, pa.name, r.con, pb.sku, pb.name,
  r.n_t, r.n_a, r.n_b, r.n_ab,
  round(r.sup, 6), round(r.conf, 6), round(r.lft, 4),
  r.unit_profit, r.in_stock, r.active,
  round(
    r.w_profit * CASE WHEN r.max_profit > 0 THEN greatest(r.unit_profit, 0) / r.max_profit ELSE 0 END
    + r.w_conf * r.conf
    + r.w_stock * CASE WHEN r.in_stock THEN 1 ELSE 0 END, 4),
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed)',
    'window_days', r.w,
    'counts', jsonb_build_object('transactions', r.n_t, 'antecedent', r.n_a, 'consequent', r.n_b, 'pair', r.n_ab),
    'formulas', jsonb_build_object(
      'support', format('%s / %s', r.n_ab, r.n_t),
      'confidence', format('%s / %s', r.n_ab, r.n_a),
      'lift', format('(%s / %s) / (%s / %s)', r.n_ab, r.n_a, r.n_b, r.n_t)),
    'activation', jsonb_build_object(
      'min_pair_count', r.n_min, 'pair_count_ok', r.n_ab >= r.n_min, 'lift_above_1', r.lft > 1),
    'score_weights', jsonb_build_object('profit', r.w_profit, 'confidence', r.w_conf, 'in_stock', r.w_stock),
    'consequent_unit_net_profit', r.unit_profit,
    'consequent_in_stock', r.in_stock)
FROM ranked r
JOIN public.products pa ON pa.seller_id = r.seller_id AND pa.id = r.ant
JOIN public.products pb ON pb.seller_id = r.seller_id AND pb.id = r.con
ORDER BY r.seller_id, r.active DESC, 18 DESC, pa.sku, pb.sku
$$;

CREATE OR REPLACE FUNCTION app.measure_campaign_at(p_campaign_id uuid, p_as_of date DEFAULT current_date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := (p_as_of::timestamp AT TIME ZONE 'UTC');
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$$;

DROP FUNCTION IF EXISTS app.day_start(date);
DROP FUNCTION IF EXISTS app.business_tz();
