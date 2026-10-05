-- =============================================================================
-- 20261005000014_customer_erasure
-- Review F12 (erasure part) / CLAUDE.md §9: "deleting customer data must be
-- applied everywhere immediately".
--
-- Erasure = irreversible ANONYMISATION, not row deletion: invoices are
-- financial records that must be kept, and RFM / market basket / campaign
-- measurement are computed from them. The customer row stays as a
-- pseudonymous key; every directly identifying field is removed.
--
-- public.erase_customer(customer, reason)   owner only, reason required
--   * first_name, last_name, phone, email, birth_date, city -> NULL
--   * code -> 'erased-' + 12 hex chars of md5(id) (unique, not reversible)
--   * marketing_consent -> false, archived_for_marketing -> true (one-way, 0009)
--   * every queued/sending message to the customer -> suppressed ('erased')
--   * audit_log entry 'customer.erased' with the reason only (no PII)
--   * idempotent: erasing twice returns already_erased
-- Guards (trigger on customers):
--   * erased_at / erased_by can only be set by erase_customer
--   * after erasure, no identifying field can ever be filled again
-- Kept on purpose: consent_events (legal proof of consent; contains no
-- contact data), invoices, analytics snapshots (no PII by design, 0011).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.customers
  ADD COLUMN erased_at timestamptz,
  ADD COLUMN erased_by uuid;

CREATE FUNCTION app.guard_customer_erasure() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  -- Both conditions: the flag is set inside erase_customer(), and that function
  -- runs as app_definer. A client that sets the GUC itself is still refused.
  v_erasing boolean := coalesce(current_setting('app.erasing', true), '') = 'on'
                       AND current_user = 'app_definer';
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF (NEW.erased_at IS NOT NULL OR NEW.erased_by IS NOT NULL) THEN
      RAISE EXCEPTION 'erased_at can only be set by erase_customer()' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF (NEW.erased_at IS DISTINCT FROM OLD.erased_at OR NEW.erased_by IS DISTINCT FROM OLD.erased_by)
     AND NOT v_erasing THEN
    RAISE EXCEPTION 'erased_at can only be set by erase_customer()' USING ERRCODE = '42501';
  END IF;

  IF OLD.erased_at IS NOT NULL AND (
       NEW.first_name IS NOT NULL OR NEW.last_name IS NOT NULL OR NEW.phone IS NOT NULL OR
       NEW.email IS NOT NULL OR NEW.birth_date IS NOT NULL OR NEW.city IS NOT NULL OR
       NEW.code IS DISTINCT FROM OLD.code OR NEW.erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer % was erased; identifying data cannot be restored', OLD.id USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.guard_customer_erasure() FROM PUBLIC;
CREATE TRIGGER customers_guard_erasure BEFORE INSERT OR UPDATE ON public.customers
  FOR EACH ROW EXECUTE FUNCTION app.guard_customer_erasure();

CREATE FUNCTION public.erase_customer(p_customer_id uuid, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller     uuid := app.require_seller();
  v_user       uuid := app.current_user_id();
  v_was_erased timestamptz;
  v_suppressed integer;
  v_at         timestamptz := now();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can erase customer data' USING ERRCODE = '42501';
  END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 5 THEN
    RAISE EXCEPTION 'a reason is required for erasure' USING ERRCODE = '22023';
  END IF;

  SELECT erased_at INTO v_was_erased FROM public.customers
   WHERE seller_id = v_seller AND id = p_customer_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_was_erased IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_erased', 'erased_at', v_was_erased);
  END IF;

  PERFORM set_config('app.erasing', 'on', true);
  PERFORM set_config('app.consent_source', 'system', true);
  PERFORM set_config('app.consent_evidence', 'erasure: ' || left(btrim(p_reason), 200), true);
  UPDATE public.customers
     SET first_name = NULL, last_name = NULL, phone = NULL, email = NULL, birth_date = NULL, city = NULL,
         code = 'erased-' || left(md5(id::text), 12),
         marketing_consent = false, archived_for_marketing = true,
         erased_at = v_at, erased_by = v_user
   WHERE seller_id = v_seller AND id = p_customer_id;
  PERFORM set_config('app.erasing', '', true);
  PERFORM set_config('app.consent_source', '', true);
  PERFORM set_config('app.consent_evidence', '', true);

  UPDATE public.campaign_logs
     SET status = 'suppressed', suppression_reason = 'erased', next_attempt_at = NULL
   WHERE seller_id = v_seller AND customer_id = p_customer_id AND status IN ('queued', 'sending');
  GET DIAGNOSTICS v_suppressed = ROW_COUNT;

  PERFORM app.audit_append(v_seller, 'customer.erased', 'customer', p_customer_id, NULL,
                           jsonb_build_object('reason', left(btrim(p_reason), 200), 'erased_at', v_at,
                                              'pending_messages_suppressed', v_suppressed));

  RETURN jsonb_build_object('status', 'erased', 'erased_at', v_at, 'pending_messages_suppressed', v_suppressed);
END
$$;

GRANT UPDATE (first_name, last_name, phone, email, birth_date, city, code, archived_for_marketing, erased_at, erased_by)
  ON public.customers TO app_definer;
GRANT EXECUTE ON FUNCTION app.audit_append(uuid, text, text, uuid, jsonb, jsonb) TO app_definer;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.erase_customer(uuid, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.erase_customer(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.erase_customer(uuid, text) TO authenticated;

-- +migrate Down

-- Erasure is irreversible by design; rolling back only removes the mechanism.
-- Customers already erased stay anonymised (their identifying fields are gone).
DROP FUNCTION IF EXISTS public.erase_customer(uuid, text);
REVOKE EXECUTE ON FUNCTION app.audit_append(uuid, text, text, uuid, jsonb, jsonb) FROM app_definer;
REVOKE UPDATE (first_name, last_name, phone, email, birth_date, city, code, archived_for_marketing, erased_at, erased_by)
  ON public.customers FROM app_definer;
DROP TRIGGER IF EXISTS customers_guard_erasure ON public.customers;
DROP FUNCTION IF EXISTS app.guard_customer_erasure();
ALTER TABLE public.customers DROP COLUMN IF EXISTS erased_by, DROP COLUMN IF EXISTS erased_at;
