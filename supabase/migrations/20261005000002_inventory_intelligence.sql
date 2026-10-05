-- =============================================================================
-- 20261005000002_inventory_intelligence
-- Inventory Intelligence, phase 1 (CLAUDE.md §6): Velocity, Days of Cover,
-- Stock Dead, Restock Alert, Velocity Low — per seller, valid invoices only.
--
--   Velocity_p   = UnitsSold_p(window) / window_days
--   DoC_p        = OnHand_p / Velocity_p            (NULL when Velocity_p = 0)
--   DeadRatio_p  = DaysNoSale_p / DaysInStock_p
--
--   Stock Dead     : on_hand > 0 AND days_no_sale >= dead_stock_days
--   Restock Alert  : velocity > 0 AND (on_hand <= 0 OR DoC <= restock_cover_days)
--                    AND trend IN ('up', 'flat')
--   Velocity Low   : on_hand > 0 AND NOT dead AND velocity < P_q(velocity)
--                    (P_q over the seller's in-stock, non-dead active products)
--
-- "Units sold" = items of v_valid_invoices (GR-08) with status 'completed';
-- returned orders are excluded because the goods came back.
-- Analysis covers data strictly before p_as_of 00:00 UTC (whole days only).
-- Every row carries an `evidence` object (GR-09).
-- Security: SECURITY INVOKER — the caller's RLS decides which rows exist.
-- =============================================================================

-- +migrate Up

-- Per-seller tunable thresholds. A missing row means "use the defaults".
CREATE TABLE public.analytics_settings (
  seller_id                 uuid PRIMARY KEY REFERENCES public.sellers (id),
  velocity_window_days      integer NOT NULL DEFAULT 30   CHECK (velocity_window_days BETWEEN 7 AND 365),
  dead_stock_days           integer NOT NULL DEFAULT 60   CHECK (dead_stock_days BETWEEN 1 AND 730),
  restock_cover_days        integer NOT NULL DEFAULT 14   CHECK (restock_cover_days BETWEEN 1 AND 365),
  low_velocity_percentile   numeric(4, 3) NOT NULL DEFAULT 0.2
                            CHECK (low_velocity_percentile > 0 AND low_velocity_percentile < 1),
  updated_at                timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.analytics_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY analytics_settings_tenant_select ON public.analytics_settings FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY analytics_settings_tenant_insert ON public.analytics_settings FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY analytics_settings_tenant_update ON public.analytics_settings FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY analytics_settings_tenant_delete ON public.analytics_settings FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER analytics_settings_enforce_seller_id BEFORE INSERT OR UPDATE ON public.analytics_settings
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER analytics_settings_touch_updated_at BEFORE UPDATE ON public.analytics_settings
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
REVOKE ALL ON public.analytics_settings FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.analytics_settings TO authenticated;

CREATE FUNCTION public.inventory_intelligence(p_as_of date DEFAULT current_date)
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

REVOKE ALL ON FUNCTION public.inventory_intelligence(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.inventory_intelligence(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.inventory_intelligence(date);
DROP POLICY IF EXISTS analytics_settings_tenant_delete ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_tenant_update ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_tenant_insert ON public.analytics_settings;
DROP POLICY IF EXISTS analytics_settings_tenant_select ON public.analytics_settings;
DROP TABLE IF EXISTS public.analytics_settings;
