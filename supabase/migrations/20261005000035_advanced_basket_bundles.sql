-- =============================================================================
-- 20261005000035_advanced_basket_bundles
-- Phase 4 (part 4): advanced market basket and bundle optimisation (PDF §7:
-- support / confidence / lift / sample size, activation only above minimum
-- thresholds, ranking expected_net_profit × confidence × availability ×
-- relevance, never an unavailable or removed product; bundles; §18 bundle
-- take-up; GR-06 for every bundle discount; GR-07 the owner decides).
--
-- app.ln_gamma / app.fisher_greater  exact one-sided Fisher test of positive
--   association (Lanczos log-gamma).
-- app.basket_counts(as_of, level)  co-occurrence counts per ordered pair of
--   products or categories in the basket window (valid completed invoices,
--   GR-08), for the whole window and for its older and recent halves.
-- public.basket_rule_significance(as_of) / public.category_basket_rules(as_of)
--   every pair with Fisher p, Benjamini-Hochberg q over all pairs tested,
--   95% lift interval, leverage, conviction, lift in each half (stability);
--   significant = enough pairs AND q <= mb_max_q AND lower lift bound > 1;
--   recommendable = significant AND the consequent is active and in stock;
--   rank = unit net profit × confidence × availability (stock vs the 4-week
--   forecast).
-- public.bundle_candidates(as_of)  recommendable product pairs priced as a
--   bundle (discount on the add-on): for each discount level the break-even
--   uplift and ΔNetProfit per order of A at the unproven-uplift cap; the
--   recommendation is the cheapest discount that is still profitable at the
--   cap, else "show together, no discount".
-- bundle_offers  proposed by a member, decided by the owner (GR-07); a
--   discount is accepted only where bundle_candidates prices it profitable.
-- public.bundle_performance(as_of)  co-purchase rate of approved bundles
--   after vs before approval (pre/post, NOT incremental: no control group).
-- kpi_summary: bundle_take_up from approved bundles.
-- Down: refused while bundle offers exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.analytics_settings ADD COLUMN mb_max_q numeric(4, 3) NOT NULL DEFAULT 0.05 CHECK (mb_max_q > 0 AND mb_max_q <= 0.2);

/** ln Γ(x) for x > 0 (Lanczos, g = 7): ~15 significant digits; ln(k!) = ln_gamma(k + 1). */
CREATE FUNCTION app.ln_gamma(p_x double precision)
RETURNS double precision
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = ''
AS $$
DECLARE
  c double precision[] := ARRAY[0.99999999999980993, 676.5203681218851, -1259.1392167224028, 771.32342877765313,
                                -176.61502916214059, 12.507343278686905, -0.13857109526572012, 9.9843695780195716e-6, 1.5056327351493116e-7];
  x double precision := p_x - 1;
  a double precision := c[1];
  t double precision;
BEGIN
  IF p_x <= 0 THEN RAISE EXCEPTION 'ln_gamma needs x > 0' USING ERRCODE = '22023'; END IF;
  FOR i IN 1 .. 8 LOOP a := a + c[i + 1] / (x + i); END LOOP;
  t := x + 7.5;
  RETURN 0.5 * ln(2 * pi()) + (x + 0.5) * ln(t) - t + ln(a);
END
$$;

/**
 * One-sided Fisher exact test: P(X >= a) for X ~ hypergeometric(N, n_a, n_b) - the chance of seeing at
 * least a baskets with both products if they were bought independently.
 */
CREATE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
RETURNS double precision
LANGUAGE sql IMMUTABLE STRICT
SET search_path = ''
AS $$
  SELECT least(1, coalesce(sum(exp(
           (app.ln_gamma(p_na + 1) - app.ln_gamma(x + 1) - app.ln_gamma(p_na - x + 1))
         + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - x + 1) - app.ln_gamma(p_n - p_na - p_nb + x + 1))
         - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1)))), 0))
  FROM generate_series(greatest(p_a, p_nb - (p_n - p_na), 0), least(p_na, p_nb)) x
$$;

