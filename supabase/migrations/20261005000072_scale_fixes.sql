-- =============================================================================
-- 20261005000072_scale_fixes
-- Two failures that only a large store shows (measured on 50k customers and
-- 300k invoices):
-- - app.fisher_greater: exp() of a log-probability below about -745 raises
--   "value out of range: underflow"; with large counts the tail of the
--   distribution goes there, so the nightly suggestions, /today and /basket
--   failed. Terms below e^-700 (nothing next to a probability) are left out;
--   every result in the normal range is unchanged.
-- - ml_score: the top 3 contributions of each customer were looked up in all
--   contributions of all customers (quadratic). One window function now.
--   The model's parameters are read once, not per customer and feature, and
--   only narrow rows are sorted (a 573 MB sort to disk before). Same
--   predictions and explanations (ties ordered by feature name).
-- Down: the previous definitions.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE STRICT
 SET search_path TO ''
AS $function$
  -- 0072: a term below e^-700 adds nothing to a probability, but exp() of it raises "underflow" with large counts
  -- (a store with 300k invoices: suggestions, /today and /basket failed); such terms are left out
  SELECT least(1, coalesce(sum(exp(t.lp)) FILTER (WHERE t.lp > -700), 0))
  FROM generate_series(greatest(p_a, p_nb - (p_n - p_na), 0), least(p_na, p_nb)) x,
       LATERAL (SELECT (app.ln_gamma(p_na + 1) - app.ln_gamma(x + 1) - app.ln_gamma(p_na - x + 1))
                     + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - x + 1) - app.ln_gamma(p_n - p_na - p_nb + x + 1))
                     - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1)) AS lp) t
