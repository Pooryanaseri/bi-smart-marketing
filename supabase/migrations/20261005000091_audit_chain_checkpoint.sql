-- =============================================================================
-- 20261005000091_audit_chain_checkpoint
-- The dashboard verified the store's whole audit hash chain on every view:
-- every row ever written, rehashed (431k rows on the large test store: 9 s per
-- view, the slowest part of the dashboard). The chain only grows, so every
-- store's dashboard got slower each day.
-- - audit_chain_checkpoints: one row per store, written each night by
--   public.checkpoint_audit_chain() (worker only): the whole chain verified,
--   the result kept (ok, first broken row, rows) and the last row it reached.
-- - verify_audit_chain() checks the rows after that checkpoint, chained to its
--   hash, and reports the night's full result with them: a row changed after
--   the checkpoint shows at once, an older one at the next night's full check.
--   Without a checkpoint (a new store, before its first night) it checks the
--   whole chain, exactly as before.
-- - The nightly chain ends with scripts/jobs/audit-checkpoint.mjs.
-- Down: the full check on every view again; the checkpoints are dropped (they
-- are recomputed from the log, no data is lost).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- 1. the night's full verification of each store's chain: readable by the owner (like the log), written only by
--    checkpoint_audit_chain (app_definer, scoped by RLS to the seller of the claim)
CREATE TABLE public.audit_chain_checkpoints (
  seller_id        uuid PRIMARY KEY REFERENCES public.sellers (id),
  verified_seq     bigint NOT NULL,
  verified_hash    text NOT NULL,
  rows             bigint NOT NULL,
  ok               boolean NOT NULL,
  first_broken_seq bigint,
  checked_at       timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX idx_audit_chain_checkpoints_seller_checked ON public.audit_chain_checkpoints (seller_id, checked_at);
ALTER TABLE public.audit_chain_checkpoints ENABLE ROW LEVEL SECURITY;
CREATE POLICY audit_chain_checkpoints_owner_select ON public.audit_chain_checkpoints FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY audit_chain_checkpoints_definer_tenant ON public.audit_chain_checkpoints FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.audit_chain_checkpoints FROM anon, authenticated;
GRANT SELECT ON public.audit_chain_checkpoints TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.audit_chain_checkpoints TO app_definer;

-- the workflow role reads the log of the claim's own store (to verify it); it still cannot write it (triggers do)
CREATE POLICY audit_log_definer_select ON public.audit_log FOR SELECT TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()));
GRANT SELECT ON public.audit_log TO app_definer;
GRANT EXECUTE ON FUNCTION app.audit_hash(text, bigint, text, text, uuid, uuid, text, jsonb, jsonb, timestamptz) TO app_definer;

