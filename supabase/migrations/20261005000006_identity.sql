-- =============================================================================
-- 20261005000006_identity
-- Who belongs to which seller, and how the tenant gets into the JWT.
--
-- seller_members maps an auth user to a seller with a human role
-- ('owner' may approve campaigns — GR-07; 'staff' may not).
--
-- custom_access_token_hook(event) follows Supabase's "Custom Access Token
-- Hook" contract: Supabase Auth calls it when it mints a token and we add
--   seller_id   — the member's seller (default membership first)
--   seller_role — owner | staff
-- so app.current_seller_id() and every RLS policy see a server-decided
-- tenant. Values a client may edit (user_metadata) are never read.
--
-- Design note: Supabase's docs grant supabase_auth_admin a USING (true)
-- policy to read the membership table. CLAUDE.md §13 forbids USING (true),
-- so instead the hook is SECURITY DEFINER with a fixed search_path, reads
-- exactly one user's rows, and only supabase_auth_admin may execute it.
--
-- Enable on Supabase: Dashboard → Authentication → Hooks → Custom Access
-- Token → public.custom_access_token_hook.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.seller_members (
  id         uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  user_id    uuid NOT NULL,   -- auth.users.id (no FK: auth schema is managed by Supabase)
  role       text NOT NULL CHECK (role IN ('owner', 'staff')),
  status     text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'revoked')),
  is_default boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT seller_members_seller_user_key UNIQUE (seller_id, user_id)
);
-- At most one default membership per user decides the tenant in the token.
CREATE UNIQUE INDEX seller_members_one_default_per_user
  ON public.seller_members (user_id) WHERE is_default AND status = 'active';
CREATE INDEX idx_seller_members_seller_created ON public.seller_members (seller_id, created_at);
CREATE INDEX idx_seller_members_user ON public.seller_members (user_id, status);

ALTER TABLE public.seller_members ENABLE ROW LEVEL SECURITY;
-- Members can see their colleagues; membership changes are a platform operation.
CREATE POLICY seller_members_tenant_select ON public.seller_members FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.seller_members FROM anon;
GRANT SELECT ON public.seller_members TO authenticated;

CREATE FUNCTION public.custom_access_token_hook(event jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_claims jsonb := coalesce(event -> 'claims', '{}'::jsonb);
  v_user   uuid;
  m        record;
BEGIN
  BEGIN
    v_user := (event ->> 'user_id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    v_user := NULL;
  END;

  SELECT sm.seller_id, sm.role INTO m
  FROM public.seller_members sm
  JOIN public.sellers s ON s.id = sm.seller_id AND s.status = 'active'
  WHERE sm.user_id = v_user AND sm.status = 'active'
  ORDER BY sm.is_default DESC, sm.created_at
  LIMIT 1;

  IF FOUND THEN
    v_claims := v_claims || jsonb_build_object('seller_id', m.seller_id, 'seller_role', m.role);
  ELSE
    -- No active membership: the token carries no tenant, so RLS shows nothing.
    v_claims := v_claims - 'seller_id' - 'seller_role';
  END IF;

  RETURN jsonb_set(event, '{claims}', v_claims);
END
$$;

REVOKE ALL ON FUNCTION public.custom_access_token_hook(jsonb) FROM PUBLIC, anon, authenticated;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_auth_admin') THEN
    GRANT USAGE ON SCHEMA public TO supabase_auth_admin;
    GRANT EXECUTE ON FUNCTION public.custom_access_token_hook(jsonb) TO supabase_auth_admin;
  END IF;
END $$;

-- +migrate Down

-- Rollback plan: FIRST disable the hook in Supabase (Authentication → Hooks).
-- If Auth still calls a dropped hook, every sign-in fails.
DROP FUNCTION IF EXISTS public.custom_access_token_hook(jsonb);
DROP POLICY IF EXISTS seller_members_tenant_select ON public.seller_members;
DROP TABLE IF EXISTS public.seller_members;