$function$;
CREATE OR REPLACE FUNCTION public.ml_score(p_model_key text, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_spec   jsonb := app.ml_spec(p_model_key);
  v_kind   text;
  v_t0     timestamptz := clock_timestamp();
  m        public.ml_models%ROWTYPE;
  v_n      integer;
  v_psi    numeric;
  v_ms     integer;
BEGIN
  IF v_spec IS NULL THEN RAISE EXCEPTION 'unknown model %', p_model_key USING ERRCODE = '22023'; END IF;
  v_kind := v_spec ->> 'kind';
  SELECT * INTO m FROM public.ml_models WHERE seller_id = v_seller AND model_key = p_model_key AND status = 'champion';
  IF FOUND THEN
    -- 0072: the model's weights, means and spreads unpacked once (not read from JSON for every customer and feature),
    -- each customer's feature vector built once, and only (customer, feature, contribution) sorted
    WITH w AS (
      SELECT n.name, (m.coefficients -> 'weights' ->> n.name)::numeric AS wt, (m.features -> 'mean' ->> n.name)::numeric AS mu,
             nullif((m.features -> 'std' ->> n.name)::numeric, 0) AS sd
      FROM jsonb_array_elements_text(m.features -> 'names') AS n(name)
    ), f AS MATERIALIZED (
      SELECT r.customer_id,
             app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                                   r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric) AS x
      FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ), contrib AS (
      SELECT f.customer_id, w.name, w.wt * (((f.x ->> w.name)::numeric - w.mu) / w.sd) AS c
      FROM f CROSS JOIN w
    ), ranked AS (
      -- 0072: the 3 largest contributions per customer in one pass (a lookup into all contributions per customer
      -- grew with customers x customers: 50k customers did not finish in 9 minutes)
      SELECT customer_id, name, c, row_number() OVER (PARTITION BY customer_id ORDER BY abs(c) DESC, name) AS rk FROM contrib
    ), agg AS (
      SELECT customer_id, (m.coefficients ->> 'intercept')::numeric + sum(coalesce(c, 0)) AS z,
             jsonb_agg(jsonb_build_object('feature', name, 'contribution', round(c, 4),
                                          'direction', CASE WHEN c > 0 THEN 'raises' ELSE 'lowers' END) ORDER BY abs(c) DESC, name)
               FILTER (WHERE rk <= 3) AS top
      FROM ranked GROUP BY customer_id
    )
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, m.id, m.version, 'model', a.customer_id, p_as_of, m.horizon_days,
           CASE WHEN v_kind = 'logistic' THEN round(1 / (1 + exp(-greatest(-30, least(30, a.z)))), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN round(greatest(0, (v_spec ->> 'scale')::numeric
                  * (exp(greatest(-30, least(20, a.z))) * coalesce((m.coefficients ->> 'smearing')::numeric, 1) - 1)), 2) END,
           jsonb_build_object('top_contributions', a.top, 'intercept', m.coefficients -> 'intercept', 'model_version', m.version,
                              'scale', CASE WHEN v_kind = 'logistic' THEN 'log-odds' ELSE 'log(1 + profit / 100,000)' END,
                              'validation_auc', m.metrics -> 'validation' -> 'model' -> 'auc',
                              'validation', m.metrics -> 'validation' -> 'model')
    FROM agg a
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    -- PSI of today's scores vs the deciles of the champion's validation scores (10 bins of 10%)
    WITH s AS (SELECT coalesce(probability, predicted_value) AS v FROM public.ml_predictions
                WHERE seller_id = v_seller AND model_key = p_model_key AND as_of = p_as_of AND model_id = m.id),
    e AS (SELECT array_agg(x::numeric ORDER BY o) AS edges FROM jsonb_array_elements_text(m.score_deciles) WITH ORDINALITY AS t(x, o)),
    b AS (SELECT width_bucket(s.v, e.edges) AS bin, count(*)::numeric AS n FROM s, e GROUP BY 1),
    tot AS (SELECT sum(n) AS n FROM b)
    SELECT round(sum((a - 0.1) * ln(a / 0.1)), 4) INTO v_psi
    FROM (SELECT greatest(coalesce(b.n, 0) / nullif(tot.n, 0), 0.0001) AS a FROM generate_series(0, 9) g(bin)
          CROSS JOIN tot LEFT JOIN b ON b.bin = g.bin) z;
  ELSE
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, NULL, 'rule:customer_rfm', 'rule_fallback', r.customer_id, p_as_of, (v_spec ->> 'horizon_days')::integer,
           CASE WHEN v_kind = 'logistic' THEN round(app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric) END,
           jsonb_build_object('reason', 'no champion model (too little data or no model beat the rule)',
                              'rule', v_spec ->> 'rule', 'recency_days', r.recency_days, 'ipi_days', r.ipi_days, 'aov', r.aov,
                              'avg_margin', r.evidence -> 'values' -> 'avg_margin')
    FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
  END IF;
  v_ms := round(extract(epoch FROM clock_timestamp() - v_t0) * 1000);
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, duration_ms, rows, psi, drift_flag, detail)
  VALUES (v_seller, p_model_key, 'score', p_as_of, m.id, v_ms, v_n, v_psi, coalesce(v_psi >= 0.2, false),
          jsonb_build_object('source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END, 'model_version', m.version,
                             'psi_rule', 'PSI = Σ (a − e)·ln(a/e) over the deciles of the champion''s validation scores; ≥ 0.2 = drift'));
  RETURN jsonb_build_object('model_key', p_model_key, 'as_of', p_as_of, 'scored', v_n,
                            'source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END,
                            'model_version', m.version, 'duration_ms', v_ms, 'psi', v_psi, 'drift', coalesce(v_psi >= 0.2, false));
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE STRICT
 SET search_path TO ''
AS $function$
  SELECT least(1, coalesce(sum(exp(
           (app.ln_gamma(p_na + 1) - app.ln_gamma(x + 1) - app.ln_gamma(p_na - x + 1))
         + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - x + 1) - app.ln_gamma(p_n - p_na - p_nb + x + 1))
         - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1)))), 0))
  FROM generate_series(greatest(p_a, p_nb - (p_n - p_na), 0), least(p_na, p_nb)) x
