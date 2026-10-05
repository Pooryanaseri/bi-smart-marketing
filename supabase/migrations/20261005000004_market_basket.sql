-- =============================================================================
-- 20261005000004_market_basket
-- Recommender / Market Basket, phase 1 (CLAUDE.md §7).
--
-- Transactions T = completed invoices of v_valid_invoices (GR-08) inside the
-- window (default 180 days). For a rule A => B:
--   Support(A=>B)    = n_AB / |T|
--   Confidence(A=>B) = n_AB / n_A
--   Lift(A=>B)       = Confidence(A=>B) / (n_B / |T|)
-- A rule is ACTIVE only when n_AB >= mb_min_pair_count (minimum sample size,
-- guards against chance co-occurrence) AND Lift > 1.
--   Score = w_profit * (unit_profit_B / max unit_profit in seller, >= 0)
--         + w_confidence * Confidence + w_stock * 1[B in stock]
-- (Relevance-to-customer term w4 is not used yet: phase 1 ranks rules, not people.)
--
-- Persistence job (GR-04): refresh_product_affinity_rules(p_as_of) is
-- idempotent per (seller, 'market_basket:<as_of>') via job_runs.idempotency_key;
-- a repeated call returns the stored result without recomputing.
-- Everything is SECURITY INVOKER: callers act as their own tenant under RLS.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.analytics_settings
  ADD COLUMN mb_window_days     integer NOT NULL DEFAULT 180 CHECK (mb_window_days BETWEEN 30 AND 730),
  ADD COLUMN mb_min_pair_count  integer NOT NULL DEFAULT 5   CHECK (mb_min_pair_count >= 2),
  ADD COLUMN mb_w_profit        numeric(4, 3) NOT NULL DEFAULT 0.4 CHECK (mb_w_profit >= 0),
  ADD COLUMN mb_w_confidence    numeric(4, 3) NOT NULL DEFAULT 0.4 CHECK (mb_w_confidence >= 0),
  ADD COLUMN mb_w_stock         numeric(4, 3) NOT NULL DEFAULT 0.2 CHECK (mb_w_stock >= 0);

-- ---------------------------------------------------------------------------
-- job_runs: idempotency ledger for background jobs (GR-04)
-- ---------------------------------------------------------------------------
CREATE TABLE public.job_runs (
  id              uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  job_type        text NOT NULL CHECK (length(btrim(job_type)) > 0),
  idempotency_key text NOT NULL CHECK (length(btrim(idempotency_key)) > 0),
  status          text NOT NULL CHECK (status IN ('running', 'succeeded', 'failed')),
  attempts        integer NOT NULL DEFAULT 1 CHECK (attempts > 0),
  started_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  result          jsonb,
  CONSTRAINT job_runs_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT job_runs_seller_idempotency_key UNIQUE (seller_id, idempotency_key)
);
CREATE INDEX idx_job_runs_seller_type_started ON public.job_runs (seller_id, job_type, started_at DESC);

-- ---------------------------------------------------------------------------
-- product_affinity_rules: persisted ACTIVE rules (input to the Action Engine)
-- ---------------------------------------------------------------------------
CREATE TABLE public.product_affinity_rules (
  id                    uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id             uuid NOT NULL REFERENCES public.sellers (id),
  as_of                 date NOT NULL,
  antecedent_product_id uuid NOT NULL,
  consequent_product_id uuid NOT NULL,
  support               numeric(8, 6) NOT NULL CHECK (support > 0 AND support <= 1),
  confidence            numeric(8, 6) NOT NULL CHECK (confidence > 0 AND confidence <= 1),
  lift                  numeric(10, 4) NOT NULL CHECK (lift > 0),
  sample_size           integer NOT NULL CHECK (sample_size > 0),
  score                 numeric(8, 4) NOT NULL,
  evidence              jsonb NOT NULL,
  job_run_id            uuid NOT NULL,
  computed_at           timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_affinity_rules_distinct CHECK (antecedent_product_id <> consequent_product_id),
  CONSTRAINT product_affinity_rules_unique UNIQUE (seller_id, as_of, antecedent_product_id, consequent_product_id),
  CONSTRAINT product_affinity_rules_antecedent_fk FOREIGN KEY (seller_id, antecedent_product_id)
    REFERENCES public.products (seller_id, id),
  CONSTRAINT product_affinity_rules_consequent_fk FOREIGN KEY (seller_id, consequent_product_id)
    REFERENCES public.products (seller_id, id),
  CONSTRAINT product_affinity_rules_job_fk FOREIGN KEY (seller_id, job_run_id)
    REFERENCES public.job_runs (seller_id, id)
);
CREATE INDEX idx_product_affinity_rules_seller_antecedent
  ON public.product_affinity_rules (seller_id, antecedent_product_id, as_of DESC);

-- job_runs
ALTER TABLE public.job_runs ENABLE ROW LEVEL SECURITY;
CREATE POLICY job_runs_tenant_select ON public.job_runs FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY job_runs_tenant_insert ON public.job_runs FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY job_runs_tenant_update ON public.job_runs FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY job_runs_tenant_delete ON public.job_runs FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER job_runs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.job_runs
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.job_runs FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.job_runs TO authenticated;

