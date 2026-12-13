-- Only for a fresh, dedicated PostgreSQL database and cluster. Invoked inside a transaction.
CREATE ROLE anon NOLOGIN NOINHERIT;
CREATE ROLE authenticated NOLOGIN NOINHERIT;
-- Compatibility name used by the existing claims hook. No credentials or external service.
CREATE ROLE supabase_auth_admin NOLOGIN NOINHERIT;
GRANT anon, authenticated, supabase_auth_admin TO CURRENT_USER;
CREATE SCHEMA auth;
REVOKE ALL ON SCHEMA auth FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public, auth TO anon, authenticated;
CREATE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT coalesce(nullif(current_setting('request.jwt.claim',true),''),
                 nullif(current_setting('request.jwt.claims',true),''))::jsonb
$$;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT nullif(auth.jwt()->>'sub','')::uuid
$$;
REVOKE ALL ON FUNCTION auth.jwt(), auth.uid() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION auth.jwt(), auth.uid() TO anon,authenticated;
