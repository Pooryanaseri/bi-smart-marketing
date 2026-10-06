-- =============================================================================
-- 20261005000033_ml_next_purchase_clv
-- Phase 4 (part 2): next-purchase and CLV models on the registry of 0032
-- (PDF §21: definition, training, features, split, validation, metric, version,
-- fallback, minimum data, explanation, drift).
--
-- app.ml_spec(key)  the one definition of each model:
--   churn_logreg       logistic, 90 days: no valid completed purchase (0032)
--   next_purchase_30d  logistic, 30 days: a valid completed purchase within 30
--                      days; rule = min(1, 30 / IPI) (the organic purchase
--                      probability the campaign gates already use)
--   clv_180d           linear on ln(1 + profit / 100,000), 180 days: Σ net profit
--                      (after discount and wallet) of valid completed purchases;
--                      rule = AOV · 180 / IPI · margin (customer_rfm CLV scaled
--                      to 180 days)
-- app.ml_feature_vector  the churn features + log net profit and average margin;
--   one SQL definition for training and scoring, point-in-time from
--   customer_rfm(cutoff), valid invoices only (GR-08).
-- ml_predictions.predicted_value  money predictions (CLV); probability stays
--   for the logistic models.
-- public.ml_customer_dataset(as_of, key, cutoffs)  worker: monthly cutoffs whose
--   label is known on as_of.
-- public.ml_score(key, as_of) / public.ml_evaluate(key, as_of)  worker: the
--   generic scorer and live check; ml_score_churn / ml_evaluate_churn now call them.
-- Down: refused while next-purchase or CLV models or predictions exist, unless
-- --allow-data-loss (then they are deleted).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.ml_predictions ADD COLUMN predicted_value numeric(16, 2) CHECK (predicted_value >= 0);
ALTER TABLE public.ml_predictions ALTER COLUMN probability DROP NOT NULL;
ALTER TABLE public.ml_predictions ADD CONSTRAINT ml_predictions_has_value CHECK (probability IS NOT NULL OR predicted_value IS NOT NULL);

/** The one definition of each model (target, horizon, kind, rule baseline). NULL = unknown model. */
CREATE FUNCTION app.ml_spec(p_key text)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_key
    WHEN 'churn_logreg' THEN jsonb_build_object('kind', 'logistic', 'horizon_days', 90,
      'target', 'no valid completed purchase within 90 days after the cutoff',
      'rule', 'clip(recency / (k·IPI) − 1, 0, 1) (customer_rfm churn_probability)')
    WHEN 'next_purchase_30d' THEN jsonb_build_object('kind', 'logistic', 'horizon_days', 30,
      'target', 'a valid completed purchase within 30 days after the cutoff',
      'rule', 'min(1, 30 / IPI) (the organic purchase probability of the campaign gates)')
    WHEN 'clv_180d' THEN jsonb_build_object('kind', 'linear_log', 'horizon_days', 180, 'scale', 100000,
      'target', 'Σ net profit (after discount and wallet) of valid completed purchases within 180 days after the cutoff',
      'rule', 'AOV · 180 / IPI · margin (customer_rfm CLV scaled to 180 days)')
  END
$$;

/** The churn features + log net profit (frequency window) and average margin. Training and scoring call only this. */
CREATE FUNCTION app.ml_feature_vector(p_recency integer, p_orders integer, p_frequency integer, p_monetary numeric,
  p_aov numeric, p_ipi numeric, p_return_rate numeric, p_discount_ratio numeric, p_net_profit numeric, p_margin numeric)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT app.churn_feature_vector(p_recency, p_orders, p_frequency, p_monetary, p_aov, p_ipi, p_return_rate, p_discount_ratio)
      || jsonb_build_object(
           'log_net_profit', round(ln(1 + greatest(coalesce(p_net_profit, 0), 0) / 100000), 6),
           'avg_margin', round(least(1, greatest(coalesce(p_margin, 0), -1)), 6))
$$;

/** The rule baseline (and fallback) of each model from one customer_rfm row. */
CREATE FUNCTION app.ml_rule(p_key text, p_churn_probability numeric, p_ipi numeric, p_aov numeric, p_margin numeric)
RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_key
    WHEN 'churn_logreg' THEN least(1, greatest(0, coalesce(p_churn_probability, 0)))
    WHEN 'next_purchase_30d' THEN CASE WHEN p_ipi > 0 THEN least(1, 30 / p_ipi) ELSE 0 END
    WHEN 'clv_180d' THEN CASE WHEN p_ipi > 0 THEN round(greatest(0, coalesce(p_aov, 0) * 180 / p_ipi * coalesce(p_margin, 0)), 2) ELSE 0 END
  END
$$;