-- product_affinity_rules
ALTER TABLE public.product_affinity_rules ENABLE ROW LEVEL SECURITY;
CREATE POLICY product_affinity_rules_tenant_select ON public.product_affinity_rules FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_affinity_rules_tenant_insert ON public.product_affinity_rules FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_affinity_rules_tenant_update ON public.product_affinity_rules FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()))
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY product_affinity_rules_tenant_delete ON public.product_affinity_rules FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER product_affinity_rules_enforce_seller_id BEFORE INSERT OR UPDATE ON public.product_affinity_rules
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.product_affinity_rules FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.product_affinity_rules TO authenticated;

-- ---------------------------------------------------------------------------
-- market_basket_rules: read-only computation of every A => B pair
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.market_basket_rules(p_as_of date DEFAULT current_date)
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

REVOKE ALL ON FUNCTION public.market_basket_rules(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.market_basket_rules(date) TO authenticated;

-- ---------------------------------------------------------------------------
-- refresh_product_affinity_rules: idempotent persistence job (GR-04)
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.refresh_product_affinity_rules(p_as_of date DEFAULT current_date)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_key    text := 'market_basket:' || p_as_of::text;
  v_run    public.job_runs%ROWTYPE;
  v_rules  integer;
  v_result jsonb;
BEGIN
  IF v_seller IS NULL THEN
    RAISE EXCEPTION 'refresh_product_affinity_rules requires a seller_id claim' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO v_run FROM public.job_runs j
  WHERE j.seller_id = v_seller AND j.idempotency_key = v_key AND j.status = 'succeeded';
  IF FOUND THEN
    RETURN v_run.result || jsonb_build_object('reused', true);
  END IF;

  INSERT INTO public.job_runs AS j (seller_id, job_type, idempotency_key, status)
  VALUES (v_seller, 'market_basket', v_key, 'running')
  ON CONFLICT (seller_id, idempotency_key) DO UPDATE
    SET status = 'running', attempts = j.attempts + 1, started_at = now(), finished_at = NULL
  RETURNING * INTO v_run;

  INSERT INTO public.product_affinity_rules AS r
    (seller_id, as_of, antecedent_product_id, consequent_product_id,
     support, confidence, lift, sample_size, score, evidence, job_run_id)
  SELECT m.seller_id, p_as_of, m.antecedent_product_id, m.consequent_product_id,
         m.support, m.confidence, m.lift, m.pair_count, m.score, m.evidence, v_run.id
  FROM public.market_basket_rules(p_as_of) m
  WHERE m.seller_id = v_seller AND m.is_active
  ON CONFLICT (seller_id, as_of, antecedent_product_id, consequent_product_id) DO UPDATE
    SET support = EXCLUDED.support, confidence = EXCLUDED.confidence, lift = EXCLUDED.lift,
        sample_size = EXCLUDED.sample_size, score = EXCLUDED.score, evidence = EXCLUDED.evidence,
        job_run_id = EXCLUDED.job_run_id, computed_at = now();
  GET DIAGNOSTICS v_rules = ROW_COUNT;

  v_result := jsonb_build_object('job_run_id', v_run.id, 'idempotency_key', v_key,
                                 'as_of', p_as_of, 'active_rules', v_rules);
  UPDATE public.job_runs
     SET status = 'succeeded', finished_at = now(), result = v_result
   WHERE id = v_run.id;
  RETURN v_result || jsonb_build_object('reused', false);
END
$$;

REVOKE ALL ON FUNCTION public.refresh_product_affinity_rules(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_product_affinity_rules(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.refresh_product_affinity_rules(date);
DROP FUNCTION IF EXISTS public.market_basket_rules(date);
DROP TRIGGER IF EXISTS product_affinity_rules_enforce_seller_id ON public.product_affinity_rules;
DROP POLICY IF EXISTS product_affinity_rules_tenant_delete ON public.product_affinity_rules;
DROP POLICY IF EXISTS product_affinity_rules_tenant_update ON public.product_affinity_rules;
DROP POLICY IF EXISTS product_affinity_rules_tenant_insert ON public.product_affinity_rules;
DROP POLICY IF EXISTS product_affinity_rules_tenant_select ON public.product_affinity_rules;
DROP TABLE IF EXISTS public.product_affinity_rules;
DROP TRIGGER IF EXISTS job_runs_enforce_seller_id ON public.job_runs;
DROP POLICY IF EXISTS job_runs_tenant_delete ON public.job_runs;
DROP POLICY IF EXISTS job_runs_tenant_update ON public.job_runs;
DROP POLICY IF EXISTS job_runs_tenant_insert ON public.job_runs;
DROP POLICY IF EXISTS job_runs_tenant_select ON public.job_runs;
DROP TABLE IF EXISTS public.job_runs;
ALTER TABLE public.analytics_settings
  DROP COLUMN IF EXISTS mb_w_stock,
  DROP COLUMN IF EXISTS mb_w_confidence,
  DROP COLUMN IF EXISTS mb_w_profit,
  DROP COLUMN IF EXISTS mb_min_pair_count,
  DROP COLUMN IF EXISTS mb_window_days;
