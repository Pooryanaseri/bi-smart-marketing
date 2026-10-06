-- =============================================================================
-- 20261005000023_wallet_ledger
-- Phase 2d (part 1) of the project prompt: Wallet (PDF §3 Wallet Accounts /
-- Wallet Transactions, §12: credit, debit, expiry, consumption, reversal,
-- refund, source tracking, idempotency, balance audit; §21 invariant: a
-- wallet transaction is idempotent).
--
-- Ledger model
--   wallet_accounts      one per (seller, customer); balance >= 0, changed only
--                        by the functions below.
--   wallet_transactions  append-only. amount > 0 always; direction +1/-1 says
--                        which way it moved the balance; balance_after is the
--                        running balance; seq is the ledger order. A credit is a "lot" with
--                        remaining_amount and an optional expires_at
--                        (consumed_at is set when nothing remains).
--   wallet_allocations   which lots a debit, expiry or reversal drew from.
--   Invariants (checked by public.wallet_audit()):
--     balance = sum(remaining_amount of its credit lots)
--             = sum(direction * amount of its transactions)
-- Rules
--   * debit: spends unexpired lots, soonest expiry first (no expiry last);
--     never more than the spendable balance.
--   * expiry (nightly job, app_worker only): an expired lot's remainder leaves
--     the balance through an 'expire' transaction.
--   * reversal (owner): of a credit = removes what is left of that lot; of a
--     debit = refund into the same lots (a part landing in an already expired
--     lot expires at once). Each transaction can be reversed once; reversals
--     and expiries cannot be reversed.
--   * idempotency: (seller, idempotency_key) is unique. The same key with the
--     same request returns the original transaction (duplicate = true); the
--     same key with a different request is refused.
--   * who: credit and reversal = owner (money out of the shop); debit = any
--     member (checkout). Tenants only read; every transaction is audited.
-- Down: refused while any wallet transaction exists, unless --allow-data-loss.
-- =============================================================================

-- +migrate Up

CREATE TABLE public.wallet_accounts (
  id          uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  customer_id uuid NOT NULL,
  balance     numeric(14, 2) NOT NULL DEFAULT 0 CHECK (balance >= 0),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT wallet_accounts_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT wallet_accounts_one_per_customer UNIQUE (seller_id, customer_id),
  CONSTRAINT wallet_accounts_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id)
);
CREATE INDEX idx_wallet_accounts_seller_created ON public.wallet_accounts (seller_id, created_at);

CREATE TABLE public.wallet_transactions (
  id                         uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  seq                        bigint GENERATED ALWAYS AS IDENTITY UNIQUE,   -- strict ledger order (created_at ties inside a transaction)
  seller_id                  uuid NOT NULL REFERENCES public.sellers (id),
  wallet_account_id          uuid NOT NULL,
  transaction_type           text NOT NULL CHECK (transaction_type IN ('credit', 'debit', 'expire', 'reversal')),
  direction                  smallint NOT NULL CHECK (direction IN (-1, 1)),
  amount                     numeric(14, 2) NOT NULL CHECK (amount > 0),
  balance_after              numeric(14, 2) NOT NULL CHECK (balance_after >= 0),
  remaining_amount           numeric(14, 2),
  reason                     text NOT NULL CHECK (length(btrim(reason)) >= 3),
  source_entity_type         text NOT NULL CHECK (source_entity_type IN ('manual', 'campaign', 'suggestion', 'invoice', 'system')),
  source_entity_id           uuid,
  expires_at                 timestamptz,
  consumed_at                timestamptz,
  reversal_of_transaction_id uuid,
  idempotency_key            text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  actor                      uuid,
  created_at                 timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT wallet_transactions_seller_id_id_key UNIQUE (seller_id, id),
  CONSTRAINT wallet_transactions_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT wallet_transactions_reversed_once UNIQUE (seller_id, reversal_of_transaction_id),
  CONSTRAINT wallet_transactions_account_fk FOREIGN KEY (seller_id, wallet_account_id) REFERENCES public.wallet_accounts (seller_id, id),
  CONSTRAINT wallet_transactions_reversal_fk FOREIGN KEY (seller_id, reversal_of_transaction_id) REFERENCES public.wallet_transactions (seller_id, id),
  CONSTRAINT wallet_transactions_direction CHECK (
    (transaction_type = 'credit' AND direction = 1) OR (transaction_type IN ('debit', 'expire') AND direction = -1)
    OR transaction_type = 'reversal'),
  CONSTRAINT wallet_transactions_lot CHECK (
    (transaction_type = 'credit') = (remaining_amount IS NOT NULL)
    AND (remaining_amount IS NULL OR remaining_amount BETWEEN 0 AND amount)),
  CONSTRAINT wallet_transactions_expiry_on_credit CHECK (transaction_type = 'credit' OR expires_at IS NULL),
  CONSTRAINT wallet_transactions_reversal_target CHECK ((transaction_type = 'reversal') = (reversal_of_transaction_id IS NOT NULL))
);
CREATE INDEX idx_wallet_transactions_seller_account_created ON public.wallet_transactions (seller_id, wallet_account_id, created_at DESC);
CREATE INDEX idx_wallet_transactions_open_lots ON public.wallet_transactions (seller_id, expires_at)
  WHERE transaction_type = 'credit' AND remaining_amount > 0;