/** Training rows of one model: monthly cutoffs whose label is already known on p_as_of. Worker only. */
CREATE FUNCTION public.ml_customer_dataset(p_as_of date, p_model_key text, p_cutoffs integer DEFAULT 12)
RETURNS TABLE (cutoff date, customer_id uuid, features jsonb, rule_value numeric, label numeric)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_spec   jsonb := app.ml_spec(p_model_key);
  v_h      integer;
  v_cut    date;
BEGIN
  IF v_spec IS NULL THEN RAISE EXCEPTION 'unknown model %', p_model_key USING ERRCODE = '22023'; END IF;
  IF p_cutoffs NOT BETWEEN 1 AND 60 THEN RAISE EXCEPTION 'cutoffs 1..60' USING ERRCODE = '22023'; END IF;
  v_h := (v_spec ->> 'horizon_days')::integer;
  FOR k IN 0 .. p_cutoffs - 1 LOOP
    v_cut := p_as_of - v_h - 30 * k;
    RETURN QUERY
      SELECT v_cut, r.customer_id,
             app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                                   r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric),
             app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric),
             CASE WHEN p_model_key = 'clv_180d' THEN fut.profit
                  WHEN p_model_key = 'churn_logreg' THEN CASE WHEN fut.n > 0 THEN 0 ELSE 1 END
                  ELSE CASE WHEN fut.n > 0 THEN 1 ELSE 0 END END::numeric
      FROM public.customer_rfm(v_cut) r
      CROSS JOIN LATERAL (
        SELECT count(*) AS n, coalesce(sum(i.net_profit), 0) AS profit FROM public.v_valid_invoices i
         WHERE i.seller_id = v_seller AND i.customer_id = r.customer_id AND i.status = 'completed'
           AND i.purchased_at >= app.day_start(v_cut) AND i.purchased_at < app.day_start(v_cut + v_h)) fut
      WHERE r.seller_id = v_seller AND r.lifetime_orders > 0;
  END LOOP;
END
$$;

/**
 * Scores every customer with a purchase: the champion of p_model_key (logistic: sigmoid; linear_log:
 * scale·(e^z·smearing − 1)), with the top-3 contributions; without a champion the rule, marked
 * rule_fallback. Records latency and PSI vs the champion's validation-score deciles. Idempotent per day.
 */
CREATE FUNCTION public.ml_score(p_model_key text, p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

/** Live check of one model: the latest predictions a full horizon old against what happened since. */
CREATE FUNCTION public.ml_evaluate(p_model_key text, p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_spec   jsonb := app.ml_spec(p_model_key);
  r        record;
  v_detail jsonb;
BEGIN
  IF v_spec IS NULL THEN RAISE EXCEPTION 'unknown model %', p_model_key USING ERRCODE = '22023'; END IF;
  WITH p AS (
    SELECT pr.as_of, pr.source, coalesce(pr.probability, pr.predicted_value) AS v,
           CASE WHEN p_model_key = 'clv_180d' THEN fut.profit
                WHEN p_model_key = 'churn_logreg' THEN CASE WHEN fut.n > 0 THEN 0 ELSE 1 END
                ELSE CASE WHEN fut.n > 0 THEN 1 ELSE 0 END END::numeric AS y
    FROM public.ml_predictions pr
    CROSS JOIN LATERAL (
      SELECT count(*) AS n, coalesce(sum(i.net_profit), 0) AS profit FROM public.v_valid_invoices i
       WHERE i.seller_id = v_seller AND i.customer_id = pr.customer_id AND i.status = 'completed'
         AND i.purchased_at >= app.day_start(pr.as_of) AND i.purchased_at < app.day_start(pr.as_of + pr.horizon_days)) fut
    WHERE pr.seller_id = v_seller AND pr.model_key = p_model_key AND pr.as_of + pr.horizon_days <= p_as_of
      AND pr.as_of = (SELECT max(as_of) FROM public.ml_predictions WHERE seller_id = v_seller AND model_key = p_model_key
                        AND as_of + horizon_days <= p_as_of)
  )
  SELECT count(*) AS n, max(as_of) AS predicted_on,
         CASE WHEN v_spec ->> 'kind' = 'logistic' THEN round(avg((v - y) ^ 2), 4) END AS brier,
         round(avg(abs(v - y)), 4) AS mae, round(avg(v), 4) AS mean_p, round(avg(y), 4) AS mean_y,
         string_agg(DISTINCT source, ',') AS sources
    INTO r FROM p;
  IF r.n = 0 THEN RETURN jsonb_build_object('evaluated', 0, 'reason', 'no prediction old enough'); END IF;
  v_detail := jsonb_strip_nulls(jsonb_build_object('predicted_on', r.predicted_on, 'brier', r.brier, 'mae', r.mae,
                'mean_predicted', r.mean_p, 'observed_mean', r.mean_y,
                'observed_churn_rate', CASE WHEN p_model_key = 'churn_logreg' THEN r.mean_y END, 'sources', r.sources));
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, rows, detail)
  VALUES (v_seller, p_model_key, 'evaluate', p_as_of, r.n, v_detail);
  RETURN jsonb_build_object('evaluated', r.n) || (v_detail - 'sources');
END
$$;

REVOKE ALL ON FUNCTION public.ml_customer_dataset(date, text, integer), public.ml_score(text, date), public.ml_evaluate(text, date) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.ml_customer_dataset(date, text, integer) OWNER TO app_definer;
ALTER FUNCTION public.ml_score(text, date) OWNER TO app_definer;
ALTER FUNCTION public.ml_evaluate(text, date) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.ml_customer_dataset(date, text, integer), public.ml_score(text, date), public.ml_evaluate(text, date) TO app_worker;

-- the churn entry points of 0032 now use the generic scorer and live check
CREATE OR REPLACE FUNCTION public.ml_score_churn(p_as_of date)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$ SELECT public.ml_score('churn_logreg', p_as_of) $$;

CREATE OR REPLACE FUNCTION public.ml_evaluate_churn(p_as_of date)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $$ SELECT public.ml_evaluate('churn_logreg', p_as_of) $$;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.ml_models WHERE model_key <> 'churn_logreg')
      OR EXISTS (SELECT 1 FROM public.ml_predictions WHERE model_key <> 'churn_logreg')
      OR EXISTS (SELECT 1 FROM public.ml_runs WHERE model_key <> 'churn_logreg'))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0033: next-purchase or CLV models or predictions exist (use --allow-data-loss after exporting)';
  END IF;