/** Co-occurrence counts per ordered pair of products or categories in the basket window, whole and per half. RLS: the caller's seller. */
CREATE FUNCTION app.basket_counts(p_as_of date, p_level text)
RETURNS TABLE (ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer,
               n_old integer, n_a_old integer, n_b_old integer, n_ab_old integer,
               n_new integer, n_a_new integer, n_b_new integer, n_ab_new integer, items integer, window_days integer)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH cfg AS (
    SELECT coalesce((SELECT s.mb_window_days FROM public.analytics_settings s), 180) AS w, app.day_start(p_as_of) AS cutoff
  ), tx AS (
    SELECT DISTINCT inv.id AS inv, CASE WHEN p_level = 'category' THEN p.category_id ELSE it.product_id END AS item,
           inv.purchased_at >= cfg.cutoff - make_interval(days => cfg.w / 2) AS recent
    FROM public.v_valid_invoices inv
    JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN cfg
    WHERE inv.status = 'completed' AND inv.purchased_at < cfg.cutoff AND inv.purchased_at >= cfg.cutoff - make_interval(days => cfg.w)
      AND (p_level <> 'category' OR p.category_id IS NOT NULL)
  ), tot AS (
    SELECT count(DISTINCT inv)::integer AS n, count(DISTINCT inv) FILTER (WHERE NOT recent)::integer AS n_old,
           count(DISTINCT inv) FILTER (WHERE recent)::integer AS n_new, count(DISTINCT item)::integer AS items FROM tx
  ), single AS (
    SELECT item, count(*)::integer AS n, count(*) FILTER (WHERE NOT recent)::integer AS n_old, count(*) FILTER (WHERE recent)::integer AS n_new
    FROM tx GROUP BY item
  ), pairs AS (
    SELECT a.item AS ant, b.item AS con, count(*)::integer AS n, count(*) FILTER (WHERE NOT a.recent)::integer AS n_old,
           count(*) FILTER (WHERE a.recent)::integer AS n_new
    FROM tx a JOIN tx b ON b.inv = a.inv AND b.item <> a.item GROUP BY 1, 2
  )
  SELECT pr.ant, pr.con, t.n, sa.n, sb.n, pr.n, t.n_old, sa.n_old, sb.n_old, pr.n_old, t.n_new, sa.n_new, sb.n_new, pr.n_new, t.items, (SELECT w FROM cfg)
  FROM pairs pr CROSS JOIN tot t JOIN single sa ON sa.item = pr.ant JOIN single sb ON sb.item = pr.con
$$;