CREATE INDEX idx_wallet_transactions_source ON public.wallet_transactions (seller_id, source_entity_type, source_entity_id)
  WHERE source_entity_id IS NOT NULL;

CREATE TABLE public.wallet_allocations (
  seller_id             uuid NOT NULL REFERENCES public.sellers (id),
  transaction_id        uuid NOT NULL,
  credit_transaction_id uuid NOT NULL,
  amount                numeric(14, 2) NOT NULL CHECK (amount > 0),
  created_at            timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (transaction_id, credit_transaction_id),
  CONSTRAINT wallet_allocations_tx_fk FOREIGN KEY (seller_id, transaction_id) REFERENCES public.wallet_transactions (seller_id, id),
  CONSTRAINT wallet_allocations_lot_fk FOREIGN KEY (seller_id, credit_transaction_id) REFERENCES public.wallet_transactions (seller_id, id)
);
CREATE INDEX idx_wallet_allocations_seller_lot ON public.wallet_allocations (seller_id, credit_transaction_id);

-- RLS: tenants read their own seller's rows; writes only through the definer functions
ALTER TABLE public.wallet_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.wallet_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.wallet_allocations ENABLE ROW LEVEL SECURITY;
CREATE POLICY wallet_accounts_tenant_select ON public.wallet_accounts FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY wallet_accounts_definer_tenant ON public.wallet_accounts FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY wallet_transactions_tenant_select ON public.wallet_transactions FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY wallet_transactions_definer_tenant ON public.wallet_transactions FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY wallet_allocations_tenant_select ON public.wallet_allocations FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY wallet_allocations_definer_tenant ON public.wallet_allocations FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));

CREATE TRIGGER wallet_accounts_enforce_seller_id BEFORE INSERT OR UPDATE ON public.wallet_accounts
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER wallet_transactions_enforce_seller_id BEFORE INSERT OR UPDATE ON public.wallet_transactions
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER wallet_allocations_enforce_seller_id BEFORE INSERT OR UPDATE ON public.wallet_allocations
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER wallet_accounts_touch_updated_at BEFORE UPDATE ON public.wallet_accounts
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();

REVOKE ALL ON public.wallet_accounts, public.wallet_transactions, public.wallet_allocations FROM anon, authenticated;
GRANT SELECT ON public.wallet_accounts, public.wallet_transactions, public.wallet_allocations TO authenticated;
GRANT SELECT, INSERT ON public.wallet_accounts, public.wallet_transactions, public.wallet_allocations TO app_definer;
GRANT UPDATE (balance) ON public.wallet_accounts TO app_definer;
GRANT UPDATE (remaining_amount, consumed_at) ON public.wallet_transactions TO app_definer;