END $$;
DELETE FROM public.ml_predictions WHERE model_key <> 'churn_logreg';
DELETE FROM public.ml_runs WHERE model_key <> 'churn_logreg';
DELETE FROM public.ml_models WHERE model_key <> 'churn_logreg';

CREATE OR REPLACE FUNCTION public.ml_score_churn(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_t0     timestamptz := clock_timestamp();
  m        public.ml_models%ROWTYPE;
  v_n      integer;
  v_psi    numeric;
  v_ms     integer;
BEGIN
  SELECT * INTO m FROM public.ml_models WHERE seller_id = v_seller AND model_key = 'churn_logreg' AND status = 'champion';
  IF FOUND THEN
    WITH f AS (
      SELECT r.customer_id,
             app.churn_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate, r.discount_ratio) AS x
      FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ), contrib AS (
      SELECT f.customer_id, n.name,
             (m.coefficients -> 'weights' ->> n.name)::numeric
               * (((f.x ->> n.name)::numeric - (m.features -> 'mean' ->> n.name)::numeric) / nullif((m.features -> 'std' ->> n.name)::numeric, 0)) AS c
      FROM f CROSS JOIN LATERAL jsonb_array_elements_text(m.features -> 'names') AS n(name)
    ), agg AS (
      SELECT customer_id, (m.coefficients ->> 'intercept')::numeric + sum(coalesce(c, 0)) AS z,
             (SELECT jsonb_agg(jsonb_build_object('feature', t.name, 'contribution', round(t.c, 4),
                                                  'direction', CASE WHEN t.c > 0 THEN 'raises_churn' ELSE 'lowers_churn' END) ORDER BY abs(t.c) DESC)
                FROM (SELECT c2.name, c2.c FROM contrib c2 WHERE c2.customer_id = contrib.customer_id ORDER BY abs(c2.c) DESC LIMIT 3) t) AS top
      FROM contrib GROUP BY customer_id
    )
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days, probability, explanation)
    SELECT v_seller, 'churn_logreg', m.id, m.version, 'model', a.customer_id, p_as_of, m.horizon_days,
           round(1 / (1 + exp(-greatest(-30, least(30, a.z)))), 5),
           jsonb_build_object('top_contributions', a.top, 'intercept', m.coefficients -> 'intercept', 'model_version', m.version,
                              'validation_auc', m.metrics -> 'validation' -> 'model' -> 'auc')
    FROM agg a
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    -- PSI of today's scores vs the deciles of the champion's validation scores (10 bins of 10%)
    WITH s AS (SELECT probability FROM public.ml_predictions WHERE seller_id = v_seller AND model_key = 'churn_logreg' AND as_of = p_as_of AND model_id = m.id),
    e AS (SELECT array_agg(x::numeric ORDER BY o) AS edges FROM jsonb_array_elements_text(m.score_deciles) WITH ORDINALITY AS t(x, o)),
    b AS (SELECT width_bucket(s.probability, e.edges) AS bin, count(*)::numeric AS n FROM s, e GROUP BY 1),
    tot AS (SELECT sum(n) AS n FROM b)
    SELECT round(sum((a - 0.1) * ln(a / 0.1)), 4) INTO v_psi
    FROM (SELECT greatest(coalesce(b.n, 0) / nullif(tot.n, 0), 0.0001) AS a FROM generate_series(0, 9) g(bin)
          CROSS JOIN tot LEFT JOIN b ON b.bin = g.bin) z;
  ELSE
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days, probability, explanation)
    SELECT v_seller, 'churn_logreg', NULL, 'rule:customer_rfm', 'rule_fallback', r.customer_id, p_as_of, 90,
           round(least(1, greatest(0, coalesce(r.churn_probability, 0))), 5),
           jsonb_build_object('reason', 'no champion model (too little data or no model beat the rule)',
                              'rule', 'clip(recency / (k·IPI) − 1, 0, 1)', 'recency_days', r.recency_days, 'ipi_days', r.ipi_days)
    FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
  END IF;
  v_ms := round(extract(epoch FROM clock_timestamp() - v_t0) * 1000);
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, duration_ms, rows, psi, drift_flag, detail)
  VALUES (v_seller, 'churn_logreg', 'score', p_as_of, m.id, v_ms, v_n, v_psi, coalesce(v_psi >= 0.2, false),
          jsonb_build_object('source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END, 'model_version', m.version,
                             'psi_rule', 'PSI = Σ (a − e)·ln(a/e) over the deciles of the champion''s validation scores; ≥ 0.2 = drift'));
  RETURN jsonb_build_object('as_of', p_as_of, 'scored', v_n, 'source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END,
                            'model_version', m.version, 'duration_ms', v_ms, 'psi', v_psi, 'drift', coalesce(v_psi >= 0.2, false));
