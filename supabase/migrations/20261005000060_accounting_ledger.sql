-- =============================================================================
-- 20261005000060_accounting_ledger
-- Accounting for a micro business, part 1: the ledger. One place of entry for
-- the daily books, so that a small shop needs no separate accounting software
-- and every sale also feeds the analytics (part 2 posts sales on invoices).
-- - acc_accounts: chart of accounts per seller; system accounts (Persian names,
--   created on first use) plus the owner's own cash/bank/card-reader and
--   expense accounts.
-- - suppliers: the other side of purchases (customers already exist).
-- - acc_entries / acc_lines: double-entry journal. Every entry balances (checked
--   at commit), is numbered per seller, and is never changed or deleted: a
--   mistake is corrected by a reversing entry. Entries dated on or before the
--   owner's lock date are refused (books handed to the accountant stay as they are).
-- - Reports (owner only): trial balance, profit and loss, account and party
--   ledgers, balances, journal export. Staff may read one customer's balance.
-- Writes happen only through SECURITY DEFINER functions (part 2 and below).
-- Not a statutory system: no tax filing, no e-invoice submission (docs/accounting.md).
-- Reversible (guarded when entries exist).
-- =============================================================================

-- +migrate Up

CREATE TABLE public.acc_settings (
  seller_id    uuid PRIMARY KEY REFERENCES public.sellers (id),
  locked_until date,
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE public.acc_counters (
  seller_id uuid NOT NULL REFERENCES public.sellers (id),
  kind      text NOT NULL CHECK (kind IN ('entry', 'sale', 'purchase', 'cheque')),
  last_no   integer NOT NULL DEFAULT 0 CHECK (last_no >= 0),
  PRIMARY KEY (seller_id, kind)
);

CREATE TABLE public.acc_accounts (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  code       text NOT NULL CHECK (code ~ '^[0-9]{4}(-[0-9]{1,3})?$'),
  name       text NOT NULL CHECK (length(btrim(name)) BETWEEN 2 AND 80),
  type       text NOT NULL CHECK (type IN ('asset', 'liability', 'equity', 'income', 'expense')),
  kind       text NOT NULL CHECK (kind IN ('cash', 'bank', 'pos', 'cheques_receivable', 'receivable', 'inventory',
                                           'payable', 'cheques_payable', 'tax_payable', 'capital', 'owner_draw',
                                           'sales', 'shipping_income', 'cogs', 'inventory_adjustment', 'cash_over_short', 'expense')),
  is_system  boolean NOT NULL DEFAULT false,
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, id),
  UNIQUE (seller_id, code)
);
-- one system account per singleton kind (money and expense accounts can be many)
CREATE UNIQUE INDEX uq_acc_accounts_system_kind ON public.acc_accounts (seller_id, kind)
  WHERE is_system AND kind NOT IN ('cash', 'bank', 'pos', 'expense');

CREATE TABLE public.suppliers (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id  uuid NOT NULL REFERENCES public.sellers (id),
  name       text NOT NULL CHECK (length(btrim(name)) BETWEEN 2 AND 80),
  phone      text CHECK (phone IS NULL OR phone ~ '^\+?[0-9]{8,15}$'),
  note       text CHECK (note IS NULL OR length(note) <= 300),
  active     boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, id),
  UNIQUE (seller_id, name)
);

CREATE TABLE public.acc_entries (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id       uuid NOT NULL REFERENCES public.sellers (id),
  entry_no        integer NOT NULL CHECK (entry_no > 0),
  entry_date      date NOT NULL,
  kind            text NOT NULL CHECK (kind IN ('sale', 'purchase', 'expense', 'receipt', 'payment', 'transfer', 'cheque',
                                                'opening', 'stock_adjustment', 'cash_close', 'capital', 'owner_draw', 'reversal')),
  description     text NOT NULL CHECK (length(btrim(description)) BETWEEN 2 AND 300),
  source_type     text CHECK (source_type IN ('invoice', 'purchase', 'cheque', 'cash_close')),
  source_id       uuid,
  reverses_id     uuid,
  created_by      uuid,
  created_at      timestamptz NOT NULL DEFAULT now(),
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 200),
  UNIQUE (seller_id, id),
  UNIQUE (seller_id, entry_no),
  UNIQUE (seller_id, idempotency_key),
  UNIQUE (seller_id, reverses_id),
  CHECK ((kind = 'reversal') = (reverses_id IS NOT NULL)),
  FOREIGN KEY (seller_id, reverses_id) REFERENCES public.acc_entries (seller_id, id)
);
CREATE INDEX idx_acc_entries_seller_date ON public.acc_entries (seller_id, entry_date, entry_no);
CREATE INDEX idx_acc_entries_source ON public.acc_entries (seller_id, source_type, source_id);