-- append-only ledger: only a lot's remaining_amount / consumed_at may change; nothing is deleted
CREATE FUNCTION app.wallet_ledger_guard() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP IN ('DELETE', 'TRUNCATE') THEN
    RAISE EXCEPTION 'the wallet ledger is append-only' USING ERRCODE = '42501';
  END IF;
  IF (to_jsonb(NEW) - 'remaining_amount' - 'consumed_at') IS DISTINCT FROM (to_jsonb(OLD) - 'remaining_amount' - 'consumed_at') THEN
    RAISE EXCEPTION 'a wallet transaction cannot be changed; reverse it instead' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER wallet_transactions_append_only BEFORE UPDATE OR DELETE ON public.wallet_transactions
  FOR EACH ROW EXECUTE FUNCTION app.wallet_ledger_guard();
CREATE TRIGGER wallet_transactions_no_truncate BEFORE TRUNCATE ON public.wallet_transactions
  FOR EACH STATEMENT EXECUTE FUNCTION app.wallet_ledger_guard();
CREATE TRIGGER wallet_allocations_append_only BEFORE UPDATE OR DELETE ON public.wallet_allocations
  FOR EACH ROW EXECUTE FUNCTION app.audit_log_immutable();

CREATE TRIGGER wallet_transactions_audit AFTER INSERT ON public.wallet_transactions
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('wallet', 'seller_id',
    'wallet_account_id,transaction_type,amount,balance_after,reason,source_entity_type,source_entity_id,expires_at,reversal_of_transaction_id,actor');

-- ---------------------------------------------------------------------------
-- internals (run as app_definer inside the public functions)

/** The account row, created on first use, locked for this transaction. */
CREATE FUNCTION app.wallet_account_for_update(p_seller uuid, p_customer uuid)
RETURNS public.wallet_accounts
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  a public.wallet_accounts%ROWTYPE;
BEGIN
  INSERT INTO public.wallet_accounts (seller_id, customer_id) VALUES (p_seller, p_customer)
  ON CONFLICT (seller_id, customer_id) DO NOTHING;
  SELECT * INTO a FROM public.wallet_accounts WHERE seller_id = p_seller AND customer_id = p_customer FOR UPDATE;
  RETURN a;
END
$$;

/** Same key: the original transaction if it is the same request, else an error. NULL = new key. */
CREATE FUNCTION app.wallet_replay(p_seller uuid, p_key text, p_type text, p_account uuid, p_amount numeric, p_target uuid)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  t public.wallet_transactions%ROWTYPE;
BEGIN
  SELECT * INTO t FROM public.wallet_transactions WHERE seller_id = p_seller AND idempotency_key = p_key;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF t.transaction_type <> p_type
     OR (p_account IS NOT NULL AND t.wallet_account_id <> p_account)
     OR (p_amount IS NOT NULL AND t.amount <> p_amount)
     OR t.reversal_of_transaction_id IS DISTINCT FROM p_target THEN
    RAISE EXCEPTION 'idempotency key % was already used for a different wallet request', p_key USING ERRCODE = '22023';
  END IF;
  RETURN jsonb_build_object('transaction_id', t.id, 'balance', t.balance_after, 'duplicate', true);
END
$$;

/** Moves an expired lot's remainder out of the balance (one 'expire' row per account and call). */
CREATE FUNCTION app.wallet_expire_account(p_seller uuid, p_account uuid, p_now timestamptz)
RETURNS numeric
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_total numeric := 0;
  v_tx    uuid;
  v_bal   numeric;
  l       record;
