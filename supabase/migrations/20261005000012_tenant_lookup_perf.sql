-- =============================================================================
-- 20261005000012_tenant_lookup_perf
-- Performance fix found while benchmarking 0011: since 0009 the per-row
-- trigger app.enforce_seller_id() called app.current_seller_id(), i.e. a
-- membership lookup FOR EVERY INSERTED ROW (~0.2-0.3 ms each; minutes for a
-- 300k-row ingestion), even when the session had no seller claim at all.
--
--  * enforce_seller_id now uses the raw claimed seller (cheap). Security is
--    unchanged: every tenant policy's WITH CHECK still compares seller_id with
--    (SELECT app.current_seller_id()), which verifies the active membership
--    once per statement; a non-member's insert is still rejected (42501).
--  * app.current_seller_id() returns NULL immediately when there is no claim.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION app.raw_claimed_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(app.current_claims() ->> 'seller_id', '')::uuid
$$;
REVOKE ALL ON FUNCTION app.raw_claimed_seller_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.raw_claimed_seller_id() TO authenticated, app_definer, app_worker;

CREATE OR REPLACE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN x.claimed IS NULL THEN NULL
    WHEN app.is_trusted_server_role() THEN x.claimed
    WHEN app.claimed_membership_role() IS NOT NULL THEN x.claimed
  END
  FROM (SELECT app.raw_claimed_seller_id() AS claimed) x
$$;

CREATE OR REPLACE FUNCTION app.enforce_seller_id() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  -- Raw claim, no membership lookup per row: RLS WITH CHECK verifies the
  -- membership once per statement (InitPlan) for every non-owner writer.
  claim uuid := app.raw_claimed_seller_id();
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF claim IS NOT NULL THEN
      NEW.seller_id := claim;
    END IF;
    IF NEW.seller_id IS NULL THEN
      RAISE EXCEPTION 'seller_id could not be resolved from JWT claims'
        USING ERRCODE = '42501';
    END IF;
  ELSIF TG_OP = 'UPDATE' AND NEW.seller_id IS DISTINCT FROM OLD.seller_id THEN
    RAISE EXCEPTION 'seller_id is immutable' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.enforce_seller_id() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  claim uuid := app.current_seller_id();
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF claim IS NOT NULL THEN
      NEW.seller_id := claim;
    END IF;
    IF NEW.seller_id IS NULL THEN
      RAISE EXCEPTION 'seller_id could not be resolved from JWT claims'
        USING ERRCODE = '42501';
    END IF;
  ELSIF TG_OP = 'UPDATE' AND NEW.seller_id IS DISTINCT FROM OLD.seller_id THEN
    RAISE EXCEPTION 'seller_id is immutable' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;

CREATE OR REPLACE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN app.is_trusted_server_role() THEN nullif(app.current_claims() ->> 'seller_id', '')::uuid
    WHEN app.claimed_membership_role() IS NOT NULL THEN nullif(app.current_claims() ->> 'seller_id', '')::uuid
  END
$$;

DROP FUNCTION IF EXISTS app.raw_claimed_seller_id();