CREATE TABLE public.acc_lines (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  entry_id    uuid NOT NULL,
  line_no     smallint NOT NULL CHECK (line_no > 0),
  account_id  uuid NOT NULL,
  debit       numeric(18, 0) NOT NULL DEFAULT 0 CHECK (debit >= 0),
  credit      numeric(18, 0) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  customer_id uuid,
  supplier_id uuid,
  memo        text CHECK (memo IS NULL OR length(memo) <= 200),
  CHECK ((debit > 0) <> (credit > 0)),
  UNIQUE (seller_id, entry_id, line_no),
  FOREIGN KEY (seller_id, entry_id) REFERENCES public.acc_entries (seller_id, id),
  FOREIGN KEY (seller_id, account_id) REFERENCES public.acc_accounts (seller_id, id),
  FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  FOREIGN KEY (seller_id, supplier_id) REFERENCES public.suppliers (seller_id, id)
);
CREATE INDEX idx_acc_lines_account ON public.acc_lines (seller_id, account_id);
CREATE INDEX idx_acc_lines_customer ON public.acc_lines (seller_id, customer_id) WHERE customer_id IS NOT NULL;
CREATE INDEX idx_acc_lines_supplier ON public.acc_lines (seller_id, supplier_id) WHERE supplier_id IS NOT NULL;

-- ---- integrity ---------------------------------------------------------------
-- every entry balances and has at least two lines (checked at commit: lines arrive one by one)
CREATE FUNCTION app.acc_check_balanced() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v_d numeric; v_c numeric; v_n integer; v_id uuid := CASE TG_TABLE_NAME WHEN 'acc_entries' THEN NEW.id ELSE NEW.entry_id END;
BEGIN
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0), count(*) INTO v_d, v_c, v_n FROM public.acc_lines WHERE entry_id = v_id;
  IF v_n < 2 OR v_d <> v_c OR v_d = 0 THEN
    RAISE EXCEPTION 'journal entry % does not balance (debit %, credit %, % lines)', v_id, v_d, v_c, v_n USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER acc_lines_balanced AFTER INSERT ON public.acc_lines DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION app.acc_check_balanced();
CREATE CONSTRAINT TRIGGER acc_entries_balanced AFTER INSERT ON public.acc_entries DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION app.acc_check_balanced();

-- the books are append-only: corrections are reversing entries
CREATE FUNCTION app.acc_append_only() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  RAISE EXCEPTION 'the journal is append-only: post a reversing entry instead' USING ERRCODE = '42501';
END $$;
CREATE TRIGGER acc_entries_append_only BEFORE UPDATE OR DELETE ON public.acc_entries FOR EACH ROW EXECUTE FUNCTION app.acc_append_only();
CREATE TRIGGER acc_lines_append_only BEFORE UPDATE OR DELETE ON public.acc_lines FOR EACH ROW EXECUTE FUNCTION app.acc_append_only();
CREATE TRIGGER acc_entries_no_truncate BEFORE TRUNCATE ON public.acc_entries FOR EACH STATEMENT EXECUTE FUNCTION app.acc_append_only();
CREATE TRIGGER acc_lines_no_truncate BEFORE TRUNCATE ON public.acc_lines FOR EACH STATEMENT EXECUTE FUNCTION app.acc_append_only();

-- ---- RLS ------------------------------------------------------------------------
ALTER TABLE public.acc_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_counters ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.suppliers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_lines ENABLE ROW LEVEL SECURITY;
-- staff choose accounts and suppliers when they record; the journal itself (the financial position) is the owner's
CREATE POLICY acc_settings_tenant_select ON public.acc_settings FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_counters_tenant_select ON public.acc_counters FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_accounts_tenant_select ON public.acc_accounts FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY suppliers_tenant_select ON public.suppliers FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_entries_owner_select ON public.acc_entries FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acc_lines_owner_select ON public.acc_lines FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acc_settings_definer_tenant ON public.acc_settings FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_counters_definer_tenant ON public.acc_counters FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_accounts_definer_tenant ON public.acc_accounts FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY suppliers_definer_tenant ON public.suppliers FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_entries_definer_tenant ON public.acc_entries FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_lines_definer_tenant ON public.acc_lines FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER acc_settings_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_settings FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_counters_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_counters FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_accounts_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_accounts FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER suppliers_enforce_seller_id BEFORE INSERT OR UPDATE ON public.suppliers FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_entries_enforce_seller_id BEFORE INSERT ON public.acc_entries FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_lines_enforce_seller_id BEFORE INSERT ON public.acc_lines FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.acc_settings, public.acc_counters, public.acc_accounts, public.suppliers, public.acc_entries, public.acc_lines FROM anon, authenticated;
GRANT SELECT ON public.acc_settings, public.acc_counters, public.acc_accounts, public.suppliers, public.acc_entries, public.acc_lines TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.acc_settings, public.acc_counters, public.acc_accounts, public.suppliers TO app_definer;
GRANT SELECT, INSERT ON public.acc_entries, public.acc_lines TO app_definer;