BEGIN
  SELECT coalesce(sum(remaining_amount), 0) INTO v_total FROM public.wallet_transactions
   WHERE seller_id = p_seller AND wallet_account_id = p_account AND transaction_type = 'credit'
     AND remaining_amount > 0 AND expires_at <= p_now;
  IF v_total = 0 THEN RETURN 0; END IF;
  UPDATE public.wallet_accounts SET balance = balance - v_total WHERE seller_id = p_seller AND id = p_account
  RETURNING balance INTO v_bal;
  INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
    reason, source_entity_type, idempotency_key)
  VALUES (p_seller, p_account, 'expire', -1, v_total, v_bal, 'انقضای اعتبار', 'system',
          'expire:' || p_account || ':' || to_char(p_now AT TIME ZONE 'UTC', 'YYYYMMDDHH24MISSUS') || ':' || gen_random_uuid())
  RETURNING id INTO v_tx;
  FOR l IN SELECT id, remaining_amount FROM public.wallet_transactions
            WHERE seller_id = p_seller AND wallet_account_id = p_account AND transaction_type = 'credit'
              AND remaining_amount > 0 AND expires_at <= p_now FOR UPDATE LOOP
    INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount)
    VALUES (p_seller, v_tx, l.id, l.remaining_amount);
    UPDATE public.wallet_transactions SET remaining_amount = 0 WHERE id = l.id;
  END LOOP;
  RETURN v_total;
END
$$;

/**
 * Credit a customer's wallet (internal entry point; later also used by campaigns).
 * Expired lots of the account are settled first so the balance stays spendable.
 */
CREATE FUNCTION app.wallet_credit_at(p_seller uuid, p_customer uuid, p_amount numeric, p_reason text,
  p_source_type text, p_source_id uuid, p_expires_at timestamptz, p_key text, p_now timestamptz)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  a      public.wallet_accounts%ROWTYPE;
  v_prev jsonb;
  v_tx   uuid;
  v_bal  numeric;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023';
  END IF;
  IF p_expires_at IS NOT NULL AND p_expires_at <= p_now THEN
    RAISE EXCEPTION 'expiry must be in the future' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = p_seller AND id = p_customer AND erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  a := app.wallet_account_for_update(p_seller, p_customer);
  v_prev := app.wallet_replay(p_seller, p_key, 'credit', a.id, p_amount, NULL);
  IF v_prev IS NOT NULL THEN RETURN v_prev; END IF;
  PERFORM app.wallet_expire_account(p_seller, a.id, p_now);
  UPDATE public.wallet_accounts SET balance = balance + p_amount WHERE id = a.id RETURNING balance INTO v_bal;
  INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
    remaining_amount, reason, source_entity_type, source_entity_id, expires_at, idempotency_key, actor)
  VALUES (p_seller, a.id, 'credit', 1, p_amount, v_bal, p_amount, btrim(p_reason), p_source_type, p_source_id,
          p_expires_at, p_key, app.current_user_id())
  RETURNING id INTO v_tx;
  RETURN jsonb_build_object('transaction_id', v_tx, 'balance', v_bal, 'duplicate', false);
END
$$;

CREATE FUNCTION app.wallet_debit_at(p_seller uuid, p_customer uuid, p_amount numeric, p_reason text,
  p_source_type text, p_source_id uuid, p_key text, p_now timestamptz)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  a      public.wallet_accounts%ROWTYPE;
  v_prev jsonb;
  v_tx   uuid;
  v_bal  numeric;
  v_left numeric := p_amount;
  v_take numeric;
  l      record;
BEGIN
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = p_seller AND id = p_customer) THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  a := app.wallet_account_for_update(p_seller, p_customer);
  v_prev := app.wallet_replay(p_seller, p_key, 'debit', a.id, p_amount, NULL);
  IF v_prev IS NOT NULL THEN RETURN v_prev; END IF;
  PERFORM app.wallet_expire_account(p_seller, a.id, p_now);
  SELECT balance INTO v_bal FROM public.wallet_accounts WHERE id = a.id;
  IF v_bal < p_amount THEN
    RAISE EXCEPTION 'insufficient wallet balance (% available)', v_bal USING ERRCODE = '23514';
  END IF;
  UPDATE public.wallet_accounts SET balance = balance - p_amount WHERE id = a.id RETURNING balance INTO v_bal;
  INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
    reason, source_entity_type, source_entity_id, idempotency_key, actor)
  VALUES (p_seller, a.id, 'debit', -1, p_amount, v_bal, btrim(p_reason), p_source_type, p_source_id, p_key, app.current_user_id())
  RETURNING id INTO v_tx;
  -- soonest expiry first; lots without expiry last; oldest first among equals
  FOR l IN SELECT id, remaining_amount FROM public.wallet_transactions
            WHERE seller_id = p_seller AND wallet_account_id = a.id AND transaction_type = 'credit' AND remaining_amount > 0
            ORDER BY expires_at NULLS LAST, seq FOR UPDATE LOOP
    EXIT WHEN v_left = 0;
    v_take := least(v_left, l.remaining_amount);
    INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount)
    VALUES (p_seller, v_tx, l.id, v_take);
    UPDATE public.wallet_transactions
       SET remaining_amount = remaining_amount - v_take,
           consumed_at = CASE WHEN remaining_amount - v_take = 0 THEN p_now END
     WHERE id = l.id;
    v_left := v_left - v_take;
  END LOOP;
  IF v_left <> 0 THEN
    RAISE EXCEPTION 'wallet ledger out of balance for account %', a.id USING ERRCODE = 'XX000';
  END IF;
  RETURN jsonb_build_object('transaction_id', v_tx, 'balance', v_bal, 'duplicate', false);