/** Statistics of every pair from app.basket_counts (shared by the product and category rules). */
CREATE FUNCTION app.basket_stats(p_as_of date, p_level text)
RETURNS TABLE (ant uuid, con uuid, n integer, n_a integer, n_b integer, n_ab integer, support numeric, confidence numeric, lift numeric,
               lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric, p_value numeric, q_value numeric,
               lift_older numeric, lift_recent numeric, stable boolean, significant boolean, tested_pairs integer, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH cfg AS (
    SELECT coalesce((SELECT s.mb_min_pair_count FROM public.analytics_settings s), 5) AS n_min,
           coalesce((SELECT s.mb_max_q FROM public.analytics_settings s), 0.05) AS max_q
  ), c AS (SELECT * FROM app.basket_counts(p_as_of, p_level)
  ), u AS (
    -- the test is symmetric: one p per unordered pair; the family is every pair of items sold in the window
    SELECT least(c.ant, c.con) AS i1, greatest(c.ant, c.con) AS i2, max(c.items) AS items,
           app.fisher_greater(max(c.n_ab), max(c.n_a) FILTER (WHERE c.ant < c.con), max(c.n_b) FILTER (WHERE c.ant < c.con), max(c.n)) AS p
    FROM c GROUP BY 1, 2
  ), bh AS (
    SELECT u.i1, u.i2, u.p, (u.items * (u.items - 1) / 2) AS m,
           row_number() OVER (ORDER BY u.p, u.i1, u.i2) AS rnk
    FROM u
  ), q AS (
    -- Benjamini-Hochberg: q_i = min over j >= i of p_j · m / j
    SELECT bh.i1, bh.i2, bh.p, bh.m,
           least(1, min(bh.p * bh.m / bh.rnk) OVER (ORDER BY bh.rnk DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)) AS q
    FROM bh
  ), s AS (
    SELECT c.*, q.p, q.q, q.m,
           c.n_ab::numeric / c.n AS sup, c.n_ab::numeric / c.n_a AS conf,
           (c.n_ab::numeric / c.n_a) / (c.n_b::numeric / c.n) AS lft,
           -- Wilson 95% interval of the confidence P(B | A); lift bounds = those bounds ÷ P(B)
           ((c.n_ab::numeric / c.n_a + 1.9208 / c.n_a)
             - 1.96 * sqrt((c.n_ab::numeric / c.n_a) * (1 - c.n_ab::numeric / c.n_a) / c.n_a + 0.9604 / (c.n_a::numeric * c.n_a))) / (1 + 3.8416 / c.n_a) AS conf_lo,
           ((c.n_ab::numeric / c.n_a + 1.9208 / c.n_a)
             + 1.96 * sqrt((c.n_ab::numeric / c.n_a) * (1 - c.n_ab::numeric / c.n_a) / c.n_a + 0.9604 / (c.n_a::numeric * c.n_a))) / (1 + 3.8416 / c.n_a) AS conf_hi,
           CASE WHEN c.n_ab_old > 0 THEN (c.n_ab_old::numeric / c.n_a_old) / (c.n_b_old::numeric / c.n_old) ELSE 0 END AS l_old,
           CASE WHEN c.n_ab_new > 0 THEN (c.n_ab_new::numeric / c.n_a_new) / (c.n_b_new::numeric / c.n_new) ELSE 0 END AS l_new
    FROM c JOIN q ON q.i1 = least(c.ant, c.con) AND q.i2 = greatest(c.ant, c.con)
  )
  SELECT s.ant, s.con, s.n, s.n_a, s.n_b, s.n_ab, round(s.sup, 6), round(s.conf, 6), round(s.lft, 4),
         round(s.conf_lo / (s.n_b::numeric / s.n), 4), round(s.conf_hi / (s.n_b::numeric / s.n), 4),
         round(s.sup - (s.n_a::numeric / s.n) * (s.n_b::numeric / s.n), 6),
         CASE WHEN s.conf < 1 THEN round((1 - s.n_b::numeric / s.n) / (1 - s.conf), 4) END,
         round(s.p::numeric, 6), round(s.q::numeric, 6), round(s.l_old, 4), round(s.l_new, 4),
         s.l_old > 1 AND s.l_new > 1,
         s.n_ab >= cfg.n_min AND s.q <= cfg.max_q AND s.conf_lo / (s.n_b::numeric / s.n) > 1,
         s.m::integer,
         jsonb_build_object('window_days', s.window_days, 'level', p_level,
           'counts', jsonb_build_object('transactions', s.n, 'antecedent', s.n_a, 'consequent', s.n_b, 'pair', s.n_ab),
           'halves', jsonb_build_object('older', jsonb_build_object('transactions', s.n_old, 'pair', s.n_ab_old),
                                        'recent', jsonb_build_object('transactions', s.n_new, 'pair', s.n_ab_new)),
           'test', 'one-sided Fisher exact; Benjamini-Hochberg q over ' || s.m || ' pairs; 95% lift interval = Wilson interval of P(B|A) ÷ P(B)',
           'thresholds', jsonb_build_object('min_pair_count', cfg.n_min, 'max_q', cfg.max_q, 'lift_lower_bound_above', 1))
  FROM s CROSS JOIN cfg
$$;

/**
 * Product rules with significance, stability, availability and the PDF rank
 * (unit net profit × confidence × availability; relevance is per customer, 1 here).
 */
CREATE FUNCTION public.basket_rule_significance(p_as_of date)
RETURNS TABLE (antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text,
               consequent_name text, transactions integer, antecedent_count integer, consequent_count integer, pair_count integer,
               support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, leverage numeric, conviction numeric,
               p_value numeric, q_value numeric, lift_older numeric, lift_recent numeric, stable boolean, significant boolean,
               consequent_on_hand integer, availability_factor numeric, consequent_unit_profit numeric, rank_score numeric,
               recommendable boolean, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH st AS (SELECT * FROM app.basket_stats(p_as_of, 'product')
  ), stock AS (
    SELECT e.product_id, sum(e.quantity)::integer AS on_hand FROM public.inventory_events e
    WHERE e.occurred_at < app.day_start(p_as_of) GROUP BY 1
  ), demand AS (
    SELECT f.scope_id, sum(f.yhat) AS units FROM public.sales_forecasts f
    WHERE f.scope = 'product' AND f.metric = 'units' AND f.horizon_weeks <= 4
      AND f.as_of = (SELECT max(as_of) FROM public.sales_forecasts WHERE scope = 'product' AND as_of <= p_as_of)
    GROUP BY 1
  ), profit AS (
    SELECT it.product_id, sum(it.net_profit) / nullif(sum(it.quantity), 0) AS up
    FROM public.v_valid_invoices inv JOIN public.invoice_items it ON it.seller_id = inv.seller_id AND it.invoice_id = inv.id
    WHERE inv.status = 'completed' AND inv.purchased_at < app.day_start(p_as_of) AND inv.purchased_at >= app.day_start(p_as_of) - interval '365 days'
    GROUP BY 1
  )
  SELECT st.ant, pa.sku, pa.name, st.con, pb.sku, pb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift,
         st.lift_lo, st.lift_hi, st.leverage, st.conviction, st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant,
         coalesce(sk.on_hand, 0),
         round(CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                    WHEN dm.units IS NULL OR dm.units <= 0 THEN 1
                    ELSE least(1, sk.on_hand / dm.units) END, 4),
         round(coalesce(pf.up, pb.sale_price - pb.cost_price), 0),
         round(greatest(coalesce(pf.up, pb.sale_price - pb.cost_price), 0) * st.confidence
               * CASE WHEN NOT pb.is_active OR coalesce(sk.on_hand, 0) <= 0 THEN 0
                      WHEN dm.units IS NULL OR dm.units <= 0 THEN 1 ELSE least(1, sk.on_hand / dm.units) END, 0),
         st.significant AND pa.is_active AND pb.is_active AND coalesce(sk.on_hand, 0) > 0,
         st.evidence || jsonb_build_object('consequent_active', pb.is_active, 'consequent_on_hand', coalesce(sk.on_hand, 0),
           'consequent_4w_forecast_units', round(dm.units, 1),
           'rank', 'unit net profit × confidence × availability (min(1, on hand ÷ 4-week forecast)); relevance is per customer')
  FROM st
  JOIN public.products pa ON pa.id = st.ant
  JOIN public.products pb ON pb.id = st.con
  LEFT JOIN stock sk ON sk.product_id = st.con
  LEFT JOIN demand dm ON dm.scope_id = st.con
  LEFT JOIN profit pf ON pf.product_id = st.con
  ORDER BY (st.significant AND pb.is_active AND coalesce(sk.on_hand, 0) > 0) DESC, 27 DESC, st.p_value, pa.sku, pb.sku
$$;

/** Category rules: the same statistics with a basket = the categories of an invoice (more support when products are sparse). */
CREATE FUNCTION public.category_basket_rules(p_as_of date)
RETURNS TABLE (antecedent_category_id uuid, antecedent_name text, consequent_category_id uuid, consequent_name text,
               transactions integer, antecedent_count integer, consequent_count integer, pair_count integer,
               support numeric, confidence numeric, lift numeric, lift_lo numeric, lift_hi numeric, p_value numeric, q_value numeric,
               lift_older numeric, lift_recent numeric, stable boolean, significant boolean, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT st.ant, ca.name, st.con, cb.name, st.n, st.n_a, st.n_b, st.n_ab, st.support, st.confidence, st.lift, st.lift_lo, st.lift_hi,
         st.p_value, st.q_value, st.lift_older, st.lift_recent, st.stable, st.significant, st.evidence
  FROM app.basket_stats(p_as_of, 'category') st
  JOIN public.product_categories ca ON ca.id = st.ant
  JOIN public.product_categories cb ON cb.id = st.con
  ORDER BY st.significant DESC, st.lift DESC, ca.name, cb.name
$$;

/**
 * Bundle pricing for recommendable product pairs (discount d on the add-on B, bought with A).
 * Per order of A: c = P(B | A) today; with the bundle c rises by u (unproven: at most the seller's
 * unproven_uplift_cap_pp). ΔNetProfit = (c + u)·(m_B − d·p_B) − c·m_B: organic co-buyers take the
 * discount too. break-even u* = c·d·p_B / (m_B − d·p_B). The recommendation is the cheapest discount
 * with ΔNetProfit > 0 at the cap; otherwise show the pair together without a discount (GR-06).
 */
CREATE FUNCTION public.bundle_candidates(p_as_of date)
RETURNS TABLE (antecedent_product_id uuid, antecedent_sku text, antecedent_name text, consequent_product_id uuid, consequent_sku text,
               consequent_name text, confidence numeric, lift numeric, q_value numeric, antecedent_price numeric, consequent_price numeric,
               consequent_unit_profit numeric, consequent_dead_stock boolean, antecedent_orders_per_week numeric, uplift_cap numeric,
               ladder jsonb, recommended_discount_pct numeric, recommendation text, evidence jsonb)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH r AS (SELECT * FROM public.basket_rule_significance(p_as_of) WHERE recommendable
  ), cfg AS (
    SELECT coalesce((SELECT m.unproven_uplift_cap_pp FROM public.messaging_settings m), 10) / 100 AS cap,
           coalesce((SELECT m.max_discount_pct FROM public.messaging_settings m), 30) AS max_d
  ), inv AS (
    SELECT ii.product_id, ii.is_dead_stock FROM public.inventory_intelligence(p_as_of) ii
  ), ords AS (
    SELECT it.product_id, count(DISTINCT i.id) / 8.0 AS per_week
    FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) AND i.purchased_at >= app.day_start(p_as_of - 56)
    GROUP BY 1
  ), base AS (
    SELECT r.*, pa.sale_price AS p_a, pb.sale_price AS p_b, greatest(r.consequent_unit_profit, 0) AS m_b,
           coalesce(iv.is_dead_stock, false) AS dead, coalesce(o.per_week, 0) AS a_week, cfg.cap, cfg.max_d
    FROM r JOIN public.products pa ON pa.id = r.antecedent_product_id JOIN public.products pb ON pb.id = r.consequent_product_id
    LEFT JOIN inv iv ON iv.product_id = r.consequent_product_id
    LEFT JOIN ords o ON o.product_id = r.antecedent_product_id
    CROSS JOIN cfg
  ), lad AS (
    SELECT b.antecedent_product_id AS a, b.consequent_product_id AS bb, d.pct,
           d.pct / 100 * b.p_b AS money,
           CASE WHEN b.m_b > d.pct / 100 * b.p_b THEN b.confidence * (d.pct / 100 * b.p_b) / (b.m_b - d.pct / 100 * b.p_b) END AS breakeven,
           (b.confidence + b.cap) * (b.m_b - d.pct / 100 * b.p_b) - b.confidence * b.m_b AS delta
    FROM base b CROSS JOIN (VALUES (5::numeric), (10), (15), (20), (25), (30)) d(pct)
    WHERE d.pct <= b.max_d
  ), agg AS (
    SELECT a, bb,
           jsonb_agg(jsonb_build_object('discount_pct', pct, 'discount_toman', round(money, 0),
                     'breakeven_uplift_pp', CASE WHEN breakeven IS NOT NULL THEN round(breakeven * 100, 2) END,
                     'delta_net_profit_per_a_order_at_cap', round(delta, 0), 'profitable_at_cap', delta > 0) ORDER BY pct) AS ladder,
           min(pct) FILTER (WHERE delta > 0) AS best
    FROM lad GROUP BY 1, 2
  )
  SELECT b.antecedent_product_id, b.antecedent_sku, b.antecedent_name, b.consequent_product_id, b.consequent_sku, b.consequent_name,
         b.confidence, b.lift, b.q_value, b.p_a, b.p_b, b.consequent_unit_profit, b.dead, round(b.a_week, 2), b.cap,
         coalesce(g.ladder, '[]'::jsonb), coalesce(g.best, 0),
         CASE WHEN g.best IS NULL THEN 'show_together_no_discount' ELSE 'discount_bundle' END,
         jsonb_build_object('formula', 'ΔNetProfit per A order = (c + u)·(m_B − d·p_B) − c·m_B; break-even u* = c·d·p_B / (m_B − d·p_B)',
           'uplift', 'no measured bundle uplift yet: u is the unproven cap ' || round(b.cap * 100, 1) || ' pp (an upper bound, not a promise)',
           'c', b.confidence, 'm_b', b.m_b, 'p_b', b.p_b,
           'expected_delta_4_weeks_at_cap', CASE WHEN g.best IS NOT NULL THEN round(b.a_week * 4 *
             ((b.confidence + b.cap) * (b.m_b - g.best / 100 * b.p_b) - b.confidence * b.m_b), 0) END,
           'dead_stock_note', CASE WHEN b.dead THEN 'the add-on is dead stock: a bundle is one of its clearance routes' END)
  FROM base b LEFT JOIN agg g ON g.a = b.antecedent_product_id AND g.bb = b.consequent_product_id
  ORDER BY (g.best IS NOT NULL) DESC, b.rank_score DESC, b.antecedent_sku, b.consequent_sku
$$;

CREATE TABLE public.bundle_offers (
  id                    uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id             uuid NOT NULL REFERENCES public.sellers (id),
  antecedent_product_id uuid NOT NULL,
  consequent_product_id uuid NOT NULL,
  discount_pct          numeric(5, 2) NOT NULL CHECK (discount_pct BETWEEN 0 AND 100),
  status                text NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'approved', 'rejected', 'retired')),
  evidence              jsonb NOT NULL,
  proposed_by           uuid,
  decided_by            uuid,
  decided_at            timestamptz,
  decision_note         text,
  retired_at            timestamptz,
  idempotency_key       text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  created_at            timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT bundle_offers_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT bundle_offers_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT bundle_offers_distinct CHECK (antecedent_product_id <> consequent_product_id),
  CONSTRAINT bundle_offers_antecedent_fk FOREIGN KEY (seller_id, antecedent_product_id) REFERENCES public.products (seller_id, id),
  CONSTRAINT bundle_offers_consequent_fk FOREIGN KEY (seller_id, consequent_product_id) REFERENCES public.products (seller_id, id)
);
-- one live offer (proposed or approved) per pair
CREATE UNIQUE INDEX bundle_offers_one_live ON public.bundle_offers (seller_id, antecedent_product_id, consequent_product_id)
  WHERE status IN ('proposed', 'approved');