-- 2. the store's whole chain, verified and kept: the worker's nightly step, as app_definer (RLS: the claim's store only)
CREATE OR REPLACE FUNCTION public.checkpoint_audit_chain()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  r        record;
BEGIN
  WITH ordered AS (
    SELECT a.*, lag(a.hash) OVER (ORDER BY a.seq) AS expected_prev, lag(a.seq) OVER (ORDER BY a.seq) AS prev_seq
    FROM public.audit_log a WHERE a.seller_id = v_seller
  ), checked AS (
    SELECT o.seq, o.hash,
           (o.prev_hash IS NOT DISTINCT FROM o.expected_prev)
           AND o.seq = coalesce(o.prev_seq, 0) + 1
           AND o.hash = app.audit_hash(o.prev_hash, o.seq, o.action, o.entity, o.entity_id, o.actor, o.actor_role,
                                       o.before, o.after, o.created_at) AS ok
    FROM ordered o
  )
  SELECT count(*) AS n, coalesce(bool_and(c.ok), true) AS ok, min(c.seq) FILTER (WHERE NOT c.ok) AS first_broken,
         max(c.seq) AS last_seq, (array_agg(c.hash ORDER BY c.seq DESC))[1] AS last_hash
    INTO r FROM checked c;
  IF r.n = 0 THEN
    RETURN jsonb_build_object('rows', 0, 'ok', true, 'first_broken_seq', NULL, 'verified_seq', NULL);
  END IF;
  INSERT INTO public.audit_chain_checkpoints (seller_id, verified_seq, verified_hash, rows, ok, first_broken_seq, checked_at)
  VALUES (v_seller, r.last_seq, r.last_hash, r.n, r.ok, r.first_broken, now())
  ON CONFLICT (seller_id) DO UPDATE
    SET verified_seq = EXCLUDED.verified_seq, verified_hash = EXCLUDED.verified_hash, rows = EXCLUDED.rows,
        ok = EXCLUDED.ok, first_broken_seq = EXCLUDED.first_broken_seq, checked_at = EXCLUDED.checked_at;
  RETURN jsonb_build_object('rows', r.n, 'ok', r.ok, 'first_broken_seq', r.first_broken, 'verified_seq', r.last_seq);
END
$function$;
ALTER FUNCTION public.checkpoint_audit_chain() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.checkpoint_audit_chain() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.checkpoint_audit_chain() TO app_worker;

-- 3. the dashboard's check: the rows after the checkpoint, chained to it, and the night's full result
CREATE OR REPLACE FUNCTION public.verify_audit_chain()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cp AS (
    SELECT c.seller_id, c.verified_seq, c.verified_hash, c.rows, c.ok, c.first_broken_seq, c.checked_at
    FROM public.audit_chain_checkpoints c
  ), ordered AS (
    SELECT a.*,
           CASE WHEN lag(a.seq) OVER w IS NULL THEN cp.verified_hash ELSE lag(a.hash) OVER w END AS expected_prev,
           coalesce(lag(a.seq) OVER w, cp.verified_seq) AS prev_seq
    FROM public.audit_log a LEFT JOIN cp ON cp.seller_id = a.seller_id
    WHERE a.seq > coalesce(cp.verified_seq, 0)
    WINDOW w AS (PARTITION BY a.seller_id ORDER BY a.seq)
  ), checked AS (
    SELECT o.seller_id, o.seq,
           (o.prev_hash IS NOT DISTINCT FROM o.expected_prev)
           AND o.seq = coalesce(o.prev_seq, 0) + 1
           AND o.hash = app.audit_hash(o.prev_hash, o.seq, o.action, o.entity, o.entity_id, o.actor, o.actor_role,
                                       o.before, o.after, o.created_at) AS ok
    FROM ordered o
  )
  SELECT jsonb_build_object(
    'rows', count(*) + (SELECT coalesce(sum(cp.rows), 0) FROM cp),
    'ok', coalesce(bool_and(ok), true) AND (SELECT coalesce(bool_and(cp.ok), true) FROM cp),
    'first_broken_seq', coalesce((SELECT min(cp.first_broken_seq) FROM cp), min(seq) FILTER (WHERE NOT ok)),
    'full_check_at', (SELECT max(cp.checked_at) FROM cp))
  FROM checked
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.verify_audit_chain()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH ordered AS (
    SELECT a.*, lag(a.hash) OVER (PARTITION BY a.seller_id ORDER BY a.seq) AS expected_prev,
           lag(a.seq) OVER (PARTITION BY a.seller_id ORDER BY a.seq) AS prev_seq
    FROM public.audit_log a
  ), checked AS (
    SELECT o.seller_id, o.seq,
           (o.prev_hash IS NOT DISTINCT FROM o.expected_prev)
           AND o.seq = coalesce(o.prev_seq, 0) + 1
           AND o.hash = app.audit_hash(o.prev_hash, o.seq, o.action, o.entity, o.entity_id, o.actor, o.actor_role,
                                       o.before, o.after, o.created_at) AS ok
    FROM ordered o
  )
  SELECT jsonb_build_object(
    'rows', count(*),
    'ok', coalesce(bool_and(ok), true),
    'first_broken_seq', min(seq) FILTER (WHERE NOT ok))
  FROM checked
$function$;
DROP FUNCTION IF EXISTS public.checkpoint_audit_chain();
REVOKE EXECUTE ON FUNCTION app.audit_hash(text, bigint, text, text, uuid, uuid, text, jsonb, jsonb, timestamptz) FROM app_definer;
REVOKE SELECT ON public.audit_log FROM app_definer;
DROP POLICY IF EXISTS audit_log_definer_select ON public.audit_log;
DROP TABLE IF EXISTS public.audit_chain_checkpoints;
