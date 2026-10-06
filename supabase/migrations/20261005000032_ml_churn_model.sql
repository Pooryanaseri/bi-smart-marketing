-- =============================================================================
-- 20261005000032_ml_churn_model
-- Phase 4 (part 1): model registry + churn model (PDF §21: definition,
-- training, features, split, validation, metric, version, fallback, minimum
-- data, explanation, drift; logistic regression with calibrated probability;
-- champion/challenger).
--
-- ml_models       registry per seller: model_key, version, status
--                 (champion / candidate / rejected / retired), target definition,
--                 features (names, transforms, means, stds), coefficients,
--                 training (cutoffs, rows, split), validation metrics (model vs
--                 rule baseline vs previous champion), score decile edges of the
--                 validation population (drift baseline), decision reason
-- ml_predictions  every stored prediction: model version or rule fallback,
--                 probability, explanation (top contributions) - the basis for
--                 coverage, drift and live error
-- ml_runs         train / score / evaluate runs: duration (model latency),
--                 PSI drift, live metrics
--
-- Features (one source: app.churn_feature_vector, used by training and scoring)
-- come point-in-time from customer_rfm(cutoff): only valid invoices (GR-08).
-- Target: no valid completed purchase in the `horizon` days after the cutoff.
-- public.ml_churn_dataset(as_of, horizon, cutoffs)  worker: monthly cutoffs whose
--   label is already known.
-- public.ml_register_model(jsonb)  worker: stores a trained model; promotion to
--   champion retires the previous one.
-- public.ml_score_churn(as_of)  worker: champion -> sigmoid(b + Σ w·z), with the
--   top-3 contributions; no champion -> the rule (customer_rfm churn_probability)
--   marked rule_fallback. Records latency and PSI vs the champion's baseline.
-- public.ml_evaluate_churn(as_of)  worker: predictions made `horizon` days
--   before vs what happened (live Brier / AUC proxy / mean absolute error).
-- kpi_summary: model_latency, forecast_error and model_drift now come from runs.
-- Down: refused while models or predictions exist, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.ml_models (
  id                uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id         uuid NOT NULL REFERENCES public.sellers (id),
  model_key         text NOT NULL CHECK (model_key ~ '^[a-z][a-z0-9_]{2,40}$'),
  version           text NOT NULL CHECK (length(version) BETWEEN 3 AND 80),
  status            text NOT NULL CHECK (status IN ('champion', 'candidate', 'rejected', 'retired')),
  algorithm         text NOT NULL,
  target_definition text NOT NULL,
  horizon_days      integer NOT NULL CHECK (horizon_days BETWEEN 7 AND 365),
  features          jsonb NOT NULL,
  coefficients      jsonb,
  training          jsonb NOT NULL,
  metrics           jsonb NOT NULL,
  score_deciles     jsonb,
  decision_reason   text NOT NULL,
  trained_at        timestamptz NOT NULL DEFAULT now(),
  promoted_at       timestamptz,
  retired_at        timestamptz,
  CONSTRAINT ml_models_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT ml_models_version_unique UNIQUE (seller_id, model_key, version),
  CONSTRAINT ml_models_champion_has_coefficients CHECK (status <> 'champion' OR (coefficients IS NOT NULL AND score_deciles IS NOT NULL))
);
CREATE UNIQUE INDEX ml_models_one_champion ON public.ml_models (seller_id, model_key) WHERE status = 'champion';
CREATE INDEX idx_ml_models_seller_trained ON public.ml_models (seller_id, trained_at DESC);

CREATE TABLE public.ml_predictions (
  id            uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  model_key     text NOT NULL,
  model_id      uuid,
  model_version text NOT NULL,
  source        text NOT NULL CHECK (source IN ('model', 'rule_fallback')),
  customer_id   uuid NOT NULL,
  as_of         date NOT NULL,
  horizon_days  integer NOT NULL,
  probability   numeric(6, 5) NOT NULL CHECK (probability BETWEEN 0 AND 1),
  explanation   jsonb NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT ml_predictions_unique UNIQUE (seller_id, model_key, customer_id, as_of),
  CONSTRAINT ml_predictions_model_fk FOREIGN KEY (seller_id, model_id) REFERENCES public.ml_models (seller_id, id),
  CONSTRAINT ml_predictions_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id)
);
CREATE INDEX idx_ml_predictions_seller_asof ON public.ml_predictions (seller_id, model_key, as_of);
CREATE INDEX idx_ml_predictions_customer ON public.ml_predictions (seller_id, customer_id, as_of DESC);