CREATE INDEX idx_bundle_offers_seller_created ON public.bundle_offers (seller_id, created_at DESC);
ALTER TABLE public.bundle_offers ENABLE ROW LEVEL SECURITY;
CREATE POLICY bundle_offers_tenant_select ON public.bundle_offers FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY bundle_offers_definer_tenant ON public.bundle_offers FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER bundle_offers_enforce_seller_id BEFORE INSERT OR UPDATE ON public.bundle_offers FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER bundle_offers_audit AFTER INSERT OR UPDATE ON public.bundle_offers
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('bundle_offer', 'seller_id', 'antecedent_product_id,consequent_product_id,discount_pct,status,decision_note');
REVOKE ALL ON public.bundle_offers FROM anon, authenticated;
GRANT SELECT ON public.bundle_offers TO authenticated;
GRANT SELECT, INSERT ON public.bundle_offers TO app_definer;
GRANT UPDATE (status, decided_by, decided_at, decision_note, retired_at) ON public.bundle_offers TO app_definer;

/**
 * A member proposes a bundle from bundle_candidates(p_as_of). The pair must be recommendable; a discount
 * must be one of the ladder levels that is profitable at the uplift cap (GR-06). The owner decides (GR-07).
 * Idempotent per key; one live offer per pair.
 */
