-- =============================================================================
-- 20261005000009_revocation_and_consent
-- Review findings M-02/F11 (revocation) and M-03/F12 (consent history).
--
-- Revocation: for end-user sessions (database role `authenticated`) the tenant
-- and the human role are no longer taken from the token alone. On every query
-- app.current_seller_id() requires an ACTIVE membership of the token's user in
-- the token's seller, and the seller must be active; app.current_seller_role()
-- is read from seller_members. Revoking, demoting or suspending therefore takes
-- effect immediately, not when the token expires.
-- Trusted server roles (app_worker, app_definer — NOLOGIN, only reachable via
-- SET ROLE by the server) keep using the claims they were given. The decision
-- is made on the database role, never on a claim a client could forge.
--
-- Consent: consent_events is an append-only history of every change of
-- marketing_consent / archived_for_marketing (who, source, evidence).
--   * opting out is always allowed and immediate
--   * re-granting consent only via record_consent_opt_in(), by an owner, with
--     written evidence (e.g. a signed form reference) — never by a plain UPDATE
--   * archived_for_marketing is one-way
-- =============================================================================

-- +migrate Up

-- ---------------------------------------------------------------------------
-- Revocation
-- ---------------------------------------------------------------------------
-- Role of the CALLER's own (user, seller) claim pair, NULL when not an active
-- member of an active seller. SECURITY DEFINER so it can read seller_members
-- without recursing into its RLS; it takes no arguments, so it cannot be used
-- to probe other users' memberships.
CREATE FUNCTION app.claimed_membership_role() RETURNS text
LANGUAGE sql STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT sm.role
  FROM public.seller_members sm
  JOIN public.sellers s ON s.id = sm.seller_id AND s.status = 'active'
  WHERE sm.user_id = app.current_user_id()
    AND sm.seller_id = nullif(app.current_claims() ->> 'seller_id', '')::uuid
    AND sm.status = 'active'
$$;
REVOKE ALL ON FUNCTION app.claimed_membership_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.claimed_membership_role() TO authenticated, app_definer, app_worker;

-- Trusted server roles act on the claims they were given.
CREATE FUNCTION app.is_trusted_server_role() RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT coalesce(current_setting('role', true), '') IN ('app_worker', 'app_definer')
$$;
REVOKE ALL ON FUNCTION app.is_trusted_server_role() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.is_trusted_server_role() TO authenticated, app_definer, app_worker;

CREATE OR REPLACE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN app.is_trusted_server_role() THEN nullif(app.current_claims() ->> 'seller_id', '')::uuid
    WHEN app.claimed_membership_role() IS NOT NULL THEN nullif(app.current_claims() ->> 'seller_id', '')::uuid
  END
$$;

CREATE OR REPLACE FUNCTION app.current_seller_role() RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN app.is_trusted_server_role() THEN nullif(app.current_claims() ->> 'seller_role', '')
    ELSE app.claimed_membership_role()
  END
$$;

-- ---------------------------------------------------------------------------
-- Consent history
-- ---------------------------------------------------------------------------
CREATE TABLE public.consent_events (
  id                 uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id          uuid NOT NULL REFERENCES public.sellers (id),
  customer_id        uuid NOT NULL,
  marketing_consent  boolean NOT NULL,
  archived           boolean NOT NULL,
  source             text NOT NULL CHECK (source IN ('import', 'staff', 'owner_evidence', 'opt_out_link', 'system')),
  evidence           text,
  actor              uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT consent_events_customer_fk FOREIGN KEY (seller_id, customer_id)
    REFERENCES public.customers (seller_id, id),
  CONSTRAINT consent_events_evidence_for_opt_in CHECK (source <> 'owner_evidence' OR length(btrim(evidence)) >= 5)
);
CREATE INDEX idx_consent_events_seller_customer_created ON public.consent_events (seller_id, customer_id, created_at);
ALTER TABLE public.consent_events ENABLE ROW LEVEL SECURITY;
-- Append-only: tenants may read their history; nobody gets UPDATE/DELETE.
CREATE POLICY consent_events_tenant_select ON public.consent_events FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.consent_events FROM anon, authenticated;
GRANT SELECT ON public.consent_events TO authenticated;

-- BEFORE: opting out is free; re-granting needs the evidence path; archive is one-way.
CREATE FUNCTION app.guard_customer_consent() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.archived_for_marketing AND NOT NEW.archived_for_marketing THEN
    RAISE EXCEPTION 'archived_for_marketing is one-way' USING ERRCODE = '42501';
  END IF;
  IF NOT OLD.marketing_consent AND NEW.marketing_consent
     AND coalesce(current_setting('app.consent_source', true), '') <> 'owner_evidence' THEN
    RAISE EXCEPTION 'consent can only be re-granted with evidence via record_consent_opt_in()'
      USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.guard_customer_consent() FROM PUBLIC;
CREATE TRIGGER customers_guard_consent BEFORE UPDATE OF marketing_consent, archived_for_marketing
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.guard_customer_consent();