CREATE TABLE public.ml_runs (
  id           uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id    uuid NOT NULL REFERENCES public.sellers (id),
  model_key    text NOT NULL,
  run_type     text NOT NULL CHECK (run_type IN ('train', 'score', 'evaluate')),
  as_of        date NOT NULL,
  model_id     uuid,
  duration_ms  integer CHECK (duration_ms >= 0),
  rows         integer NOT NULL DEFAULT 0,
  psi          numeric(8, 4),
  drift_flag   boolean NOT NULL DEFAULT false,
  detail       jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_ml_runs_seller_key_created ON public.ml_runs (seller_id, model_key, run_type, created_at DESC);

ALTER TABLE public.ml_models ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ml_predictions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ml_runs ENABLE ROW LEVEL SECURITY;
CREATE POLICY ml_models_tenant_select ON public.ml_models FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY ml_predictions_tenant_select ON public.ml_predictions FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY ml_runs_tenant_select ON public.ml_runs FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY ml_models_definer_tenant ON public.ml_models FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY ml_predictions_definer_tenant ON public.ml_predictions FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY ml_runs_definer_tenant ON public.ml_runs FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER ml_models_enforce_seller_id BEFORE INSERT OR UPDATE ON public.ml_models FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER ml_predictions_enforce_seller_id BEFORE INSERT OR UPDATE ON public.ml_predictions FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER ml_runs_enforce_seller_id BEFORE INSERT OR UPDATE ON public.ml_runs FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER ml_models_audit AFTER INSERT OR UPDATE ON public.ml_models
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('ml_model', 'seller_id', 'model_key,version,status,decision_reason');
REVOKE ALL ON public.ml_models, public.ml_predictions, public.ml_runs FROM anon, authenticated;
GRANT SELECT ON public.ml_models, public.ml_predictions, public.ml_runs TO authenticated;
GRANT SELECT, INSERT ON public.ml_models, public.ml_predictions, public.ml_runs TO app_definer;
GRANT UPDATE (status, promoted_at, retired_at) ON public.ml_models TO app_definer;

/**
 * The churn features of one customer_rfm row, transformed (log scale, ratios capped, missing -> 0 + flag).
 * The only definition: training (ml_churn_dataset) and scoring (ml_score_churn) both call it.
 */
CREATE FUNCTION app.churn_feature_vector(p_recency integer, p_orders integer, p_frequency integer, p_monetary numeric,
  p_aov numeric, p_ipi numeric, p_return_rate numeric, p_discount_ratio numeric)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'log_recency', round(ln(1 + greatest(coalesce(p_recency, 0), 0)::numeric), 6),
    'log_orders', round(ln(1 + greatest(coalesce(p_orders, 0), 0)::numeric), 6),
    'log_frequency', round(ln(1 + greatest(coalesce(p_frequency, 0), 0)::numeric), 6),
    'log_monetary', round(ln(1 + greatest(coalesce(p_monetary, 0), 0) / 100000), 6),
    'log_aov', round(ln(1 + greatest(coalesce(p_aov, 0), 0) / 100000), 6),
    -- from the order count: customer_rfm gives one-order customers the seller's median IPI as a fallback
    'single_purchase', CASE WHEN coalesce(p_orders, 0) <= 1 THEN 1 ELSE 0 END,
    'recency_over_ipi', CASE WHEN p_ipi > 0 THEN round(least(5, p_recency::numeric / p_ipi), 6) ELSE 0 END,
    'return_rate', round(coalesce(p_return_rate, 0), 6),
    'discount_ratio', round(coalesce(p_discount_ratio, 0), 6))
$$;

CREATE FUNCTION public.ml_churn_dataset(p_as_of date, p_horizon integer DEFAULT 90, p_cutoffs integer DEFAULT 12)
RETURNS TABLE (cutoff date, customer_id uuid, features jsonb, rule_probability numeric, churned integer)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    date;
BEGIN
  IF p_horizon NOT BETWEEN 7 AND 365 OR p_cutoffs NOT BETWEEN 1 AND 60 THEN
    RAISE EXCEPTION 'horizon 7..365 and cutoffs 1..60' USING ERRCODE = '22023';
  END IF;
  FOR k IN 0 .. p_cutoffs - 1 LOOP
    v_cut := p_as_of - p_horizon - 30 * k;           -- every label is already known on p_as_of
    RETURN QUERY
      SELECT v_cut, r.customer_id,
             app.churn_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate, r.discount_ratio),
             coalesce(r.churn_probability, 0),
             CASE WHEN EXISTS (SELECT 1 FROM public.v_valid_invoices i
                                WHERE i.seller_id = v_seller AND i.customer_id = r.customer_id AND i.status = 'completed'
                                  AND i.purchased_at >= app.day_start(v_cut) AND i.purchased_at < app.day_start(v_cut + p_horizon))
                  THEN 0 ELSE 1 END
      FROM public.customer_rfm(v_cut) r
      WHERE r.seller_id = v_seller AND r.lifetime_orders > 0;
  END LOOP;
