-- =============================================================================
-- 20261005000018_pdf_rfm_scores_and_inventory
-- Phase 1 alignment with the full project prompt.
--
-- PDF §5 Customer Intelligence: RFM scores 1..5 per seller and the PDF's
-- segment rules (first match wins):
--   VIP          R>=4, F>=4, M>=4
--   Opportunity  M=5, R in [4,5], F=1
--   At Risk      M,F in [3,5], R in [2,3]
--   Churned      M>=4, R=1
--   New          R=5, F=1
--   Others       none of the above (the PDF's rules leave gaps, e.g. R=3,F=2,M=2)
-- R and M: percent_rank per seller (ties equal; lowest value = 1). F: count of
-- valid purchases in the analysis window against configurable breaks
-- (default 2,3,5,8 -> F=2..5), since counts tie heavily. M: revenue or net
-- profit (m_basis), lifetime or window (m_scope; default lifetime, so a once
-- valuable customer who left still reads as Churned). Scores are stored in the
-- nightly snapshot and shown as evidence (GR-09).
--
-- PDF §6 Inventory: Stock Dead default 90 days; Restock also when
-- reorder_point >= stock on hand; stock value (on hand x cost) in evidence.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.analytics_settings
  ALTER COLUMN dead_stock_days SET DEFAULT 90,
  ADD COLUMN f_score_breaks integer[] NOT NULL DEFAULT '{2,3,5,8}'
    CHECK (array_length(f_score_breaks, 1) = 4 AND f_score_breaks[1] >= 1 AND f_score_breaks[1] < f_score_breaks[2]
           AND f_score_breaks[2] < f_score_breaks[3] AND f_score_breaks[3] < f_score_breaks[4]),
  ADD COLUMN m_basis text NOT NULL DEFAULT 'revenue' CHECK (m_basis IN ('revenue', 'net_profit')),
  ADD COLUMN m_scope text NOT NULL DEFAULT 'lifetime' CHECK (m_scope IN ('lifetime', 'window'));
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR UPDATE OR DELETE ON public.analytics_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id',
  'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope');

ALTER TABLE public.customer_metrics_daily
  ADD COLUMN r_score smallint, ADD COLUMN f_score smallint, ADD COLUMN m_score smallint, ADD COLUMN m_value numeric;