-- AFTER: append the history row. SECURITY DEFINER (migration owner) because
-- the writers (staff, opt-out link, import) have no INSERT right on the history.
CREATE FUNCTION app.log_consent_event() RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_source text := nullif(current_setting('app.consent_source', true), '');
BEGIN
  IF TG_OP = 'UPDATE'
     AND NEW.marketing_consent IS NOT DISTINCT FROM OLD.marketing_consent
     AND NEW.archived_for_marketing IS NOT DISTINCT FROM OLD.archived_for_marketing THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.consent_events (seller_id, customer_id, marketing_consent, archived, source, evidence, actor)
  VALUES (NEW.seller_id, NEW.id, NEW.marketing_consent, NEW.archived_for_marketing,
          coalesce(v_source, CASE WHEN TG_OP = 'INSERT' THEN 'import' WHEN app.current_user_id() IS NULL THEN 'system' ELSE 'staff' END),
          nullif(current_setting('app.consent_evidence', true), ''),
          app.current_user_id());
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.log_consent_event() FROM PUBLIC;
CREATE TRIGGER customers_log_consent AFTER INSERT OR UPDATE OF marketing_consent, archived_for_marketing
  ON public.customers FOR EACH ROW EXECUTE FUNCTION app.log_consent_event();

-- Re-granting consent: owner only, with written evidence, recorded in history.
CREATE FUNCTION public.record_consent_opt_in(p_customer_id uuid, p_evidence text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_rows   integer;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can record a renewed consent' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(coalesce(p_evidence, ''))) < 5 THEN
    RAISE EXCEPTION 'a written evidence reference is required' USING ERRCODE = '22023';
  END IF;
  PERFORM set_config('app.consent_source', 'owner_evidence', true);
  PERFORM set_config('app.consent_evidence', p_evidence, true);
  UPDATE public.customers SET marketing_consent = true
   WHERE seller_id = v_seller AND id = p_customer_id AND NOT archived_for_marketing;
  GET DIAGNOSTICS v_rows = ROW_COUNT;      -- before PERFORM, which resets FOUND
  PERFORM set_config('app.consent_source', '', true);
  PERFORM set_config('app.consent_evidence', '', true);
  IF v_rows = 0 THEN
    RAISE EXCEPTION 'customer not found or archived' USING ERRCODE = 'P0002';
  END IF;
END
$$;
GRANT UPDATE (marketing_consent) ON public.customers TO app_definer;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.record_consent_opt_in(uuid, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.record_consent_opt_in(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_consent_opt_in(uuid, text) TO authenticated;

-- Opt-out link: record its source and evidence in the history.
CREATE OR REPLACE FUNCTION public.opt_out_by_log(p_log_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  l          public.campaign_logs%ROWTYPE;
  v_seller   text;
  v_pending  integer;
BEGIN
  SELECT * INTO l FROM public.campaign_logs WHERE id = p_log_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002';
  END IF;

  PERFORM set_config('app.consent_source', 'opt_out_link', true);
  PERFORM set_config('app.consent_evidence', 'unsubscribe link of message ' || l.id, true);
  UPDATE public.customers SET marketing_consent = false
   WHERE seller_id = l.seller_id AND id = l.customer_id;

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = l.seller_id AND customer_id = l.customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_pending = ROW_COUNT;

  SELECT name INTO v_seller FROM public.sellers WHERE id = l.seller_id;
  RETURN jsonb_build_object('seller', v_seller, 'pending_suppressed', v_pending);
END
$$;

-- Baseline history for customers that existed before this migration.
INSERT INTO public.consent_events (seller_id, customer_id, marketing_consent, archived, source, evidence)
SELECT seller_id, id, marketing_consent, archived_for_marketing, 'system', 'baseline at migration 0009'
FROM public.customers;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.opt_out_by_log(p_log_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  l          public.campaign_logs%ROWTYPE;
  v_seller   text;
  v_pending  integer;
BEGIN
  SELECT * INTO l FROM public.campaign_logs WHERE id = p_log_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002';
  END IF;

  UPDATE public.customers SET marketing_consent = false
   WHERE seller_id = l.seller_id AND id = l.customer_id;

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = l.seller_id AND customer_id = l.customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_pending = ROW_COUNT;

  SELECT name INTO v_seller FROM public.sellers WHERE id = l.seller_id;
  RETURN jsonb_build_object('seller', v_seller, 'pending_suppressed', v_pending);
END
$$;

DROP FUNCTION IF EXISTS public.record_consent_opt_in(uuid, text);
REVOKE UPDATE (marketing_consent) ON public.customers FROM app_definer;
DROP TRIGGER IF EXISTS customers_log_consent ON public.customers;
DROP TRIGGER IF EXISTS customers_guard_consent ON public.customers;
DROP FUNCTION IF EXISTS app.log_consent_event();
DROP FUNCTION IF EXISTS app.guard_customer_consent();
DROP POLICY IF EXISTS consent_events_tenant_select ON public.consent_events;
DROP TABLE IF EXISTS public.consent_events;

CREATE OR REPLACE FUNCTION app.current_seller_id() RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(app.current_claims() ->> 'seller_id', '')::uuid
$$;

CREATE OR REPLACE FUNCTION app.current_seller_role() RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT nullif(app.current_claims() ->> 'seller_role', '')
$$;

DROP FUNCTION IF EXISTS app.is_trusted_server_role();
DROP FUNCTION IF EXISTS app.claimed_membership_role();