END
$$;

-- ---------------------------------------------------------------------------
-- public API

CREATE FUNCTION public.wallet_credit(p_customer_id uuid, p_amount numeric, p_reason text,
  p_expires_at timestamptz, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can credit a wallet' USING ERRCODE = '42501';
  END IF;
  RETURN app.wallet_credit_at(v_seller, p_customer_id, p_amount, p_reason, 'manual', NULL, p_expires_at, p_idempotency_key, now());
END
$$;

CREATE FUNCTION public.wallet_debit(p_customer_id uuid, p_amount numeric, p_reason text,
  p_invoice_id uuid, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  IF p_invoice_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND id = p_invoice_id AND customer_id = p_customer_id) THEN
    RAISE EXCEPTION 'invoice not found for this customer' USING ERRCODE = 'P0002';
  END IF;
  RETURN app.wallet_debit_at(v_seller, p_customer_id, p_amount, p_reason,
                             CASE WHEN p_invoice_id IS NULL THEN 'manual' ELSE 'invoice' END, p_invoice_id, p_idempotency_key, now());
END
$$;

CREATE FUNCTION public.wallet_reverse(p_transaction_id uuid, p_reason text, p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_now    timestamptz := now();
  t        public.wallet_transactions%ROWTYPE;
  v_prev   jsonb;
  v_amount numeric;
  v_dir    smallint;
  v_tx     uuid;
  v_bal    numeric;
  al       record;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner can reverse a wallet transaction' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO t FROM public.wallet_transactions WHERE seller_id = v_seller AND id = p_transaction_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'transaction not found' USING ERRCODE = 'P0002'; END IF;
  PERFORM 1 FROM public.wallet_accounts WHERE id = t.wallet_account_id FOR UPDATE;     -- serialise per account
  v_prev := app.wallet_replay(v_seller, p_idempotency_key, 'reversal', t.wallet_account_id, NULL, t.id);
  IF v_prev IS NOT NULL THEN RETURN v_prev; END IF;
  IF t.transaction_type NOT IN ('credit', 'debit') THEN
    RAISE EXCEPTION 'only a credit or a debit can be reversed' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM public.wallet_transactions WHERE seller_id = v_seller AND reversal_of_transaction_id = t.id) THEN
    RAISE EXCEPTION 'this transaction was already reversed' USING ERRCODE = '22023';
  END IF;
  PERFORM app.wallet_expire_account(v_seller, t.wallet_account_id, v_now);

  IF t.transaction_type = 'credit' THEN
    SELECT remaining_amount INTO v_amount FROM public.wallet_transactions WHERE id = t.id FOR UPDATE;
    IF v_amount = 0 THEN
      RAISE EXCEPTION 'nothing left of this credit to reverse (spent or expired)' USING ERRCODE = '22023';
    END IF;
    v_dir := -1;
  ELSE
    v_amount := t.amount;
    v_dir := 1;
  END IF;

  UPDATE public.wallet_accounts SET balance = balance + v_dir * v_amount WHERE id = t.wallet_account_id RETURNING balance INTO v_bal;
  INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
    reason, source_entity_type, source_entity_id, reversal_of_transaction_id, idempotency_key, actor)
  VALUES (v_seller, t.wallet_account_id, 'reversal', v_dir, v_amount, v_bal, btrim(p_reason), t.source_entity_type,
          t.source_entity_id, t.id, p_idempotency_key, app.current_user_id())
  RETURNING id INTO v_tx;

  IF t.transaction_type = 'credit' THEN
    INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount) VALUES (v_seller, v_tx, t.id, v_amount);
    UPDATE public.wallet_transactions SET remaining_amount = 0, consumed_at = v_now WHERE id = t.id;
  ELSE
    -- refund: back into the lots the debit drew from
    FOR al IN SELECT credit_transaction_id, amount FROM public.wallet_allocations WHERE seller_id = v_seller AND transaction_id = t.id LOOP
      INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount)
      VALUES (v_seller, v_tx, al.credit_transaction_id, al.amount);
      UPDATE public.wallet_transactions SET remaining_amount = remaining_amount + al.amount, consumed_at = NULL
       WHERE id = al.credit_transaction_id;
    END LOOP;
    PERFORM app.wallet_expire_account(v_seller, t.wallet_account_id, v_now);   -- a lot that expired meanwhile
    SELECT balance INTO v_bal FROM public.wallet_accounts WHERE id = t.wallet_account_id;
  END IF;
  RETURN jsonb_build_object('transaction_id', v_tx, 'balance', v_bal, 'duplicate', false);