CREATE FUNCTION public.propose_bundle(p_as_of date, p_antecedent uuid, p_consequent uuid, p_discount_pct numeric, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  c        record;
  v_step   jsonb;
  v_id     uuid;
BEGIN
  IF v_user IS NULL THEN RAISE EXCEPTION 'a signed-in member proposes bundles' USING ERRCODE = '42501'; END IF;
  SELECT id INTO v_id FROM public.bundle_offers WHERE seller_id = v_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN RETURN jsonb_build_object('bundle_id', v_id, 'duplicate', true); END IF;
  SELECT * INTO c FROM public.bundle_candidates(p_as_of) bc
   WHERE bc.antecedent_product_id = p_antecedent AND bc.consequent_product_id = p_consequent;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not a recommendable pair (significant association, both products active, the add-on in stock)' USING ERRCODE = '23514';
  END IF;
  IF coalesce(p_discount_pct, 0) > 0 THEN
    SELECT x INTO v_step FROM jsonb_array_elements(c.ladder) x WHERE (x ->> 'discount_pct')::numeric = p_discount_pct;
    IF v_step IS NULL THEN RAISE EXCEPTION 'discount must be one of the ladder levels' USING ERRCODE = '22023'; END IF;
    IF NOT (v_step ->> 'profitable_at_cap')::boolean THEN
      RAISE EXCEPTION 'non_incremental_profit: % %% on the add-on loses money even at the uplift cap (GR-06)', p_discount_pct USING ERRCODE = '23514';
    END IF;
  END IF;
  IF EXISTS (SELECT 1 FROM public.bundle_offers WHERE seller_id = v_seller AND antecedent_product_id = p_antecedent
               AND consequent_product_id = p_consequent AND status IN ('proposed', 'approved')) THEN
    RAISE EXCEPTION 'this pair already has a live bundle offer' USING ERRCODE = '23505';
  END IF;
  INSERT INTO public.bundle_offers (seller_id, antecedent_product_id, consequent_product_id, discount_pct, evidence, proposed_by, idempotency_key)
  VALUES (v_seller, p_antecedent, p_consequent, coalesce(p_discount_pct, 0),
          jsonb_build_object('as_of', p_as_of, 'confidence', c.confidence, 'lift', c.lift, 'q_value', c.q_value, 'step', v_step,
                             'recommended_discount_pct', c.recommended_discount_pct, 'candidate', c.evidence),
          v_user, p_idempotency_key)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('bundle_id', v_id, 'duplicate', false, 'status', 'proposed');
END
$$;

/** The owner approves or rejects a proposed bundle (a rejection needs a reason), or retires an approved one. */
CREATE FUNCTION public.decide_bundle(p_bundle_id uuid, p_decision text, p_note text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_user   uuid := app.current_user_id();
  b        public.bundle_offers%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' OR v_user IS NULL THEN
    RAISE EXCEPTION 'only a human owner of the seller decides on bundles' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO b FROM public.bundle_offers WHERE id = p_bundle_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'bundle not found' USING ERRCODE = 'P0002'; END IF;
  IF p_decision NOT IN ('approve', 'reject', 'retire') THEN RAISE EXCEPTION 'decision is approve, reject or retire' USING ERRCODE = '22023'; END IF;
  IF p_decision IN ('reject', 'retire') AND coalesce(btrim(p_note), '') = '' THEN
    RAISE EXCEPTION 'a rejection or retirement needs a reason' USING ERRCODE = '22023';
  END IF;
  IF (p_decision IN ('approve', 'reject') AND b.status <> 'proposed') OR (p_decision = 'retire' AND b.status <> 'approved') THEN
    RAISE EXCEPTION 'bundle is %', b.status USING ERRCODE = '55000';
  END IF;
  UPDATE public.bundle_offers
     SET status = CASE p_decision WHEN 'approve' THEN 'approved' WHEN 'reject' THEN 'rejected' ELSE 'retired' END,
         decided_by = CASE WHEN p_decision = 'retire' THEN decided_by ELSE v_user END,
         decided_at = CASE WHEN p_decision = 'retire' THEN decided_at ELSE now() END,
         retired_at = CASE WHEN p_decision = 'retire' THEN now() END,
         decision_note = coalesce(p_note, decision_note)
   WHERE id = b.id;
  RETURN jsonb_build_object('bundle_id', b.id, 'status', CASE p_decision WHEN 'approve' THEN 'approved' WHEN 'reject' THEN 'rejected' ELSE 'retired' END);
END
$$;

/**
 * Approved (and retired) bundles: share of orders with A that also had B, after approval vs the same
 * length of time just before it (at most 90 days). Pre/post only - not incremental, no control group.
 */
CREATE FUNCTION public.bundle_performance(p_as_of date)
RETURNS TABLE (bundle_id uuid, antecedent_sku text, consequent_sku text, discount_pct numeric, status text, approved_at timestamptz,
               days_live integer, a_orders_before integer, both_before integer, rate_before numeric,
               a_orders_after integer, both_after integer, rate_after numeric, change_pp numeric, note text)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH b AS (
    SELECT bo.*, least(coalesce(bo.retired_at, app.day_start(p_as_of)), app.day_start(p_as_of)) AS end_at
    FROM public.bundle_offers bo WHERE bo.status IN ('approved', 'retired') AND bo.decided_at < app.day_start(p_as_of)
  ), w AS (
    SELECT b.*, least(b.end_at - b.decided_at, interval '90 days') AS len FROM b
  ), o AS (
    SELECT w.id,
           count(DISTINCT i.id) FILTER (WHERE i.purchased_at >= w.decided_at - w.len AND i.purchased_at < w.decided_at AND ia.product_id IS NOT NULL) AS a_before,
           count(DISTINCT i.id) FILTER (WHERE i.purchased_at >= w.decided_at - w.len AND i.purchased_at < w.decided_at AND ia.product_id IS NOT NULL AND ib.product_id IS NOT NULL) AS both_before,
           count(DISTINCT i.id) FILTER (WHERE i.purchased_at >= w.decided_at AND i.purchased_at < w.end_at AND ia.product_id IS NOT NULL) AS a_after,
           count(DISTINCT i.id) FILTER (WHERE i.purchased_at >= w.decided_at AND i.purchased_at < w.end_at AND ia.product_id IS NOT NULL AND ib.product_id IS NOT NULL) AS both_after
    FROM w
    LEFT JOIN public.v_valid_invoices i ON i.status = 'completed' AND i.purchased_at >= w.decided_at - w.len AND i.purchased_at < w.end_at
    LEFT JOIN public.invoice_items ia ON ia.seller_id = i.seller_id AND ia.invoice_id = i.id AND ia.product_id = w.antecedent_product_id
    LEFT JOIN public.invoice_items ib ON ib.seller_id = i.seller_id AND ib.invoice_id = i.id AND ib.product_id = w.consequent_product_id
    GROUP BY w.id
  )
  SELECT w.id, pa.sku, pb.sku, w.discount_pct, w.status, w.decided_at, extract(day FROM w.end_at - w.decided_at)::integer,
         o.a_before::integer, o.both_before::integer, round(o.both_before::numeric / nullif(o.a_before, 0), 4),
         o.a_after::integer, o.both_after::integer, round(o.both_after::numeric / nullif(o.a_after, 0), 4),
         round(100 * (o.both_after::numeric / nullif(o.a_after, 0) - o.both_before::numeric / nullif(o.a_before, 0)), 2),
         'pre/post co-purchase rate; not incremental (no control group); seasonality and campaigns can move it'
  FROM w JOIN o ON o.id = w.id
  JOIN public.products pa ON pa.id = w.antecedent_product_id JOIN public.products pb ON pb.id = w.consequent_product_id
  ORDER BY w.decided_at DESC
$$;

REVOKE ALL ON FUNCTION app.basket_counts(date, text), app.basket_stats(date, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.basket_counts(date, text), app.basket_stats(date, text) TO authenticated, app_definer;
REVOKE ALL ON FUNCTION public.basket_rule_significance(date), public.category_basket_rules(date), public.bundle_candidates(date),
  public.bundle_performance(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.basket_rule_significance(date), public.category_basket_rules(date), public.bundle_candidates(date),
  public.bundle_performance(date) TO authenticated, app_definer;
REVOKE ALL ON FUNCTION public.propose_bundle(date, uuid, uuid, numeric, text), public.decide_bundle(uuid, text, text) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.propose_bundle(date, uuid, uuid, numeric, text) OWNER TO app_definer;
ALTER FUNCTION public.decide_bundle(uuid, text, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.propose_bundle(date, uuid, uuid, numeric, text), public.decide_bundle(uuid, text, text) TO authenticated;

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(ipi_days), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE expected_next_purchase IS NOT NULL) AS predicted,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;


-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.bundle_offers) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0035: bundle offers exist (owner decisions; use --allow-data-loss after exporting)';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(ipi_days), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE expected_next_purchase IS NOT NULL) AS predicted,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', app.kpi_na('bundle offers taken / bundle offers made', 'bundles are not executed yet (dead-stock bundles are owner decisions)')),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;


DROP FUNCTION IF EXISTS public.bundle_performance(date);
DROP FUNCTION IF EXISTS public.decide_bundle(uuid, text, text);
DROP FUNCTION IF EXISTS public.propose_bundle(date, uuid, uuid, numeric, text);
DROP TABLE IF EXISTS public.bundle_offers;
DROP FUNCTION IF EXISTS public.bundle_candidates(date);
DROP FUNCTION IF EXISTS public.category_basket_rules(date);
DROP FUNCTION IF EXISTS public.basket_rule_significance(date);
DROP FUNCTION IF EXISTS app.basket_stats(date, text);
DROP FUNCTION IF EXISTS app.basket_counts(date, text);
DROP FUNCTION IF EXISTS app.fisher_greater(integer, integer, integer, integer);
DROP FUNCTION IF EXISTS app.ln_gamma(double precision);
ALTER TABLE public.analytics_settings DROP COLUMN IF EXISTS mb_max_q;
