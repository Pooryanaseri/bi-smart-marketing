-- =============================================================================
-- 20261005000156_demo_stores
-- «ورود نمایشی»: one tap into a sample store for presenting the app, without
-- a phone code or an email, on a deployment the operator opened for it
-- (DEMO_ACCESS_CODE; the app checks the code). It reaches only stores marked
-- as samples: a real store can never be entered this way.
-- - sellers.is_demo: a sample store (scripts/seed.mjs marks its stores).
-- - public.demo_login_claims(user): the token claims of a member of an
--   active sample store (the custom access token hook's, as at a real login),
--   NULL for anyone else. app_public_actions only (before any claim exists).
-- Down: drops the function and the column.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.sellers ADD COLUMN is_demo boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN public.sellers.is_demo IS 'a sample store for presenting the app; only these are reachable by the demo login (0156)';

CREATE OR REPLACE FUNCTION public.demo_login_claims(p_user uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT app.local_claims(p_user)
   WHERE EXISTS (SELECT 1 FROM public.seller_members m JOIN public.sellers s ON s.id = m.seller_id
                  WHERE m.user_id = p_user AND s.is_demo AND s.status = 'active')
     -- the claims must name a sample store too (a user in a real store as well never gets that one)
     AND (SELECT s.is_demo FROM public.sellers s WHERE s.id = (app.local_claims(p_user) ->> 'seller_id')::uuid)
$function$;
REVOKE ALL ON FUNCTION public.demo_login_claims(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.demo_login_claims(uuid) TO app_public_actions;

-- +migrate Down

DROP FUNCTION IF EXISTS public.demo_login_claims(uuid);
ALTER TABLE public.sellers DROP COLUMN IF EXISTS is_demo;
