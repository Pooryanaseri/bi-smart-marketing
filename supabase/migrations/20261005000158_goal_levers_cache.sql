-- =============================================================================
-- 20261005000158_goal_levers_cache
-- The home page's goal card took 1.6-2.7 s on a store with 20k customers and
-- 150k invoices a year, nearly all of it public.goal_levers (what each tool of
-- the app can add this month): measured with every snapshot fresh. The levers
-- change little within a day, and a store without a nightly worker (a plain
-- Vercel deployment) has no snapshot at all, so they are kept on first read:
-- - goal_levers_cache: per store, role and analysis date, the levers and when
--   they were computed. RLS: a member reads the store's rows; only
--   app.goal_levers_keep (SECURITY DEFINER, app_definer) writes.
-- - public.goal_plan: the levers from the cache when computed in the last 30
--   minutes for this store, role and date; otherwise computed as before (as the
--   caller, under the caller's RLS) and kept. Same result; VOLATILE now (it may
--   write the cache).
-- Down: the 0141 goal_plan; the table and the function dropped (a cache only).
-- =============================================================================

-- +migrate Up

GRANT CREATE ON SCHEMA public TO app_definer;
GRANT CREATE ON SCHEMA app TO app_definer;

CREATE TABLE public.goal_levers_cache (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  role        text NOT NULL CONSTRAINT goal_levers_cache_role_check CHECK (role IN ('owner', 'staff')),
  as_of       date NOT NULL,
  levers      jsonb NOT NULL,
  computed_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, role, as_of)
);
CREATE INDEX idx_goal_levers_cache_seller_computed ON public.goal_levers_cache (seller_id, computed_at);
ALTER TABLE public.goal_levers_cache ENABLE ROW LEVEL SECURITY;
CREATE POLICY goal_levers_cache_tenant_select ON public.goal_levers_cache FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY goal_levers_cache_definer_tenant ON public.goal_levers_cache FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.goal_levers_cache FROM anon, authenticated;
GRANT SELECT ON public.goal_levers_cache TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.goal_levers_cache TO app_definer;
COMMENT ON TABLE public.goal_levers_cache IS 'goal_levers kept for 30 minutes per store, role and date (0158); a cache, recomputed when stale';

-- keep the caller's levers for the store and role in the claims (the values were computed by the caller, under its RLS)
CREATE OR REPLACE FUNCTION app.goal_levers_keep(p_as_of date, p_levers jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_role text := CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END;
BEGIN
  INSERT INTO public.goal_levers_cache (seller_id, role, as_of, levers, computed_at) VALUES (v_seller, v_role, p_as_of, p_levers, now())
  ON CONFLICT (seller_id, role, as_of) DO UPDATE SET levers = EXCLUDED.levers, computed_at = EXCLUDED.computed_at;
  DELETE FROM public.goal_levers_cache WHERE seller_id = v_seller AND as_of < p_as_of - 2;
END
$function$;
ALTER FUNCTION app.goal_levers_keep(date, jsonb) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.goal_levers_keep(date, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION app.goal_levers_keep(date, jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.goal_plan(p_as_of date, p_periods jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SET search_path TO ''
AS $function$
DECLARE v_levers jsonb; v_out jsonb := '[]';  x jsonb;
BEGIN
  IF jsonb_typeof(p_periods) <> 'array' OR jsonb_array_length(p_periods) > 4 THEN RAISE EXCEPTION 'invalid periods' USING ERRCODE = '22023'; END IF;
  SELECT c.levers INTO v_levers FROM public.goal_levers_cache c
   WHERE c.as_of = p_as_of AND c.role = CASE WHEN app.current_seller_role() = 'owner' THEN 'owner' ELSE 'staff' END
     AND c.computed_at > now() - interval '30 minutes';
  IF v_levers IS NULL THEN
    v_levers := public.goal_levers(p_as_of);
    PERFORM app.goal_levers_keep(p_as_of, v_levers);
  END IF;
  FOR x IN SELECT * FROM jsonb_array_elements(p_periods) LOOP
    v_out := v_out || jsonb_build_array(public.goal_period_status((x ->> 'horizon')::integer, (x ->> 'start')::date, (x ->> 'end')::date, p_as_of, v_levers));
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'periods', v_out);
END
$function$;

REVOKE CREATE ON SCHEMA app FROM app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.goal_plan(p_as_of date, p_periods jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_levers jsonb; v_out jsonb := '[]';  x jsonb;
BEGIN
  IF jsonb_typeof(p_periods) <> 'array' OR jsonb_array_length(p_periods) > 4 THEN RAISE EXCEPTION 'invalid periods' USING ERRCODE = '22023'; END IF;
  v_levers := public.goal_levers(p_as_of);
  FOR x IN SELECT * FROM jsonb_array_elements(p_periods) LOOP
    v_out := v_out || jsonb_build_array(public.goal_period_status((x ->> 'horizon')::integer, (x ->> 'start')::date, (x ->> 'end')::date, p_as_of, v_levers));
  END LOOP;
  RETURN jsonb_build_object('as_of', p_as_of, 'periods', v_out);
END
$function$;
DROP FUNCTION IF EXISTS app.goal_levers_keep(date, jsonb);
DROP TABLE IF EXISTS public.goal_levers_cache;