DROP FUNCTION public.customer_rfm(date);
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
  r_score                integer,
  f_score                integer,
  m_score                integer,
  m_value                numeric,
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
         coalesce(s.clv_lifetime_years, 3)    AS life_years,
         coalesce(s.f_score_breaks, '{2,3,5,8}'::integer[]) AS fb,
         coalesce(s.m_basis, 'revenue')       AS m_basis,
         coalesce(s.m_scope, 'lifetime')      AS m_scope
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
         c.fb, c.m_basis, c.m_scope,
         CASE WHEN c.m_scope = 'lifetime'
              THEN CASE WHEN c.m_basis = 'net_profit' THEN b.lifetime_profit ELSE b.lifetime_revenue END
              ELSE CASE WHEN c.m_basis = 'net_profit' THEN b.net_profit ELSE b.monetary END END AS m_val,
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
         CASE                                                   -- PDF order; first match wins
           WHEN r.r_sc >= 4 AND r.f_sc >= 4 AND r.m_sc >= 4 THEN 'VIP'
           WHEN r.m_sc = 5 AND r.r_sc >= 4 AND r.f_sc = 1 THEN 'Opportunity'
           WHEN r.m_sc BETWEEN 3 AND 5 AND r.f_sc BETWEEN 3 AND 5 AND r.r_sc BETWEEN 2 AND 3 THEN 'At Risk'
           WHEN r.m_sc >= 4 AND r.r_sc = 1 THEN 'Churned'
           WHEN r.r_sc = 5 AND r.f_sc = 1 THEN 'New'
           ELSE 'Others'
         END AS seg,
         format('R=%s F=%s M=%s → %s', r.r_sc, r.f_sc, r.m_sc, CASE
           WHEN r.r_sc >= 4 AND r.f_sc >= 4 AND r.m_sc >= 4 THEN 'VIP: R>=4, F>=4, M>=4'
           WHEN r.m_sc = 5 AND r.r_sc >= 4 AND r.f_sc = 1 THEN 'Opportunity: M=5, R in [4,5], F=1'
           WHEN r.m_sc BETWEEN 3 AND 5 AND r.f_sc BETWEEN 3 AND 5 AND r.r_sc BETWEEN 2 AND 3 THEN 'At Risk: M,F in [3,5], R in [2,3]'
           WHEN r.m_sc >= 4 AND r.r_sc = 1 THEN 'Churned: M>=4, R=1'
           WHEN r.r_sc = 5 AND r.f_sc = 1 THEN 'New: R=5, F=1'
           ELSE 'Others: no PDF segment rule matched' END) AS seg_reason,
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
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.margin IS NOT NULL
       THEN round(s.aov_val * 365 / s.ipi_eff * s.margin * s.life_years, 0) END,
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
      'r_score', s.r_sc, 'f_score', s.f_sc, 'm_score', s.m_sc, 'm_value', s.m_val),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'f_score_breaks', to_jsonb(s.fb), 'm_basis', s.m_basis, 'm_scope', s.m_scope,
      'm_score4_min', round(s.m4_min, 2), 'r_score_method', 'percent_rank of recency per seller (5 = most recent)',
      'm_score_method', 'percent_rank of m_value per seller (1 = lowest)',
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'segments follow the project prompt (PDF §5); customers matching no rule are Others',
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$$;
REVOKE ALL ON FUNCTION public.customer_rfm(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_rfm(date) TO authenticated, app_definer;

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
  SELECT p.seller_id, p.id, p.sku, p.name, p.category_id, p.cost_price, p.reorder_point,
         coalesce(s.velocity_window_days, 30)     AS w,
         coalesce(s.dead_stock_days, 90)          AS dead_days,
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
  SELECT pr.seller_id, pr.id AS product_id, pr.sku, pr.name, pr.category_id, pr.cost_price, pr.reorder_point,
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
  GROUP BY pr.seller_id, pr.id, pr.sku, pr.name, pr.category_id, pr.cost_price, pr.reorder_point,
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
          AND f.trend_dir IN ('up', 'flat')) AS restock_cover,
         -- PDF §6: reorder_point >= stock_quantity (not for dead stock: nothing to replenish)
         (f.reorder_point IS NOT NULL AND f.on_hand <= f.reorder_point AND NOT f.dead) AS restock_reorder,
         (f.on_hand > 0 AND NOT f.dead AND pct.p_q IS NOT NULL AND f.vel < pct.p_q) AS low_vel
  FROM flagged f
  LEFT JOIN pct ON pct.seller_id = f.seller_id
),
final2 AS (
  SELECT f.*, (f.restock_cover OR f.restock_reorder) AS restock,
         round(greatest(f.on_hand, 0) * f.cost_price, 0) AS stock_value
  FROM final f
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
      'trend', x.trend_dir, 'last_sale_at', x.last_sale_at,
      'stock_value', x.stock_value, 'unit_cost', x.cost_price),
    'thresholds', jsonb_build_object(
      'dead_stock_days', x.dead_days, 'restock_cover_days', x.restock_days,
      'low_velocity_percentile', x.q, 'low_velocity_cutoff', x.p_q, 'reorder_point', x.reorder_point),
    'rules', jsonb_build_array(
      jsonb_build_object('rule', 'stock_dead', 'fired', x.dead,
        'condition', 'on_hand > 0 AND days_no_sale >= dead_stock_days'),
      jsonb_build_object('rule', 'restock_alert', 'fired', x.restock,
        'condition', '(velocity > 0 AND (on_hand <= 0 OR days_of_cover <= restock_cover_days) AND trend IN (up, flat)) OR (reorder_point IS NOT NULL AND on_hand <= reorder_point AND NOT stock_dead)',
        'by_cover', x.restock_cover, 'by_reorder_point', x.restock_reorder),
      jsonb_build_object('rule', 'velocity_low', 'fired', x.low_vel,
        'condition', 'on_hand > 0 AND NOT stock_dead AND velocity < P_q(velocity)')))
