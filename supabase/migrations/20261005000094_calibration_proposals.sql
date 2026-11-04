-- =============================================================================
-- 20261005000094_calibration_proposals
-- The industry preset (0093) is an estimate. Once a store has enough sales,
-- its own data says when its customers really come back and how long its
-- products really sit between two sales.
-- - calibration_proposals: a proposed change to the store's thresholds with
--   its evidence (GR-09). The owner approves (the values are written into
--   analytics_settings, audited) or rejects with a reason; nothing changes by
--   itself (the same pattern as the uplift self-correction, 0039).
-- - public.generate_calibration_proposals(as_of): the worker's nightly step,
--   from valid invoices only (GR-08):
--   * recency: the gaps between a repeat customer's purchase days over two
--     years. Active = within the median gap, at risk = past the 80th
--     percentile, churned = past the 95th (after that, 5% of returns still
--     come). Needs 100 gaps from 30 customers.
--   * dead stock: the gaps between a product's sale days over a year; dead =
--     past the 95th percentile. Needs 100 gaps from 10 products.
--   Proposed only when a value moves by 20% or more; a proposal the owner
--   rejected is not proposed again for 90 days (never repeated blindly);
--   one pending proposal per kind; idempotency_key = kind:as_of (GR-04).
-- - public.decide_calibration(id, approve, note): the owner's decision.
-- Down: the table and both functions are dropped; analytics_settings keep the
-- values the owner approved (they are the owner's settings, audited).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

CREATE TABLE public.calibration_proposals (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id        uuid NOT NULL REFERENCES public.sellers (id),
  kind             text NOT NULL CONSTRAINT calibration_proposals_kind_check CHECK (kind IN ('recency', 'dead_stock')),
  as_of            date NOT NULL,
  current_values   jsonb NOT NULL,
  proposed_values  jsonb NOT NULL,
  evidence         jsonb NOT NULL,
  status           text NOT NULL DEFAULT 'pending'
    CONSTRAINT calibration_proposals_status_check CHECK (status IN ('pending', 'approved', 'rejected', 'superseded')),
  idempotency_key  text NOT NULL,
  decided_by       uuid,
  decided_at       timestamptz,
  decision_note    text CONSTRAINT calibration_proposals_note_check CHECK (char_length(decision_note) <= 500),
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT calibration_proposals_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT calibration_proposals_rejection_reason CHECK (status <> 'rejected' OR decision_note IS NOT NULL)
);
COMMENT ON TABLE public.calibration_proposals IS 'thresholds measured from the store''s own sales, waiting for the owner (0094)';
CREATE UNIQUE INDEX uq_calibration_proposals_pending ON public.calibration_proposals (seller_id, kind) WHERE status = 'pending';
CREATE INDEX idx_calibration_proposals_seller_created ON public.calibration_proposals (seller_id, created_at);
ALTER TABLE public.calibration_proposals ENABLE ROW LEVEL SECURITY;
CREATE POLICY calibration_proposals_tenant_select ON public.calibration_proposals FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY calibration_proposals_definer_tenant ON public.calibration_proposals FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.calibration_proposals FROM anon, authenticated;
GRANT SELECT ON public.calibration_proposals TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.calibration_proposals TO app_definer;
CREATE TRIGGER calibration_proposals_enforce_seller_id BEFORE INSERT OR UPDATE ON public.calibration_proposals
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER calibration_proposals_touch_updated_at BEFORE UPDATE ON public.calibration_proposals
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER calibration_proposals_audit AFTER INSERT OR DELETE OR UPDATE ON public.calibration_proposals
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('calibration_proposals', 'seller_id', 'kind,status,proposed_values,decision_note');

-- the night's measurement, as app_definer (RLS: the claim's store only); worker only
CREATE OR REPLACE FUNCTION public.generate_calibration_proposals(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  s          record;
  g          record;
  v_current  jsonb;
  v_proposed jsonb;
  v_evidence jsonb;
  v_result   jsonb := '{}'::jsonb;
  v_kind     text;
  v_moved    boolean;
BEGIN
  -- the store's thresholds now (column defaults when it has no settings row)
  SELECT coalesce(a.r_recent_days, 45) AS r_recent_days, coalesce(a.r_at_risk_days, 90) AS r_at_risk_days,
         coalesce(a.r_churned_days, 180) AS r_churned_days, coalesce(a.dead_stock_days, 90) AS dead_stock_days
    INTO s FROM (SELECT 1) one LEFT JOIN public.analytics_settings a ON a.seller_id = v_seller;

  FOREACH v_kind IN ARRAY ARRAY['recency', 'dead_stock'] LOOP
    v_proposed := NULL;
    IF v_kind = 'recency' THEN
      -- gaps between a repeat customer's purchase days (several invoices on one day are one visit)
      WITH days AS (
        SELECT DISTINCT i.customer_id, (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date AS d
        FROM public.v_valid_invoices i
        WHERE i.seller_id = v_seller AND i.customer_id IS NOT NULL
          AND i.purchased_at < (p_as_of + 1)::timestamptz AND i.purchased_at >= (p_as_of - 730)::timestamptz
      ), gaps AS (
        SELECT customer_id, d - lag(d) OVER (PARTITION BY customer_id ORDER BY d) AS gap FROM days
      )
      SELECT count(gap)::int AS n, count(DISTINCT customer_id) FILTER (WHERE gap IS NOT NULL)::int AS units,
             percentile_disc(0.5) WITHIN GROUP (ORDER BY gap) AS p50,
             percentile_disc(0.8) WITHIN GROUP (ORDER BY gap) AS p80,
             percentile_disc(0.95) WITHIN GROUP (ORDER BY gap) AS p95,
             (count(*) FILTER (WHERE gap > s.r_churned_days))::numeric / nullif(count(gap), 0) AS beyond_current
        INTO g FROM gaps;
      v_current := jsonb_build_object('r_recent_days', s.r_recent_days, 'r_at_risk_days', s.r_at_risk_days, 'r_churned_days', s.r_churned_days);
      IF g.n >= 100 AND g.units >= 30 THEN
        v_proposed := jsonb_build_object('r_recent_days', greatest(7, g.p50));
        v_proposed := v_proposed || jsonb_build_object('r_at_risk_days', greatest((v_proposed ->> 'r_recent_days')::int, g.p80));
        v_proposed := v_proposed || jsonb_build_object('r_churned_days', least(1095, greatest((v_proposed ->> 'r_at_risk_days')::int + 1, g.p95)));
      END IF;
      v_evidence := jsonb_build_object('basis', 'repeat_purchase_gaps', 'window_days', 730, 'gaps', g.n, 'customers', g.units,
        'p50', g.p50, 'p80', g.p80, 'p95', g.p95, 'share_beyond_current', round(g.beyond_current, 3),
        'min_gaps', 100, 'min_units', 30);
    ELSE
      -- gaps between a product's sale days
      WITH days AS (
        SELECT DISTINCT it.product_id, (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date AS d
        FROM public.v_valid_invoices i
        JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
        WHERE i.seller_id = v_seller AND it.product_id IS NOT NULL AND it.quantity > 0
          AND i.purchased_at < (p_as_of + 1)::timestamptz AND i.purchased_at >= (p_as_of - 365)::timestamptz
      ), gaps AS (
        SELECT product_id, d - lag(d) OVER (PARTITION BY product_id ORDER BY d) AS gap FROM days
      )
      SELECT count(gap)::int AS n, count(DISTINCT product_id) FILTER (WHERE gap IS NOT NULL)::int AS units,
             percentile_disc(0.5) WITHIN GROUP (ORDER BY gap) AS p50,
             NULL::int AS p80,
             percentile_disc(0.95) WITHIN GROUP (ORDER BY gap) AS p95,
             (count(*) FILTER (WHERE gap > s.dead_stock_days))::numeric / nullif(count(gap), 0) AS beyond_current
        INTO g FROM gaps;
      v_current := jsonb_build_object('dead_stock_days', s.dead_stock_days);
      IF g.n >= 100 AND g.units >= 10 THEN
        v_proposed := jsonb_build_object('dead_stock_days', least(730, greatest(7, g.p95)));
      END IF;
      v_evidence := jsonb_build_object('basis', 'product_sale_gaps', 'window_days', 365, 'gaps', g.n, 'products', g.units,
        'p50', g.p50, 'p95', g.p95, 'share_beyond_current', round(g.beyond_current, 3), 'min_gaps', 100, 'min_units', 10);
    END IF;

    -- worth the owner's time: some value moves by 20% or more
    v_moved := v_proposed IS NOT NULL AND EXISTS (
      SELECT 1 FROM jsonb_each_text(v_proposed) p
      WHERE abs(p.value::numeric - (v_current ->> p.key)::numeric) >= 0.2 * (v_current ->> p.key)::numeric);

    IF NOT v_moved THEN
      -- the data no longer supports a pending proposal (or the owner set the values meanwhile)
      UPDATE public.calibration_proposals SET status = 'superseded'
       WHERE seller_id = v_seller AND kind = v_kind AND status = 'pending';
      v_result := v_result || jsonb_build_object(v_kind, CASE WHEN v_proposed IS NULL THEN 'not_enough_data' ELSE 'no_change' END);
    ELSIF EXISTS (SELECT 1 FROM public.calibration_proposals c WHERE c.seller_id = v_seller AND c.kind = v_kind
                   AND c.status = 'pending' AND c.proposed_values = v_proposed AND c.current_values = v_current) THEN
      v_result := v_result || jsonb_build_object(v_kind, 'pending');
    ELSIF EXISTS (SELECT 1 FROM public.calibration_proposals c WHERE c.seller_id = v_seller AND c.kind = v_kind
                   AND c.status = 'rejected' AND c.proposed_values = v_proposed AND c.decided_at > now() - interval '90 days') THEN
      v_result := v_result || jsonb_build_object(v_kind, 'rejected_recently');
    ELSE
      UPDATE public.calibration_proposals SET status = 'superseded'
       WHERE seller_id = v_seller AND kind = v_kind AND status = 'pending';
      INSERT INTO public.calibration_proposals (seller_id, kind, as_of, current_values, proposed_values, evidence, idempotency_key)
      VALUES (v_seller, v_kind, p_as_of, v_current, v_proposed, v_evidence, v_kind || ':' || p_as_of)
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
      v_result := v_result || jsonb_build_object(v_kind, 'proposed');
    END IF;
  END LOOP;
  RETURN v_result;
END
$function$;
ALTER FUNCTION public.generate_calibration_proposals(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.generate_calibration_proposals(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.generate_calibration_proposals(date) TO app_worker;

-- the owner's decision: approved values are written into analytics_settings (audited); a rejection needs a reason
CREATE OR REPLACE FUNCTION public.decide_calibration(p_id uuid, p_approve boolean, p_note text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  c        public.calibration_proposals%ROWTYPE;
  v_note   text := nullif(btrim(p_note), '');
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner decides on a threshold change' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO c FROM public.calibration_proposals WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'calibration proposal not found' USING ERRCODE = 'P0002'; END IF;
  IF c.status <> 'pending' THEN
    RAISE EXCEPTION 'این پیشنهاد قبلاً بررسی شده یا پیشنهاد تازه‌تری جای آن را گرفته است.' USING ERRCODE = 'P0001';
  END IF;
  IF NOT p_approve AND v_note IS NULL THEN
    RAISE EXCEPTION 'رد پیشنهاد دلیل لازم دارد.' USING ERRCODE = 'P0001';
  END IF;
  IF p_approve THEN
    INSERT INTO public.analytics_settings (seller_id) VALUES (v_seller) ON CONFLICT (seller_id) DO NOTHING;
    IF c.kind = 'recency' THEN
      UPDATE public.analytics_settings
         SET r_recent_days = (c.proposed_values ->> 'r_recent_days')::int,
             r_at_risk_days = (c.proposed_values ->> 'r_at_risk_days')::int,
             r_churned_days = (c.proposed_values ->> 'r_churned_days')::int
       WHERE seller_id = v_seller;
    ELSE
      UPDATE public.analytics_settings SET dead_stock_days = (c.proposed_values ->> 'dead_stock_days')::int
       WHERE seller_id = v_seller;
    END IF;
  END IF;
  UPDATE public.calibration_proposals
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
         decided_by = app.current_user_id(), decided_at = now(), decision_note = v_note
   WHERE id = c.id;
  RETURN jsonb_build_object('id', c.id, 'status', CASE WHEN p_approve THEN 'approved' ELSE 'rejected' END,
                            'applied', CASE WHEN p_approve THEN c.proposed_values END);
END
$function$;
ALTER FUNCTION public.decide_calibration(uuid, boolean, text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.decide_calibration(uuid, boolean, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.decide_calibration(uuid, boolean, text) TO authenticated;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.decide_calibration(uuid, boolean, text);
DROP FUNCTION IF EXISTS public.generate_calibration_proposals(date);
DROP TABLE IF EXISTS public.calibration_proposals;