END
$$;

/** Nightly: expire due lots of the claimed seller. Worker only. */
CREATE FUNCTION public.expire_wallet_credits(p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_n      integer := 0;
  v_sum    numeric := 0;
  v_one    numeric;
  r        record;
BEGIN
  FOR r IN SELECT DISTINCT wallet_account_id FROM public.wallet_transactions
            WHERE seller_id = v_seller AND transaction_type = 'credit' AND remaining_amount > 0 AND expires_at <= p_now LOOP
    PERFORM 1 FROM public.wallet_accounts WHERE id = r.wallet_account_id FOR UPDATE;
    v_one := app.wallet_expire_account(v_seller, r.wallet_account_id, p_now);
    IF v_one > 0 THEN v_n := v_n + 1; v_sum := v_sum + v_one; END IF;
  END LOOP;
  RETURN jsonb_build_object('accounts', v_n, 'expired_amount', v_sum);
END
$$;

/** Balance audit (PDF §12): accounts whose balance disagrees with their lots or their ledger. Empty = healthy. */
CREATE FUNCTION public.wallet_audit()
RETURNS TABLE (wallet_account_id uuid, balance numeric, lots_remaining numeric, ledger_sum numeric)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT a.id, a.balance,
         coalesce((SELECT sum(t.remaining_amount) FROM public.wallet_transactions t
                    WHERE t.seller_id = a.seller_id AND t.wallet_account_id = a.id AND t.transaction_type = 'credit'), 0),
         coalesce((SELECT sum(t.direction * t.amount) FROM public.wallet_transactions t
                    WHERE t.seller_id = a.seller_id AND t.wallet_account_id = a.id), 0)
  FROM public.wallet_accounts a
  WHERE a.seller_id = app.current_seller_id()
    AND (a.balance <> coalesce((SELECT sum(t.remaining_amount) FROM public.wallet_transactions t
                                 WHERE t.seller_id = a.seller_id AND t.wallet_account_id = a.id AND t.transaction_type = 'credit'), 0)
      OR a.balance <> coalesce((SELECT sum(t.direction * t.amount) FROM public.wallet_transactions t
                                 WHERE t.seller_id = a.seller_id AND t.wallet_account_id = a.id), 0))
$$;

REVOKE ALL ON FUNCTION app.wallet_ledger_guard(), app.wallet_account_for_update(uuid, uuid),
  app.wallet_replay(uuid, text, text, uuid, numeric, uuid), app.wallet_expire_account(uuid, uuid, timestamptz),
  app.wallet_credit_at(uuid, uuid, numeric, text, text, uuid, timestamptz, text, timestamptz),
  app.wallet_debit_at(uuid, uuid, numeric, text, text, uuid, text, timestamptz),
  public.wallet_credit(uuid, numeric, text, timestamptz, text), public.wallet_debit(uuid, numeric, text, uuid, text),
  public.wallet_reverse(uuid, text, text), public.expire_wallet_credits(timestamptz), public.wallet_audit() FROM PUBLIC;

GRANT CREATE ON SCHEMA public, app TO app_definer;
ALTER FUNCTION app.wallet_account_for_update(uuid, uuid) OWNER TO app_definer;
ALTER FUNCTION app.wallet_replay(uuid, text, text, uuid, numeric, uuid) OWNER TO app_definer;
ALTER FUNCTION app.wallet_expire_account(uuid, uuid, timestamptz) OWNER TO app_definer;
ALTER FUNCTION app.wallet_credit_at(uuid, uuid, numeric, text, text, uuid, timestamptz, text, timestamptz) OWNER TO app_definer;
ALTER FUNCTION app.wallet_debit_at(uuid, uuid, numeric, text, text, uuid, text, timestamptz) OWNER TO app_definer;
ALTER FUNCTION public.wallet_credit(uuid, numeric, text, timestamptz, text) OWNER TO app_definer;
ALTER FUNCTION public.wallet_debit(uuid, numeric, text, uuid, text) OWNER TO app_definer;
ALTER FUNCTION public.wallet_reverse(uuid, text, text) OWNER TO app_definer;
ALTER FUNCTION public.expire_wallet_credits(timestamptz) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public, app FROM app_definer;

GRANT EXECUTE ON FUNCTION public.wallet_credit(uuid, numeric, text, timestamptz, text),
  public.wallet_debit(uuid, numeric, text, uuid, text), public.wallet_reverse(uuid, text, text),
  public.wallet_audit() TO authenticated;
GRANT EXECUTE ON FUNCTION public.expire_wallet_credits(timestamptz) TO app_worker;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.wallet_transactions)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0023: wallet transactions exist (customer money; use --allow-data-loss after exporting)';
  END IF;