FROM final2 x
ORDER BY x.seller_id, x.sku
$$;

CREATE OR REPLACE FUNCTION public.refresh_analytics_snapshots(p_as_of date, p_force boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller    uuid := app.require_seller();
  v_key       text := 'analytics:' || p_as_of::text;
  v_run       public.job_runs%ROWTYPE;
  v_customers integer;
  v_products  integer;
  v_pruned    integer;
  v_started   timestamptz := clock_timestamp();
  v_result    jsonb;
BEGIN
  IF p_as_of IS NULL THEN
    RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_run FROM public.job_runs j
   WHERE j.seller_id = v_seller AND j.idempotency_key = v_key AND j.status = 'succeeded';
  IF FOUND AND NOT p_force THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'analytics_snapshot', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;

  INSERT INTO public.customer_metrics_daily
    (seller_id, as_of, customer_id, first_purchase_at, last_purchase_at, lifetime_orders, recency_days,
     frequency, monetary, net_profit, aov, ipi_days, return_rate, discount_ratio, expected_next_purchase,
     churn_probability, clv, satisfaction_score, monetary_threshold, r_score, f_score, m_score, m_value,
     segment, evidence, job_run_id)
  SELECT r.seller_id, p_as_of, r.customer_id, r.first_purchase_at, r.last_purchase_at, r.lifetime_orders,
         r.recency_days, r.frequency, r.monetary, r.net_profit, r.aov, r.ipi_days, r.return_rate,
         r.discount_ratio, r.expected_next_purchase, r.churn_probability, r.clv, r.satisfaction_score,
         r.monetary_threshold, r.r_score, r.f_score, r.m_score, r.m_value, r.segment, r.evidence, v_run.id
  FROM public.customer_rfm(p_as_of) r
  WHERE r.seller_id = v_seller;
  GET DIAGNOSTICS v_customers = ROW_COUNT;

  INSERT INTO public.inventory_metrics_daily
    (seller_id, as_of, product_id, category_id, on_hand, units_sold_window, window_days, velocity,
     days_of_cover, last_sale_at, days_no_sale, days_in_stock, dead_ratio, trend, velocity_threshold,
     is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence, job_run_id)
  SELECT i.seller_id, p_as_of, i.product_id, i.category_id, i.on_hand, i.units_sold_window, i.window_days,
         i.velocity, i.days_of_cover, i.last_sale_at, i.days_no_sale, i.days_in_stock, i.dead_ratio, i.trend,
         i.velocity_threshold, i.is_dead_stock, i.needs_restock, i.is_low_velocity, i.primary_signal,
         i.evidence, v_run.id
  FROM public.inventory_intelligence(p_as_of) i
  WHERE i.seller_id = v_seller;
  GET DIAGNOSTICS v_products = ROW_COUNT;

  -- Retention: keep 90 days of history before this snapshot.
  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  GET DIAGNOSTICS v_pruned = ROW_COUNT;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key, 'as_of', p_as_of,
                                 'customers', v_customers, 'products', v_products, 'pruned_customer_rows', v_pruned,
                                 'duration_ms', round(extract(epoch FROM clock_timestamp() - v_started) * 1000));
  UPDATE public.job_runs SET status = 'succeeded', finished_at = now(), result = v_result WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.refresh_analytics_snapshots(p_as_of date, p_force boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller    uuid := app.require_seller();
  v_key       text := 'analytics:' || p_as_of::text;
  v_run       public.job_runs%ROWTYPE;
  v_customers integer;
  v_products  integer;
  v_pruned    integer;
  v_started   timestamptz := clock_timestamp();
  v_result    jsonb;
BEGIN
  IF p_as_of IS NULL THEN
    RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_run FROM public.job_runs j
   WHERE j.seller_id = v_seller AND j.idempotency_key = v_key AND j.status = 'succeeded';
  IF FOUND AND NOT p_force THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'analytics_snapshot', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of = p_as_of;

  INSERT INTO public.customer_metrics_daily
    (seller_id, as_of, customer_id, first_purchase_at, last_purchase_at, lifetime_orders, recency_days,
     frequency, monetary, net_profit, aov, ipi_days, return_rate, discount_ratio, expected_next_purchase,
     churn_probability, clv, satisfaction_score, monetary_threshold, segment, evidence, job_run_id)
  SELECT r.seller_id, p_as_of, r.customer_id, r.first_purchase_at, r.last_purchase_at, r.lifetime_orders,
         r.recency_days, r.frequency, r.monetary, r.net_profit, r.aov, r.ipi_days, r.return_rate,
         r.discount_ratio, r.expected_next_purchase, r.churn_probability, r.clv, r.satisfaction_score,
         r.monetary_threshold, r.segment, r.evidence, v_run.id
  FROM public.customer_rfm(p_as_of) r
  WHERE r.seller_id = v_seller;
  GET DIAGNOSTICS v_customers = ROW_COUNT;

  INSERT INTO public.inventory_metrics_daily
    (seller_id, as_of, product_id, category_id, on_hand, units_sold_window, window_days, velocity,
     days_of_cover, last_sale_at, days_no_sale, days_in_stock, dead_ratio, trend, velocity_threshold,
     is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence, job_run_id)
  SELECT i.seller_id, p_as_of, i.product_id, i.category_id, i.on_hand, i.units_sold_window, i.window_days,
         i.velocity, i.days_of_cover, i.last_sale_at, i.days_no_sale, i.days_in_stock, i.dead_ratio, i.trend,
         i.velocity_threshold, i.is_dead_stock, i.needs_restock, i.is_low_velocity, i.primary_signal,
         i.evidence, v_run.id
  FROM public.inventory_intelligence(p_as_of) i
  WHERE i.seller_id = v_seller;
  GET DIAGNOSTICS v_products = ROW_COUNT;

  -- Retention: keep 90 days of history before this snapshot.
  DELETE FROM public.customer_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;
  GET DIAGNOSTICS v_pruned = ROW_COUNT;
  DELETE FROM public.inventory_metrics_daily WHERE seller_id = v_seller AND as_of < p_as_of - 90;

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key, 'as_of', p_as_of,
                                 'customers', v_customers, 'products', v_products, 'pruned_customer_rows', v_pruned,
                                 'duration_ms', round(extract(epoch FROM clock_timestamp() - v_started) * 1000));
  UPDATE public.job_runs SET status = 'succeeded', finished_at = now(), result = v_result WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$$;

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

DROP FUNCTION public.customer_rfm(date);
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
REVOKE ALL ON FUNCTION public.customer_rfm(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_rfm(date) TO authenticated, app_definer;

ALTER TABLE public.customer_metrics_daily
  DROP COLUMN IF EXISTS m_value, DROP COLUMN IF EXISTS m_score, DROP COLUMN IF EXISTS f_score, DROP COLUMN IF EXISTS r_score;

DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR UPDATE OR DELETE ON public.analytics_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id',
  'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock');
ALTER TABLE public.analytics_settings
  DROP COLUMN IF EXISTS m_scope, DROP COLUMN IF EXISTS m_basis, DROP COLUMN IF EXISTS f_score_breaks,
  ALTER COLUMN dead_stock_days SET DEFAULT 60;