END
$$;

CREATE FUNCTION public.ml_register_model(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_status text := p ->> 'status';
  v_id     uuid;
BEGIN
  IF v_status NOT IN ('champion', 'candidate', 'rejected') THEN
    RAISE EXCEPTION 'status must be champion, candidate or rejected' USING ERRCODE = '22023';
  END IF;
  SELECT id INTO v_id FROM public.ml_models WHERE seller_id = v_seller AND model_key = p ->> 'model_key' AND version = p ->> 'version';
  IF FOUND THEN RETURN jsonb_build_object('model_id', v_id, 'duplicate', true); END IF;
  IF v_status = 'champion' THEN
    UPDATE public.ml_models SET status = 'retired', retired_at = now()
     WHERE seller_id = v_seller AND model_key = p ->> 'model_key' AND status = 'champion';
  END IF;
  INSERT INTO public.ml_models (seller_id, model_key, version, status, algorithm, target_definition, horizon_days, features,
    coefficients, training, metrics, score_deciles, decision_reason, promoted_at)
  VALUES (v_seller, p ->> 'model_key', p ->> 'version', v_status, p ->> 'algorithm', p ->> 'target_definition',
          (p ->> 'horizon_days')::integer, p -> 'features', nullif(p -> 'coefficients', 'null'::jsonb), p -> 'training', p -> 'metrics',
          nullif(p -> 'score_deciles', 'null'::jsonb), p ->> 'decision_reason', CASE WHEN v_status = 'champion' THEN now() END)
  RETURNING id INTO v_id;
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, duration_ms, rows, detail)
  VALUES (v_seller, p ->> 'model_key', 'train', (p ->> 'as_of')::date, v_id, (p ->> 'duration_ms')::integer,
          coalesce((p -> 'training' ->> 'rows')::integer, 0), jsonb_build_object('status', v_status, 'reason', p ->> 'decision_reason'));
  RETURN jsonb_build_object('model_id', v_id, 'status', v_status, 'duplicate', false);
END
$$;

CREATE FUNCTION public.ml_score_churn(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

/** The current champion's features and coefficients (the trainer compares challengers with it). Worker only. */
CREATE FUNCTION public.ml_champion(p_model_key text)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object('id', id, 'version', version, 'features', features, 'coefficients', coefficients)
  FROM public.ml_models WHERE seller_id = app.require_seller() AND model_key = p_model_key AND status = 'champion'
$$;

/** Live check: predictions made `horizon` days before as_of against what happened since. */
CREATE FUNCTION public.ml_evaluate_churn(p_as_of date)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;

REVOKE ALL ON FUNCTION public.ml_champion(text), public.ml_churn_dataset(date, integer, integer), public.ml_register_model(jsonb),
  public.ml_score_churn(date), public.ml_evaluate_churn(date) FROM PUBLIC;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.ml_churn_dataset(date, integer, integer) OWNER TO app_definer;
ALTER FUNCTION public.ml_register_model(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.ml_champion(text) OWNER TO app_definer;
ALTER FUNCTION public.ml_score_churn(date) OWNER TO app_definer;
ALTER FUNCTION public.ml_evaluate_churn(date) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
GRANT EXECUTE ON FUNCTION public.ml_champion(text), public.ml_churn_dataset(date, integer, integer), public.ml_register_model(jsonb),
  public.ml_score_churn(date), public.ml_evaluate_churn(date) TO app_worker;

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


-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.ml_models) OR EXISTS (SELECT 1 FROM public.ml_predictions))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0032: models or predictions exist (model history; use --allow-data-loss after exporting)';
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
      'forecast_error', app.kpi_na('|expected − actual next purchase|', 'needs a history of stored forecasts')),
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
      'model_latency', app.kpi_na('time to produce a prediction', 'not instrumented yet'),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;


DROP FUNCTION IF EXISTS public.ml_evaluate_churn(date);
DROP FUNCTION IF EXISTS public.ml_score_churn(date);
DROP FUNCTION IF EXISTS public.ml_register_model(jsonb);
DROP FUNCTION IF EXISTS public.ml_champion(text);
DROP FUNCTION IF EXISTS public.ml_churn_dataset(date, integer, integer);
DROP FUNCTION IF EXISTS app.churn_feature_vector(integer, integer, integer, numeric, numeric, numeric, numeric, numeric);
DROP TABLE IF EXISTS public.ml_runs;
DROP TABLE IF EXISTS public.ml_predictions;
DROP TABLE IF EXISTS public.ml_models;
