-- =============================================================================
-- 20261005000003_rfm
-- Customer Intelligence, phase 1 (CLAUDE.md §5): explainable RFM per seller.
--
-- Purchases = v_valid_invoices (GR-08) with status 'completed' and a customer.
-- Returned orders are not purchases; they only feed ReturnRate.
--
--   Recency        = whole days from last purchase to p_as_of
--   Frequency      = purchases inside the RFM window (default 365 days)
--   Monetary       = SUM(total_amount) inside the window
--   AOV            = Monetary / Frequency
--   IPI            = (last - first) / (lifetime_orders - 1)   [days, lifetime]
--   ReturnRate     = returned / (completed + returned)        [lifetime]
--   DiscountRatio  = discounted purchases / purchases          [lifetime]
--   P(churn)       = clip(Recency / (k * IPI) - 1, 0, 1)        (k default 2)
--   CLV            = AOV * 365 / IPI * AvgMargin * lifetime_years
--   next purchase  = last purchase + IPI
--   satisfaction   = 100 * (1 - ReturnRate)   (campaign response: not yet available)
-- Customers with a single purchase use the seller's median IPI (flagged in evidence).
--
-- Segments — first matching rule wins (thresholds per seller, tunable):
--   1. Churned      Recency >  r_churned_days (180)
--   2. At Risk      Recency >  r_at_risk_days (90)
--   3. New          lifetime_orders <= new_max_orders (2)
--   4. VIP          Recency <= r_recent_days (45) AND Frequency >= f_high (4)
--                   AND Monetary >= P_m(Monetary)  (m_high_percentile, 0.75)
--   5. Opportunity  everything else (active, room to grow)
-- =============================================================================

-- +migrate Up

ALTER TABLE public.analytics_settings
  ADD COLUMN rfm_window_days    integer NOT NULL DEFAULT 365 CHECK (rfm_window_days BETWEEN 30 AND 1095),
  ADD COLUMN r_recent_days      integer NOT NULL DEFAULT 45  CHECK (r_recent_days > 0),
  ADD COLUMN r_at_risk_days     integer NOT NULL DEFAULT 90  CHECK (r_at_risk_days > 0),
  ADD COLUMN r_churned_days     integer NOT NULL DEFAULT 180 CHECK (r_churned_days > 0),
  ADD COLUMN f_high             integer NOT NULL DEFAULT 4   CHECK (f_high > 0),
  ADD COLUMN m_high_percentile  numeric(4, 3) NOT NULL DEFAULT 0.75
                                CHECK (m_high_percentile > 0 AND m_high_percentile < 1),
  ADD COLUMN new_max_orders     integer NOT NULL DEFAULT 2   CHECK (new_max_orders > 0),
  ADD COLUMN churn_k            numeric(4, 2) NOT NULL DEFAULT 2 CHECK (churn_k > 0),
  ADD COLUMN clv_lifetime_years numeric(4, 2) NOT NULL DEFAULT 3 CHECK (clv_lifetime_years > 0),
  ADD CONSTRAINT analytics_settings_recency_order
    CHECK (r_recent_days <= r_at_risk_days AND r_at_risk_days < r_churned_days);

CREATE FUNCTION public.customer_rfm(p_as_of date DEFAULT current_date)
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

REVOKE ALL ON FUNCTION public.customer_rfm(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_rfm(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.customer_rfm(date);
ALTER TABLE public.analytics_settings
  DROP CONSTRAINT IF EXISTS analytics_settings_recency_order,
  DROP COLUMN IF EXISTS clv_lifetime_years,
  DROP COLUMN IF EXISTS churn_k,
  DROP COLUMN IF EXISTS new_max_orders,
  DROP COLUMN IF EXISTS m_high_percentile,
  DROP COLUMN IF EXISTS f_high,
  DROP COLUMN IF EXISTS r_churned_days,
  DROP COLUMN IF EXISTS r_at_risk_days,
  DROP COLUMN IF EXISTS r_recent_days,
  DROP COLUMN IF EXISTS rfm_window_days;
