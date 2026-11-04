-- =============================================================================
-- 20261005000015_least_privilege_logins
-- Review M-05: the app and the jobs connected as a superuser. Every query
-- already ran under SET LOCAL ROLE, but a bug or an injected statement before
-- that point would have had full rights.
--
-- Two login roles that own nothing and hold no table privileges:
--   app_runtime  web app. NOINHERIT member of authenticated and
--                app_public_actions: it can only SET ROLE to them; on its own
--                it cannot read or write a single table.
--   app_jobs     background jobs. NOINHERIT member of app_worker only.
-- Neither can become app_definer, supabase_auth_admin or the migration owner.
--
-- Passwords are NOT set here (no secrets in the repo): run
-- `npm run db:login-roles` with APP_RUNTIME_DB_PASSWORD / APP_JOBS_DB_PASSWORD,
-- or set them in the Supabase SQL editor. Until then the roles cannot log in.
--
-- public.job_active_sellers(): the list of active sellers a job iterates over
-- (id, name only); executable by app_worker only.
--
-- Roles are cluster-wide objects: rolling back this migration in ONE database
-- must not lock out every other database in the cluster (and a dropped role
-- loses its password). So Down only removes this database's function; to
-- retire the logins cluster-wide, after pointing the app back at another login:
--   REVOKE app_worker FROM app_jobs; REVOKE authenticated, app_public_actions FROM app_runtime;
--   DROP ROLE app_jobs; DROP ROLE app_runtime;
-- =============================================================================

-- +migrate Up

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_runtime') THEN
    CREATE ROLE app_runtime LOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_jobs') THEN
    CREATE ROLE app_jobs LOGIN NOINHERIT;
  END IF;
END
$$;
-- Supabase runs migrations as «postgres», which is not a superuser and may not name the SUPERUSER attribute at all
-- (not even NOSUPERUSER): it is set only by a superuser; a role made by anyone else is never a superuser (checked below).
DO $$
DECLARE v_su text := CASE WHEN (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN ' NOSUPERUSER' ELSE '' END;
BEGIN
  EXECUTE 'ALTER ROLE app_runtime LOGIN NOINHERIT' || v_su || ' NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 20';
  EXECUTE 'ALTER ROLE app_jobs    LOGIN NOINHERIT' || v_su || ' NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5';
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname IN ('app_runtime', 'app_jobs') AND rolsuper) THEN
    RAISE EXCEPTION 'app_runtime / app_jobs must not be superusers';
  END IF;
END
$$;

GRANT authenticated, app_public_actions TO app_runtime;
GRANT app_worker TO app_jobs;

CREATE FUNCTION public.job_active_sellers()
RETURNS TABLE (id uuid, name text)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT s.id, s.name FROM public.sellers s WHERE s.status = 'active' ORDER BY s.name
$$;
REVOKE ALL ON FUNCTION public.job_active_sellers() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.job_active_sellers() TO app_worker;

-- +migrate Down

-- Cluster-wide roles are left in place on purpose (see header).
DROP FUNCTION IF EXISTS public.job_active_sellers();
