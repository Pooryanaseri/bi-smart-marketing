-- =============================================================================
-- LOCAL-ONLY Supabase compatibility shim. NOT a migration — never run on Supabase.
-- Recreates the pieces of Supabase that our migrations depend on, so plain
-- Postgres behaves the same way:
--   * roles: anon, authenticated, service_role
--   * auth.jwt()  -> jsonb claims of the current request
--   * auth.uid()  -> uuid of the current user (claim "sub")
-- Claims are read from the transaction-local GUC `request.jwt.claims`, exactly
-- like PostgREST/Supabase. Idempotent: safe to run repeatedly.
-- =============================================================================
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
  END IF;
  -- Supabase Auth's internal role; it calls the custom access token hook.
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'supabase_auth_admin') THEN
    CREATE ROLE supabase_auth_admin NOLOGIN NOINHERIT;
  END IF;
END $$;

-- Let the connecting (owner) user switch into the API roles, as Supabase's
-- `authenticator` does.
DO $$
BEGIN
  EXECUTE format('GRANT anon, authenticated, supabase_auth_admin TO %I', current_user);
END $$;

CREATE SCHEMA IF NOT EXISTS auth;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb
LANGUAGE sql STABLE
AS $$
  SELECT coalesce(
    nullif(current_setting('request.jwt.claim', true), ''),
    nullif(current_setting('request.jwt.claims', true), '')
  )::jsonb
$$;

CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid
LANGUAGE sql STABLE
AS $$
  SELECT nullif(auth.jwt() ->> 'sub', '')::uuid
$$;

GRANT EXECUTE ON FUNCTION auth.jwt(), auth.uid() TO anon, authenticated, service_role;
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