$function$;
CREATE OR REPLACE FUNCTION public.ml_score(p_model_key text, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_spec   jsonb := app.ml_spec(p_model_key);
  v_kind   text;
  v_t0     timestamptz := clock_timestamp();
  m        public.ml_models%ROWTYPE;
  v_n      integer;
  v_psi    numeric;
  v_ms     integer;
BEGIN
  IF v_spec IS NULL THEN RAISE EXCEPTION 'unknown model %', p_model_key USING ERRCODE = '22023'; END IF;
  v_kind := v_spec ->> 'kind';
  SELECT * INTO m FROM public.ml_models WHERE seller_id = v_seller AND model_key = p_model_key AND status = 'champion';
  IF FOUND THEN
    WITH f AS (
      SELECT r.customer_id,
             app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                                   r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric) AS x
      FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ), contrib AS (
      SELECT f.customer_id, n.name,
             (m.coefficients -> 'weights' ->> n.name)::numeric
               * (((f.x ->> n.name)::numeric - (m.features -> 'mean' ->> n.name)::numeric) / nullif((m.features -> 'std' ->> n.name)::numeric, 0)) AS c
      FROM f CROSS JOIN LATERAL jsonb_array_elements_text(m.features -> 'names') AS n(name)
    ), agg AS (
      SELECT customer_id, (m.coefficients ->> 'intercept')::numeric + sum(coalesce(c, 0)) AS z,
             (SELECT jsonb_agg(jsonb_build_object('feature', t.name, 'contribution', round(t.c, 4),
                                                  'direction', CASE WHEN t.c > 0 THEN 'raises' ELSE 'lowers' END) ORDER BY abs(t.c) DESC)
                FROM (SELECT c2.name, c2.c FROM contrib c2 WHERE c2.customer_id = contrib.customer_id ORDER BY abs(c2.c) DESC LIMIT 3) t) AS top
      FROM contrib GROUP BY customer_id
    )
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, m.id, m.version, 'model', a.customer_id, p_as_of, m.horizon_days,
           CASE WHEN v_kind = 'logistic' THEN round(1 / (1 + exp(-greatest(-30, least(30, a.z)))), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN round(greatest(0, (v_spec ->> 'scale')::numeric
                  * (exp(greatest(-30, least(20, a.z))) * coalesce((m.coefficients ->> 'smearing')::numeric, 1) - 1)), 2) END,
           jsonb_build_object('top_contributions', a.top, 'intercept', m.coefficients -> 'intercept', 'model_version', m.version,
                              'scale', CASE WHEN v_kind = 'logistic' THEN 'log-odds' ELSE 'log(1 + profit / 100,000)' END,
                              'validation_auc', m.metrics -> 'validation' -> 'model' -> 'auc',
                              'validation', m.metrics -> 'validation' -> 'model')
    FROM agg a
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    -- PSI of today's scores vs the deciles of the champion's validation scores (10 bins of 10%)
    WITH s AS (SELECT coalesce(probability, predicted_value) AS v FROM public.ml_predictions
                WHERE seller_id = v_seller AND model_key = p_model_key AND as_of = p_as_of AND model_id = m.id),
    e AS (SELECT array_agg(x::numeric ORDER BY o) AS edges FROM jsonb_array_elements_text(m.score_deciles) WITH ORDINALITY AS t(x, o)),
    b AS (SELECT width_bucket(s.v, e.edges) AS bin, count(*)::numeric AS n FROM s, e GROUP BY 1),
    tot AS (SELECT sum(n) AS n FROM b)
    SELECT round(sum((a - 0.1) * ln(a / 0.1)), 4) INTO v_psi
    FROM (SELECT greatest(coalesce(b.n, 0) / nullif(tot.n, 0), 0.0001) AS a FROM generate_series(0, 9) g(bin)
          CROSS JOIN tot LEFT JOIN b ON b.bin = g.bin) z;
  ELSE
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, NULL, 'rule:customer_rfm', 'rule_fallback', r.customer_id, p_as_of, (v_spec ->> 'horizon_days')::integer,
           CASE WHEN v_kind = 'logistic' THEN round(app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric) END,
           jsonb_build_object('reason', 'no champion model (too little data or no model beat the rule)',
                              'rule', v_spec ->> 'rule', 'recency_days', r.recency_days, 'ipi_days', r.ipi_days, 'aov', r.aov,
                              'avg_margin', r.evidence -> 'values' -> 'avg_margin')
    FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
  END IF;
  v_ms := round(extract(epoch FROM clock_timestamp() - v_t0) * 1000);
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, duration_ms, rows, psi, drift_flag, detail)
  VALUES (v_seller, p_model_key, 'score', p_as_of, m.id, v_ms, v_n, v_psi, coalesce(v_psi >= 0.2, false),
          jsonb_build_object('source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END, 'model_version', m.version,
                             'psi_rule', 'PSI = Σ (a − e)·ln(a/e) over the deciles of the champion''s validation scores; ≥ 0.2 = drift'));
  RETURN jsonb_build_object('model_key', p_model_key, 'as_of', p_as_of, 'scored', v_n,
                            'source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END,
                            'model_version', m.version, 'duration_ms', v_ms, 'psi', v_psi, 'drift', coalesce(v_psi >= 0.2, false));
END
$function$;