CREATE TRIGGER acc_accounts_audit AFTER INSERT OR UPDATE OR DELETE ON public.acc_accounts
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('acc_account', 'seller_id', 'code,name,kind,active');
CREATE TRIGGER suppliers_audit AFTER INSERT OR UPDATE OR DELETE ON public.suppliers
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('supplier', 'seller_id', 'name,phone,active');
CREATE TRIGGER acc_settings_audit AFTER INSERT OR UPDATE OR DELETE ON public.acc_settings
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('acc_settings', 'seller_id', 'locked_until');
CREATE TRIGGER acc_entries_audit AFTER INSERT ON public.acc_entries
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('acc_entry', 'seller_id', 'entry_no,entry_date,kind,description,reverses_id');

-- ---- helpers (called inside SECURITY DEFINER functions only) ---------------------
CREATE FUNCTION app.acc_require_owner() RETURNS void LANGUAGE plpgsql STABLE SET search_path = '' AS $$
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner may do this in the books' USING ERRCODE = '42501';
  END IF;
END $$;

-- system chart of accounts, created on first use (idempotent)
CREATE FUNCTION app.acc_ensure_chart(p_seller uuid) RETURNS void LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO public.acc_accounts (seller_id, code, name, type, kind, is_system)
  SELECT p_seller, v.code, v.name, v.type, v.kind, true
  FROM (VALUES
    ('1101', 'صندوق', 'asset', 'cash'), ('1102', 'حساب بانکی', 'asset', 'bank'), ('1103', 'کارت‌خوان', 'asset', 'pos'),
    ('1104', 'چک‌های دریافتی', 'asset', 'cheques_receivable'), ('1105', 'طلب از مشتریان', 'asset', 'receivable'),
    ('1106', 'موجودی کالا', 'asset', 'inventory'),
    ('2101', 'بدهی به تأمین‌کنندگان', 'liability', 'payable'), ('2102', 'چک‌های پرداختنی', 'liability', 'cheques_payable'),
    ('2103', 'مالیات بر ارزش افزوده', 'liability', 'tax_payable'),
    ('3101', 'سرمایه', 'equity', 'capital'), ('3102', 'برداشت مالک', 'equity', 'owner_draw'),
    ('4101', 'فروش کالا', 'income', 'sales'), ('4102', 'درآمد ارسال', 'income', 'shipping_income'),
    ('5101', 'بهای تمام‌شده کالای فروش‌رفته', 'expense', 'cogs'), ('5102', 'کسری و اضافی انبار', 'expense', 'inventory_adjustment'),
    ('5103', 'کسری و اضافه صندوق', 'expense', 'cash_over_short'),
    ('6101', 'اجاره', 'expense', 'expense'), ('6102', 'حقوق و دستمزد', 'expense', 'expense'),
    ('6103', 'تبلیغات و بازاریابی', 'expense', 'expense'), ('6104', 'هزینه ارسال', 'expense', 'expense'),
    ('6105', 'کارمزد بانک و درگاه', 'expense', 'expense'), ('6106', 'آب، برق، گاز و تلفن', 'expense', 'expense'),
    ('6107', 'پیامک و نرم‌افزار', 'expense', 'expense'), ('6199', 'سایر هزینه‌ها', 'expense', 'expense')
  ) v(code, name, type, kind)
  ON CONFLICT (seller_id, code) DO NOTHING;
  INSERT INTO public.acc_settings (seller_id) VALUES (p_seller) ON CONFLICT (seller_id) DO NOTHING;
$$;

CREATE FUNCTION app.acc_account(p_seller uuid, p_kind text) RETURNS uuid LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT a.id FROM public.acc_accounts a WHERE a.seller_id = p_seller AND a.kind = p_kind AND a.is_system ORDER BY a.code LIMIT 1
$$;

