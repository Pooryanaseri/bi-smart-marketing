-- =============================================================================
-- 20261005000069_accounting_autopilot
-- What the books need every month or every night, done without anyone:
-- - acc_recurring: a fixed expense the owner sets once (rent, salary, internet:
--   amount, day of the Jalali month, paid from an account or owed to a
--   supplier). The worker books it on that day each month (job
--   accounting-autopilot in the nightly chain); key = rule + Jalali month, so a
--   month is booked once, and a booking the owner reverses is not booked again.
--   Books locked for that day: booked on the first open day. A failure is kept
--   on the rule (last_error) and shown to the owner; it never stops the run.
-- - acc_autopilot_retry_imported(): the nightly retry of imported sales that
--   could not be booked (0064) - before, only the owner's button did it.
-- - claim_owner_digest: the morning SMS also counts open cheques due within
--   two days and bookings that failed (app.acc_digest_items).
-- Worker functions accept app_worker only; owner functions the owner only.
-- Down: refused while rules exist (unless --allow-data-loss); entries already
--   booked stay in the journal.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.acc_recurring (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id          uuid NOT NULL REFERENCES public.sellers (id),
  title              text NOT NULL CHECK (length(btrim(title)) BETWEEN 2 AND 80),
  expense_account_id uuid NOT NULL,
  amount             numeric(18, 0) NOT NULL CHECK (amount > 0),
  paid_from          uuid,
  supplier_id        uuid,
  day_of_month       smallint NOT NULL CHECK (day_of_month BETWEEN 1 AND 31),
  starts_on          date NOT NULL,
  active             boolean NOT NULL DEFAULT true,
  last_period        text CHECK (last_period ~ '^[0-9]{4}-[0-9]{2}$'),
  last_entry_id      uuid,
  last_error         text CHECK (length(last_error) <= 200),
  created_by         uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, id),
  CHECK (num_nonnulls(paid_from, supplier_id) = 1),
  FOREIGN KEY (seller_id, expense_account_id) REFERENCES public.acc_accounts (seller_id, id),
  FOREIGN KEY (seller_id, paid_from) REFERENCES public.acc_accounts (seller_id, id),
  FOREIGN KEY (seller_id, supplier_id) REFERENCES public.suppliers (seller_id, id),
  FOREIGN KEY (seller_id, last_entry_id) REFERENCES public.acc_entries (seller_id, id)
);
CREATE INDEX idx_acc_recurring_seller ON public.acc_recurring (seller_id, active);
CREATE INDEX idx_acc_recurring_expense ON public.acc_recurring (seller_id, expense_account_id);
CREATE INDEX idx_acc_recurring_paid_from ON public.acc_recurring (seller_id, paid_from) WHERE paid_from IS NOT NULL;
CREATE INDEX idx_acc_recurring_supplier ON public.acc_recurring (seller_id, supplier_id) WHERE supplier_id IS NOT NULL;
CREATE INDEX idx_acc_recurring_entry ON public.acc_recurring (seller_id, last_entry_id) WHERE last_entry_id IS NOT NULL;
ALTER TABLE public.acc_recurring ENABLE ROW LEVEL SECURITY;
CREATE POLICY acc_recurring_owner_select ON public.acc_recurring FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acc_recurring_definer_tenant ON public.acc_recurring FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER acc_recurring_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_recurring FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.acc_recurring FROM anon, authenticated;
GRANT SELECT ON public.acc_recurring TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.acc_recurring TO app_definer;

CREATE FUNCTION app.acc_require_worker() RETURNS void LANGUAGE plpgsql STABLE SET search_path = '' AS $$
BEGIN
  IF coalesce(current_setting('role', true), '') <> 'app_worker' THEN
    RAISE EXCEPTION 'only the scheduled worker runs this' USING ERRCODE = '42501';
  END IF;
END $$;