END $$;

DROP FUNCTION IF EXISTS public.wallet_audit();
DROP FUNCTION IF EXISTS public.expire_wallet_credits(timestamptz);
DROP FUNCTION IF EXISTS public.wallet_reverse(uuid, text, text);
DROP FUNCTION IF EXISTS public.wallet_debit(uuid, numeric, text, uuid, text);
DROP FUNCTION IF EXISTS public.wallet_credit(uuid, numeric, text, timestamptz, text);
DROP FUNCTION IF EXISTS app.wallet_debit_at(uuid, uuid, numeric, text, text, uuid, text, timestamptz);
DROP FUNCTION IF EXISTS app.wallet_credit_at(uuid, uuid, numeric, text, text, uuid, timestamptz, text, timestamptz);
DROP FUNCTION IF EXISTS app.wallet_expire_account(uuid, uuid, timestamptz);
DROP FUNCTION IF EXISTS app.wallet_replay(uuid, text, text, uuid, numeric, uuid);
DROP FUNCTION IF EXISTS app.wallet_account_for_update(uuid, uuid);

-- the ledger guards forbid deletes; drop them before the tables go
DROP TRIGGER IF EXISTS wallet_allocations_append_only ON public.wallet_allocations;
DROP TRIGGER IF EXISTS wallet_transactions_no_truncate ON public.wallet_transactions;
DROP TRIGGER IF EXISTS wallet_transactions_append_only ON public.wallet_transactions;
DROP TRIGGER IF EXISTS wallet_transactions_audit ON public.wallet_transactions;
DROP TABLE IF EXISTS public.wallet_allocations;
DROP TABLE IF EXISTS public.wallet_transactions;
DROP TABLE IF EXISTS public.wallet_accounts;
DROP FUNCTION IF EXISTS app.wallet_ledger_guard();