END
$function$;

CREATE OR REPLACE FUNCTION public.ml_evaluate_churn(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  r        record;
BEGIN
  WITH p AS (
    SELECT pr.*, CASE WHEN EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = pr.customer_id
                         AND i.status = 'completed' AND i.purchased_at >= app.day_start(pr.as_of)
                         AND i.purchased_at < app.day_start(pr.as_of + pr.horizon_days)) THEN 0 ELSE 1 END AS y
    FROM public.ml_predictions pr
    WHERE pr.seller_id = v_seller AND pr.model_key = 'churn_logreg' AND pr.as_of + pr.horizon_days <= p_as_of
      AND pr.as_of = (SELECT max(as_of) FROM public.ml_predictions WHERE seller_id = v_seller AND model_key = 'churn_logreg'
                        AND as_of + horizon_days <= p_as_of)
  )
  SELECT count(*) AS n, max(as_of) AS predicted_on, round(avg((probability - y) ^ 2), 4) AS brier,
         round(avg(abs(probability - y)), 4) AS mae, round(avg(probability), 4) AS mean_p, round(avg(y), 4) AS churn_rate,
         string_agg(DISTINCT source, ',') AS sources
    INTO r FROM p;
  IF r.n = 0 THEN RETURN jsonb_build_object('evaluated', 0, 'reason', 'no prediction old enough'); END IF;
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, rows, detail)
  VALUES (v_seller, 'churn_logreg', 'evaluate', p_as_of, r.n,
          jsonb_build_object('predicted_on', r.predicted_on, 'brier', r.brier, 'mae', r.mae, 'mean_predicted', r.mean_p,
                             'observed_churn_rate', r.churn_rate, 'sources', r.sources));
  RETURN jsonb_build_object('evaluated', r.n, 'predicted_on', r.predicted_on, 'brier', r.brier, 'mae', r.mae,
                            'mean_predicted', r.mean_p, 'observed_churn_rate', r.churn_rate);
END
$function$;


DROP FUNCTION IF EXISTS public.ml_evaluate(text, date);
DROP FUNCTION IF EXISTS public.ml_score(text, date);
DROP FUNCTION IF EXISTS public.ml_customer_dataset(date, text, integer);
DROP FUNCTION IF EXISTS app.ml_rule(text, numeric, numeric, numeric, numeric);
DROP FUNCTION IF EXISTS app.ml_feature_vector(integer, integer, integer, numeric, numeric, numeric, numeric, numeric, numeric, numeric);
DROP FUNCTION IF EXISTS app.ml_spec(text);
ALTER TABLE public.ml_predictions DROP CONSTRAINT IF EXISTS ml_predictions_has_value;
ALTER TABLE public.ml_predictions ALTER COLUMN probability SET NOT NULL;
ALTER TABLE public.ml_predictions DROP COLUMN IF EXISTS predicted_value;