-- ---- owner -------------------------------------------------------------------------
/** p: {title, account_id (expense), amount, day (1-31 of the Jalali month), paid_from | supplier_id, starts_on?} */
CREATE FUNCTION public.acc_create_recurring(p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_amt numeric := app.acc_amount(p, 'amount'); v_day integer;
  v_acc uuid; v_from uuid := nullif(p ->> 'paid_from', '')::uuid; v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_id uuid;
BEGIN
  PERFORM app.acc_require_owner();
  PERFORM app.acc_ensure_chart(v_seller);
  IF length(btrim(coalesce(p ->> 'title', ''))) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'a title of 2 to 80 characters' USING ERRCODE = '22023'; END IF;
  SELECT id INTO v_acc FROM public.acc_accounts WHERE seller_id = v_seller AND id = nullif(p ->> 'account_id', '')::uuid AND kind = 'expense' AND active;
  IF v_acc IS NULL THEN RAISE EXCEPTION 'choose an active expense account' USING ERRCODE = '22023'; END IF;
  IF v_amt <= 0 THEN RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023'; END IF;
  v_day := CASE WHEN p ->> 'day' ~ '^[0-9]{1,2}$' THEN (p ->> 'day')::integer END;
  IF v_day IS NULL OR v_day NOT BETWEEN 1 AND 31 THEN RAISE EXCEPTION 'day of the month is 1 to 31' USING ERRCODE = '22023'; END IF;
  IF num_nonnulls(v_sup, v_from) <> 1 THEN RAISE EXCEPTION 'paid from a money account, or owed to a supplier' USING ERRCODE = '22023'; END IF;
  IF v_from IS NOT NULL THEN v_from := app.acc_money_account(v_seller, v_from); END IF;
  IF v_sup IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.suppliers WHERE seller_id = v_seller AND id = v_sup) THEN
    RAISE EXCEPTION 'choose the supplier' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.acc_recurring (seller_id, title, expense_account_id, amount, paid_from, supplier_id, day_of_month, starts_on, created_by)
  VALUES (v_seller, btrim(p ->> 'title'), v_acc, v_amt, v_from, v_sup, v_day, app.acc_date(jsonb_build_object('date', p ->> 'starts_on')), app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION public.acc_set_recurring_active(p_id uuid, p_active boolean) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  UPDATE public.acc_recurring SET active = p_active, last_error = CASE WHEN p_active THEN last_error END, updated_at = now()
   WHERE seller_id = v_seller AND id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown recurring expense' USING ERRCODE = 'P0002'; END IF;
END $$;

-- ---- worker ------------------------------------------------------------------------
/** The active rules the worker checks (it works out the Jalali month and the due day). */
CREATE FUNCTION public.acc_autopilot_rules() RETURNS TABLE (id uuid, day_of_month smallint, starts_on date, last_period text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_worker();
  RETURN QUERY SELECT r.id, r.day_of_month, r.starts_on, r.last_period FROM public.acc_recurring r
                WHERE r.seller_id = v_seller AND r.active ORDER BY r.created_at;
END $$;

/**
 * Book rule p_id for the Jalali month p_period ('1405-08') on p_date: 'posted' | 'already' | 'not_yet' | 'error'.
 * Never raises: an error is kept on the rule for the owner.
 */
CREATE FUNCTION public.acc_autopilot_post_recurring(p_id uuid, p_period text, p_date date) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); r public.acc_recurring%ROWTYPE; v_lock date; v_entry uuid; v_date date; v_key text;
BEGIN
  PERFORM app.acc_require_worker();
  SELECT * INTO r FROM public.acc_recurring WHERE seller_id = v_seller AND id = p_id AND active FOR UPDATE;
  IF NOT FOUND OR p_period !~ '^[0-9]{4}-[0-9]{2}$' THEN RETURN 'not_yet'; END IF;
  IF p_date < r.starts_on OR p_date > app.acc_today() THEN RETURN 'not_yet'; END IF;
  v_key := 'recurring:' || r.id || ':' || p_period;
  IF EXISTS (SELECT 1 FROM public.acc_entries WHERE seller_id = v_seller AND idempotency_key = v_key) THEN RETURN 'already'; END IF;
  BEGIN
    SET CONSTRAINTS public.acc_entries_balanced, public.acc_lines_balanced DEFERRED;
    PERFORM set_config('app.acc_system', 'on', true);
    SELECT locked_until INTO v_lock FROM public.acc_settings WHERE seller_id = v_seller;
    v_date := greatest(p_date, coalesce(v_lock + 1, p_date));
    v_entry := app.acc_post(v_seller, 'expense', v_date, r.title || ' (خودکار، ماه ' || p_period || ')', NULL, NULL,
      jsonb_build_array(jsonb_build_object('account_id', r.expense_account_id, 'debit', r.amount),
        CASE WHEN r.paid_from IS NOT NULL THEN jsonb_build_object('account_id', r.paid_from, 'credit', r.amount)
             ELSE jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'credit', r.amount, 'supplier_id', r.supplier_id) END),
      v_key);
    PERFORM set_config('app.acc_system', 'off', true);
    UPDATE public.acc_recurring SET last_period = p_period, last_entry_id = v_entry, last_error = NULL, updated_at = now()
     WHERE seller_id = v_seller AND id = p_id;
    RETURN 'posted';
  EXCEPTION WHEN OTHERS THEN
    PERFORM set_config('app.acc_system', 'off', true);
    UPDATE public.acc_recurring SET last_error = left(p_period || ': ' || SQLERRM, 200), updated_at = now() WHERE seller_id = v_seller AND id = p_id;
    RETURN 'error';
  END;