CREATE FUNCTION app.acc_next_no(p_seller uuid, p_kind text) RETURNS integer LANGUAGE sql SET search_path = '' AS $$
  INSERT INTO public.acc_counters AS c (seller_id, kind, last_no) VALUES (p_seller, p_kind, 1)
  ON CONFLICT (seller_id, kind) DO UPDATE SET last_no = c.last_no + 1
  RETURNING last_no
$$;

-- Post one balanced entry. p_lines: [{account_id, debit|credit, customer_id?, supplier_id?, memo?}].
-- Amounts are whole toman (rounded); lines of zero are dropped. Receivable lines need a customer,
-- payable lines a supplier. Refused on or before the lock date. Same idempotency key = the same entry.
CREATE FUNCTION app.acc_post(p_seller uuid, p_kind text, p_date date, p_description text, p_source_type text, p_source_id uuid,
                             p_lines jsonb, p_idempotency_key text, p_reverses uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
  v_id uuid; v_lock date; l jsonb; n integer := 0; a public.acc_accounts%ROWTYPE; v_d numeric; v_c numeric;
BEGIN
  IF p_date IS NULL THEN RAISE EXCEPTION 'entry date is required' USING ERRCODE = '22023'; END IF;
  SELECT id INTO v_id FROM public.acc_entries WHERE seller_id = p_seller AND idempotency_key = p_idempotency_key;
  IF FOUND THEN RETURN v_id; END IF;
  SELECT locked_until INTO v_lock FROM public.acc_settings WHERE seller_id = p_seller;
  IF v_lock IS NOT NULL AND p_date <= v_lock THEN
    RAISE EXCEPTION 'the books are locked until %: date the entry later', v_lock USING ERRCODE = '55000';
  END IF;
  IF p_date > (now() AT TIME ZONE app.business_tz())::date + 1 THEN
    RAISE EXCEPTION 'an entry cannot be dated in the future' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.acc_entries (seller_id, entry_no, entry_date, kind, description, source_type, source_id, reverses_id, created_by, idempotency_key)
  VALUES (p_seller, app.acc_next_no(p_seller, 'entry'), p_date, p_kind, left(btrim(p_description), 300), p_source_type, p_source_id,
          p_reverses, app.current_user_id(), p_idempotency_key)
  RETURNING id INTO v_id;
  FOR l IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    v_d := round(coalesce((l ->> 'debit')::numeric, 0), 0);
    v_c := round(coalesce((l ->> 'credit')::numeric, 0), 0);
    CONTINUE WHEN v_d = 0 AND v_c = 0;
    IF v_d < 0 OR v_c < 0 OR (v_d > 0 AND v_c > 0) THEN RAISE EXCEPTION 'a line is either a debit or a credit, not negative' USING ERRCODE = '22023'; END IF;
    SELECT * INTO a FROM public.acc_accounts WHERE seller_id = p_seller AND id = (l ->> 'account_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown account' USING ERRCODE = 'P0002'; END IF;
    IF NOT a.active AND p_kind <> 'reversal' THEN RAISE EXCEPTION 'account % is inactive', a.name USING ERRCODE = '22023'; END IF;
    IF a.kind = 'receivable' AND l ->> 'customer_id' IS NULL THEN RAISE EXCEPTION 'a receivable line needs a customer' USING ERRCODE = '22023'; END IF;
    IF a.kind = 'payable' AND l ->> 'supplier_id' IS NULL THEN RAISE EXCEPTION 'a payable line needs a supplier' USING ERRCODE = '22023'; END IF;
    n := n + 1;
    INSERT INTO public.acc_lines (seller_id, entry_id, line_no, account_id, debit, credit, customer_id, supplier_id, memo)
    VALUES (p_seller, v_id, n, a.id, v_d, v_c, (l ->> 'customer_id')::uuid, (l ->> 'supplier_id')::uuid, left(l ->> 'memo', 200));
  END LOOP;
  -- the deferred trigger checks the balance at commit; checked here too for a clear error now
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0) INTO v_d, v_c FROM public.acc_lines WHERE entry_id = v_id;
  IF n < 2 OR v_d <> v_c THEN
    RAISE EXCEPTION 'the entry does not balance (debit %, credit %)', v_d, v_c USING ERRCODE = '23514';
  END IF;
  RETURN v_id;
END $$;

-- The mirror image of an entry, dated p_date (lines swap sides).
CREATE FUNCTION app.acc_reverse(p_seller uuid, p_entry uuid, p_reason text, p_date date) RETURNS uuid LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE e public.acc_entries%ROWTYPE; v_id uuid;
BEGIN
  SELECT * INTO e FROM public.acc_entries WHERE seller_id = p_seller AND id = p_entry;
  IF NOT FOUND THEN RAISE EXCEPTION 'entry not found' USING ERRCODE = 'P0002'; END IF;
  IF e.kind = 'reversal' THEN RAISE EXCEPTION 'a reversal is not reversed again: post a new entry' USING ERRCODE = '22023'; END IF;
  IF EXISTS (SELECT 1 FROM public.acc_entries r WHERE r.seller_id = p_seller AND r.reverses_id = p_entry) THEN
    RAISE EXCEPTION 'this entry was already reversed' USING ERRCODE = '23505';
  END IF;
  IF length(btrim(coalesce(p_reason, ''))) < 3 THEN RAISE EXCEPTION 'a reason is required' USING ERRCODE = '22023'; END IF;
  SELECT app.acc_post(p_seller, 'reversal', p_date, 'برگشت سند ' || e.entry_no || ': ' || btrim(p_reason), e.source_type, e.source_id,
           (SELECT jsonb_agg(jsonb_build_object('account_id', l.account_id, 'debit', l.credit, 'credit', l.debit,
                                                'customer_id', l.customer_id, 'supplier_id', l.supplier_id, 'memo', l.memo) ORDER BY l.line_no)
              FROM public.acc_lines l WHERE l.seller_id = p_seller AND l.entry_id = p_entry),
           'reverse:' || p_entry, p_entry)
    INTO v_id;
  RETURN v_id;
END $$;

-- ---- owner: chart, suppliers, lock, generic reversal ------------------------------
CREATE FUNCTION public.acc_create_account(p_kind text, p_name text) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_base text; v_n integer; v_id uuid;
BEGIN
  PERFORM app.acc_require_owner();
  PERFORM app.acc_ensure_chart(v_seller);
  v_base := CASE p_kind WHEN 'cash' THEN '1101' WHEN 'bank' THEN '1102' WHEN 'pos' THEN '1103' WHEN 'expense' THEN '6199' END;
  IF v_base IS NULL THEN RAISE EXCEPTION 'only cash, bank, card-reader and expense accounts can be added' USING ERRCODE = '22023'; END IF;
  SELECT count(*) + 1 INTO v_n FROM public.acc_accounts WHERE seller_id = v_seller AND code LIKE v_base || '-%';
  INSERT INTO public.acc_accounts (seller_id, code, name, type, kind)
  VALUES (v_seller, v_base || '-' || v_n, btrim(p_name), CASE WHEN p_kind = 'expense' THEN 'expense' ELSE 'asset' END, p_kind)
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION public.acc_set_account_active(p_id uuid, p_active boolean) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  UPDATE public.acc_accounts SET active = p_active
   WHERE seller_id = v_seller AND id = p_id AND (kind IN ('cash', 'bank', 'pos', 'expense'));
  IF NOT FOUND THEN RAISE EXCEPTION 'only money and expense accounts can be turned off' USING ERRCODE = '22023'; END IF;
END $$;

-- staff record purchases too, so they may add a supplier
CREATE FUNCTION public.acc_create_supplier(p_name text, p_phone text DEFAULT NULL, p_note text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_id uuid;
BEGIN
  INSERT INTO public.suppliers (seller_id, name, phone, note)
  VALUES (v_seller, btrim(p_name), nullif(regexp_replace(app.normalize_digits(coalesce(p_phone, '')), '[\s-]', '', 'g'), ''), nullif(btrim(coalesce(p_note, '')), ''))
  RETURNING id INTO v_id;
  RETURN v_id;
END $$;

CREATE FUNCTION public.acc_set_lock(p_until date) RETURNS date LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  PERFORM app.acc_ensure_chart(v_seller);
  IF p_until > (now() AT TIME ZONE app.business_tz())::date THEN RAISE EXCEPTION 'the lock date cannot be in the future' USING ERRCODE = '22023'; END IF;
  UPDATE public.acc_settings SET locked_until = p_until, updated_at = now() WHERE seller_id = v_seller;
  RETURN p_until;
END $$;

-- Reverse an entry that has no document behind it (sales, purchases and cheques are undone with their own action).
CREATE FUNCTION public.acc_reverse_entry(p_entry uuid, p_reason text, p_date date DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_kind text;
BEGIN
  PERFORM app.acc_require_owner();
  SELECT kind INTO v_kind FROM public.acc_entries WHERE seller_id = v_seller AND id = p_entry;
  IF v_kind IN ('sale', 'purchase', 'cheque', 'stock_adjustment') THEN
    RAISE EXCEPTION 'undo this from its document (invoice, purchase, cheque or stock count)' USING ERRCODE = '22023';
  END IF;
  RETURN app.acc_reverse(v_seller, p_entry, p_reason, coalesce(p_date, (now() AT TIME ZONE app.business_tz())::date));
END $$;

-- ---- reads --------------------------------------------------------------------------
-- Natural balance: debit - credit for assets and expenses, credit - debit otherwise.
CREATE FUNCTION public.acc_trial_balance(p_to date)
RETURNS TABLE (account_id uuid, code text, name text, type text, kind text, active boolean, debit numeric, credit numeric, balance numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  RETURN QUERY
  SELECT a.id, a.code, a.name, a.type, a.kind, a.active, coalesce(sum(l.debit), 0), coalesce(sum(l.credit), 0),
         CASE WHEN a.type IN ('asset', 'expense') THEN coalesce(sum(l.debit), 0) - coalesce(sum(l.credit), 0)
              ELSE coalesce(sum(l.credit), 0) - coalesce(sum(l.debit), 0) END
  FROM public.acc_accounts a
  LEFT JOIN (public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id AND e.entry_date <= p_to)
    ON l.seller_id = a.seller_id AND l.account_id = a.id
  WHERE a.seller_id = v_seller
  GROUP BY a.id, a.code, a.name, a.type, a.kind, a.active
  ORDER BY a.code;
END $$;

CREATE FUNCTION public.acc_profit_loss(p_from date, p_to date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v jsonb;
BEGIN
  PERFORM app.acc_require_owner();
  WITH t AS (
    SELECT a.code, a.name, a.type, a.kind,
           CASE WHEN a.type = 'income' THEN sum(l.credit) - sum(l.debit) ELSE sum(l.debit) - sum(l.credit) END AS amount
    FROM public.acc_lines l
    JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
    JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
    WHERE l.seller_id = v_seller AND e.entry_date BETWEEN p_from AND p_to AND a.type IN ('income', 'expense')
    GROUP BY a.code, a.name, a.type, a.kind
  )
  SELECT jsonb_build_object(
    'from', p_from, 'to', p_to,
    'income', coalesce((SELECT jsonb_agg(jsonb_build_object('code', code, 'name', name, 'amount', amount) ORDER BY code) FROM t WHERE type = 'income'), '[]'),
    'cost_of_sales', coalesce((SELECT sum(amount) FROM t WHERE kind = 'cogs'), 0),
    'expenses', coalesce((SELECT jsonb_agg(jsonb_build_object('code', code, 'name', name, 'amount', amount) ORDER BY code) FROM t WHERE type = 'expense' AND kind <> 'cogs'), '[]'),
    'total_income', coalesce((SELECT sum(amount) FROM t WHERE type = 'income'), 0),
    'gross_profit', coalesce((SELECT sum(amount) FROM t WHERE type = 'income'), 0) - coalesce((SELECT sum(amount) FROM t WHERE kind = 'cogs'), 0),
    'total_expenses', coalesce((SELECT sum(amount) FROM t WHERE type = 'expense' AND kind <> 'cogs'), 0),
    'net_profit', coalesce((SELECT sum(amount) FROM t WHERE type = 'income'), 0) - coalesce((SELECT sum(amount) FROM t WHERE type = 'expense'), 0),
    'rule', 'income - cost of goods sold = gross profit; - expenses = net profit (accrual: dated by the entry date)')
  INTO v;
  RETURN v;
END $$;

-- Lines of one account, or of one customer / supplier, with a running balance.
CREATE FUNCTION public.acc_ledger(p_account uuid, p_customer uuid, p_supplier uuid, p_from date, p_to date)
RETURNS TABLE (entry_id uuid, entry_no integer, entry_date date, kind text, description text, account_name text,
               debit numeric, credit numeric, balance numeric, opening numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_sign integer;
BEGIN
  PERFORM app.acc_require_owner();
  IF num_nonnulls(p_account, p_customer, p_supplier) <> 1 THEN RAISE EXCEPTION 'one account, customer or supplier' USING ERRCODE = '22023'; END IF;
  -- natural side: assets/expenses and customers count debit up; the rest (and suppliers) credit up
  v_sign := CASE WHEN p_supplier IS NOT NULL THEN -1
                 WHEN p_customer IS NOT NULL THEN 1
                 ELSE (SELECT CASE WHEN type IN ('asset', 'expense') THEN 1 ELSE -1 END FROM public.acc_accounts WHERE seller_id = v_seller AND id = p_account) END;
  RETURN QUERY
  WITH sel AS (
    SELECT e.id AS eid, e.entry_no AS eno, e.entry_date AS edate, e.kind AS ekind, e.description AS edesc, a.name AS aname, l.line_no, l.debit AS d, l.credit AS c
    FROM public.acc_lines l
    JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
    JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
    WHERE l.seller_id = v_seller
      AND (p_account IS NULL OR l.account_id = p_account)
      AND (p_customer IS NULL OR (l.customer_id = p_customer AND a.kind IN ('receivable', 'cheques_receivable')))
      AND (p_supplier IS NULL OR (l.supplier_id = p_supplier AND a.kind IN ('payable', 'cheques_payable')))
      AND e.entry_date <= p_to
  ), op AS (SELECT coalesce(sum(v_sign * (d - c)), 0) AS v FROM sel WHERE edate < p_from)
  SELECT s.eid, s.eno, s.edate, s.ekind, s.edesc, s.aname, s.d, s.c,
         op.v + sum(v_sign * (s.d - s.c)) OVER (ORDER BY s.edate, s.eno, s.line_no), op.v
  FROM sel s CROSS JOIN op WHERE s.edate >= p_from
  ORDER BY s.edate, s.eno, s.line_no;
END $$;

-- What each customer owes (receivable + cheques still in hand are separate) and what is owed to each supplier.
CREATE FUNCTION public.acc_party_balances() RETURNS TABLE (party text, party_id uuid, name text, phone text, balance numeric, last_entry date)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  RETURN QUERY
  SELECT 'customer', c.id, coalesce(nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''), c.code), c.phone,
         sum(l.debit - l.credit), max(e.entry_date)
  FROM public.acc_lines l JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id AND a.kind = 'receivable'
  JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
  JOIN public.customers c ON c.seller_id = l.seller_id AND c.id = l.customer_id
  WHERE l.seller_id = v_seller GROUP BY c.id HAVING sum(l.debit - l.credit) <> 0
  UNION ALL
  SELECT 'supplier', s.id, s.name, s.phone, sum(l.credit - l.debit), max(e.entry_date)
  FROM public.acc_lines l JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id AND a.kind = 'payable'
  JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
  JOIN public.suppliers s ON s.seller_id = l.seller_id AND s.id = l.supplier_id
  WHERE l.seller_id = v_seller GROUP BY s.id HAVING sum(l.credit - l.debit) <> 0
  ORDER BY 1, 5 DESC;
END $$;

-- One customer's open balance (staff see it when they sell on credit).
CREATE FUNCTION public.acc_customer_balance(p_customer uuid) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(sum(l.debit - l.credit), 0)
  FROM public.acc_lines l JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id AND a.kind = 'receivable'
  WHERE l.seller_id = (SELECT app.require_seller()) AND l.customer_id = p_customer
$$;

-- The journal for the accountant (export).
CREATE FUNCTION public.acc_journal(p_from date, p_to date)
RETURNS TABLE (entry_no integer, entry_date date, kind text, description text, line_no smallint, account_code text, account_name text,
               debit numeric, credit numeric, party text, reverses_no integer)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  PERFORM app.acc_require_owner();
  RETURN QUERY
  SELECT e.entry_no, e.entry_date, e.kind, e.description, l.line_no, a.code, a.name, l.debit, l.credit,
         coalesce(s.name, nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''), c.code),
         (SELECT r.entry_no FROM public.acc_entries r WHERE r.seller_id = e.seller_id AND r.id = e.reverses_id)
  FROM public.acc_entries e
  JOIN public.acc_lines l ON l.seller_id = e.seller_id AND l.entry_id = e.id
  JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
  LEFT JOIN public.customers c ON c.seller_id = l.seller_id AND c.id = l.customer_id
  LEFT JOIN public.suppliers s ON s.seller_id = l.seller_id AND s.id = l.supplier_id
  WHERE e.seller_id = v_seller AND e.entry_date BETWEEN p_from AND p_to
  ORDER BY e.entry_date, e.entry_no, l.line_no;
END $$;

-- ensure the chart for a seller (pages call it before listing accounts)
CREATE FUNCTION public.acc_init() RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT app.acc_ensure_chart((SELECT app.require_seller()))
$$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.acc_create_account(text, text) OWNER TO app_definer;
ALTER FUNCTION public.acc_set_account_active(uuid, boolean) OWNER TO app_definer;
ALTER FUNCTION public.acc_create_supplier(text, text, text) OWNER TO app_definer;
ALTER FUNCTION public.acc_set_lock(date) OWNER TO app_definer;
ALTER FUNCTION public.acc_reverse_entry(uuid, text, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_trial_balance(date) OWNER TO app_definer;
ALTER FUNCTION public.acc_profit_loss(date, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_ledger(uuid, uuid, uuid, date, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_party_balances() OWNER TO app_definer;
ALTER FUNCTION public.acc_customer_balance(uuid) OWNER TO app_definer;
ALTER FUNCTION public.acc_journal(date, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_init() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION app.acc_check_balanced(), app.acc_append_only(), app.acc_require_owner(), app.acc_ensure_chart(uuid),
  app.acc_account(uuid, text), app.acc_next_no(uuid, text), app.acc_post(uuid, text, date, text, text, uuid, jsonb, text, uuid),
  app.acc_reverse(uuid, uuid, text, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_require_owner(), app.acc_ensure_chart(uuid), app.acc_account(uuid, text), app.acc_next_no(uuid, text),
  app.acc_post(uuid, text, date, text, text, uuid, jsonb, text, uuid), app.acc_reverse(uuid, uuid, text, date) TO app_definer;
GRANT EXECUTE ON FUNCTION app.acc_check_balanced(), app.acc_append_only() TO app_definer, authenticated;
REVOKE ALL ON FUNCTION public.acc_create_account(text, text), public.acc_set_account_active(uuid, boolean), public.acc_create_supplier(text, text, text),
  public.acc_set_lock(date), public.acc_reverse_entry(uuid, text, date), public.acc_trial_balance(date), public.acc_profit_loss(date, date),
  public.acc_ledger(uuid, uuid, uuid, date, date), public.acc_party_balances(), public.acc_customer_balance(uuid), public.acc_journal(date, date),
  public.acc_init() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.acc_create_account(text, text), public.acc_set_account_active(uuid, boolean), public.acc_create_supplier(text, text, text),
  public.acc_set_lock(date), public.acc_reverse_entry(uuid, text, date), public.acc_trial_balance(date), public.acc_profit_loss(date, date),
  public.acc_ledger(uuid, uuid, uuid, date, date), public.acc_party_balances(), public.acc_customer_balance(uuid), public.acc_journal(date, date),
  public.acc_init() TO authenticated;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_entries) AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0060: the journal has entries (export it, then use --allow-data-loss)';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.acc_init();
DROP FUNCTION IF EXISTS public.acc_journal(date, date);
DROP FUNCTION IF EXISTS public.acc_customer_balance(uuid);
DROP FUNCTION IF EXISTS public.acc_party_balances();
DROP FUNCTION IF EXISTS public.acc_ledger(uuid, uuid, uuid, date, date);
DROP FUNCTION IF EXISTS public.acc_profit_loss(date, date);
DROP FUNCTION IF EXISTS public.acc_trial_balance(date);
DROP FUNCTION IF EXISTS public.acc_reverse_entry(uuid, text, date);
DROP FUNCTION IF EXISTS public.acc_set_lock(date);
DROP FUNCTION IF EXISTS public.acc_create_supplier(text, text, text);
DROP FUNCTION IF EXISTS public.acc_set_account_active(uuid, boolean);
DROP FUNCTION IF EXISTS public.acc_create_account(text, text);
DROP FUNCTION IF EXISTS app.acc_reverse(uuid, uuid, text, date);
DROP FUNCTION IF EXISTS app.acc_post(uuid, text, date, text, text, uuid, jsonb, text, uuid);
DROP FUNCTION IF EXISTS app.acc_next_no(uuid, text);
DROP FUNCTION IF EXISTS app.acc_account(uuid, text);
DROP FUNCTION IF EXISTS app.acc_ensure_chart(uuid);
DROP FUNCTION IF EXISTS app.acc_require_owner();
-- the journal is append-only, even for DROP's row removal: drop the guards first
DROP TRIGGER IF EXISTS acc_lines_no_truncate ON public.acc_lines;
DROP TRIGGER IF EXISTS acc_entries_no_truncate ON public.acc_entries;
DROP TABLE IF EXISTS public.acc_lines;
DROP TABLE IF EXISTS public.acc_entries;
DROP FUNCTION IF EXISTS app.acc_append_only();
DROP FUNCTION IF EXISTS app.acc_check_balanced();
DROP TABLE IF EXISTS public.suppliers;
DROP TABLE IF EXISTS public.acc_accounts;
DROP TABLE IF EXISTS public.acc_counters;
DROP TABLE IF EXISTS public.acc_settings;