END $$;

/** The nightly retry of imported sales that could not be booked: how many are booked now. */
CREATE FUNCTION public.acc_autopilot_retry_imported() RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); r record; n integer := 0;
BEGIN
  PERFORM app.acc_require_worker();
  FOR r IN SELECT invoice_id FROM public.acc_invoice_postings WHERE seller_id = v_seller AND state = 'error' ORDER BY updated_at LOOP
    IF app.acc_sync_invoice(v_seller, r.invoice_id) <> 'error' THEN n := n + 1; END IF;
  END LOOP;
  RETURN n;
END $$;

/** For the owner's morning SMS: open cheques due by tomorrow + 1, and bookings that failed. Counts only. */
CREATE FUNCTION app.acc_digest_items(p_seller uuid, p_day date) RETURNS jsonb LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'cheques_due', nullif((SELECT count(*) FROM public.acc_cheques WHERE seller_id = p_seller AND status = 'open' AND due_date <= p_day + 2), 0),
    'acc_problems', nullif((SELECT count(*) FROM public.acc_invoice_postings WHERE seller_id = p_seller AND state = 'error')
                         + (SELECT count(*) FROM public.acc_recurring WHERE seller_id = p_seller AND active AND last_error IS NOT NULL), 0)));
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.acc_create_recurring(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_set_recurring_active(uuid, boolean) OWNER TO app_definer;
ALTER FUNCTION public.acc_autopilot_rules() OWNER TO app_definer;
ALTER FUNCTION public.acc_autopilot_post_recurring(uuid, text, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_autopilot_retry_imported() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION app.acc_require_worker(), app.acc_digest_items(uuid, date), public.acc_create_recurring(jsonb), public.acc_set_recurring_active(uuid, boolean),
  public.acc_autopilot_rules(), public.acc_autopilot_post_recurring(uuid, text, date), public.acc_autopilot_retry_imported() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_require_worker(), app.acc_digest_items(uuid, date) TO app_definer;
GRANT EXECUTE ON FUNCTION public.acc_create_recurring(jsonb), public.acc_set_recurring_active(uuid, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.acc_autopilot_rules(), public.acc_autopilot_post_recurring(uuid, text, date), public.acc_autopilot_retry_imported() TO app_worker;

CREATE OR REPLACE FUNCTION public.claim_owner_digest(p_day date)
 RETURNS TABLE(notification_id uuid, phone text, summary jsonb, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  -- 0069: + what the books need from the owner (cheques falling due, bookings that failed)
  v_sum    jsonb := public.pending_decisions_summary() || app.acc_digest_items(app.require_seller(), p_day);
  v_total  integer;
  v_key    text := 'owner-digest:' || p_day;
  v_id     uuid;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.owner_notify_enabled OR s.owner_notify_phone IS NULL THEN RETURN; END IF;
  SELECT sum(value::integer) INTO v_total FROM jsonb_each_text(v_sum);
  IF coalesce(v_total, 0) = 0 THEN RETURN; END IF;
  INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
  VALUES (v_seller, p_day, 'daily_digest', v_sum, '', 'sending', v_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- already claimed today: sent = never twice; failed, or stuck after a crash for 30 minutes = try again,
    -- at most 3 attempts a day, with the same idempotency key (a panel that got it does not send it twice) (0059)
    UPDATE public.owner_notifications n
       SET status = 'sending', attempts = n.attempts + 1, claimed_at = now(), summary = v_sum, error = NULL
     WHERE n.seller_id = v_seller AND n.idempotency_key = v_key AND n.attempts < 3
       AND (n.status = 'failed' OR (n.status = 'sending' AND n.claimed_at < now() - interval '30 minutes'))
    RETURNING n.id INTO v_id;
    IF v_id IS NULL THEN RETURN; END IF;
  END IF;
  RETURN QUERY SELECT v_id, s.owner_notify_phone, v_sum, v_key;
END
$function$;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_recurring) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0069: recurring expenses exist (use --allow-data-loss; booked entries stay)';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.claim_owner_digest(p_day date)
 RETURNS TABLE(notification_id uuid, phone text, summary jsonb, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_sum    jsonb := public.pending_decisions_summary();
  v_total  integer;
  v_key    text := 'owner-digest:' || p_day;
  v_id     uuid;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.owner_notify_enabled OR s.owner_notify_phone IS NULL THEN RETURN; END IF;
  SELECT sum(value::integer) INTO v_total FROM jsonb_each_text(v_sum);
  IF coalesce(v_total, 0) = 0 THEN RETURN; END IF;
  INSERT INTO public.owner_notifications (seller_id, day, kind, summary, text, status, idempotency_key)
  VALUES (v_seller, p_day, 'daily_digest', v_sum, '', 'sending', v_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    -- already claimed today: sent = never twice; failed, or stuck after a crash for 30 minutes = try again,
    -- at most 3 attempts a day, with the same idempotency key (a panel that got it does not send it twice) (0059)
    UPDATE public.owner_notifications n
       SET status = 'sending', attempts = n.attempts + 1, claimed_at = now(), summary = v_sum, error = NULL
     WHERE n.seller_id = v_seller AND n.idempotency_key = v_key AND n.attempts < 3
       AND (n.status = 'failed' OR (n.status = 'sending' AND n.claimed_at < now() - interval '30 minutes'))
    RETURNING n.id INTO v_id;
    IF v_id IS NULL THEN RETURN; END IF;
  END IF;
  RETURN QUERY SELECT v_id, s.owner_notify_phone, v_sum, v_key;
END
$function$;
DROP FUNCTION IF EXISTS app.acc_digest_items(uuid, date);
DROP FUNCTION IF EXISTS public.acc_autopilot_retry_imported();
DROP FUNCTION IF EXISTS public.acc_autopilot_post_recurring(uuid, text, date);
DROP FUNCTION IF EXISTS public.acc_autopilot_rules();
DROP FUNCTION IF EXISTS public.acc_set_recurring_active(uuid, boolean);
DROP FUNCTION IF EXISTS public.acc_create_recurring(jsonb);
DROP FUNCTION IF EXISTS app.acc_require_worker();
DROP TABLE IF EXISTS public.acc_recurring;
