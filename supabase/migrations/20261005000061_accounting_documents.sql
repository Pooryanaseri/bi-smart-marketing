-- =============================================================================
-- 20261005000061_accounting_documents
-- Accounting for a micro business, part 2: the documents a shop records every
-- day. Each one posts a balanced journal entry (0060) in the same transaction.
-- - Sale: an invoice in public.invoices (status completed), so it is a valid
--   invoice for every analysis (RFM, suggestions, forecasts, campaigns), with
--   items at the moving-average cost, stock out, and the money received (cash,
--   bank, card reader) or left on the customer's account (credit sale).
--   Return (goods back, money back from the same accounts) or cancel: owner only.
-- - Purchase from a supplier: stock in at the landed cost (shipping spread by
--   value), moving-average cost on the product, input VAT, paid or on account.
--   Void: owner only.
-- - Expense, receipt from a customer, payment to a supplier, transfer between
--   money accounts, capital and owner's drawings (the last two: owner).
-- - Cheques received and issued: in hand -> cleared into a money account, or
--   bounced back onto the customer's / supplier's account.
-- - Opening balances (owner), stock count (stock adjustment at average cost),
--   cash close (counted vs book; the difference is booked as over/short).
-- Posted invoices are protected: their amounts, status, customer and date
-- change only through these functions (a CSV import of the same number is refused).
-- Reversible (guarded when documents exist).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.invoices ADD COLUMN posted_entry_id uuid;
CREATE INDEX idx_invoices_posted ON public.invoices (seller_id, purchased_at DESC) WHERE posted_entry_id IS NOT NULL;
ALTER TABLE public.inventory_events DROP CONSTRAINT inventory_events_source_check;
ALTER TABLE public.inventory_events ADD CONSTRAINT inventory_events_source_check CHECK (source IN ('manual', 'invoice', 'import', 'accounting'));

CREATE TABLE public.acc_purchases (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  purchase_no   integer NOT NULL CHECK (purchase_no > 0),
  supplier_id   uuid NOT NULL,
  purchase_date date NOT NULL,
  reference     text CHECK (reference IS NULL OR length(reference) <= 60),
  goods_amount  numeric(18, 0) NOT NULL CHECK (goods_amount >= 0),
  shipping      numeric(18, 0) NOT NULL DEFAULT 0 CHECK (shipping >= 0),
  tax_amount    numeric(18, 0) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  total_amount  numeric(18, 0) NOT NULL CHECK (total_amount >= 0),
  paid_amount   numeric(18, 0) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
  status        text NOT NULL DEFAULT 'posted' CHECK (status IN ('posted', 'void')),
  entry_id      uuid NOT NULL,
  note          text CHECK (note IS NULL OR length(note) <= 300),
  created_by    uuid,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, id),
  UNIQUE (seller_id, purchase_no),
  FOREIGN KEY (seller_id, supplier_id) REFERENCES public.suppliers (seller_id, id),
  FOREIGN KEY (seller_id, entry_id) REFERENCES public.acc_entries (seller_id, id)
);
CREATE INDEX idx_acc_purchases_seller_date ON public.acc_purchases (seller_id, purchase_date DESC);

CREATE TABLE public.acc_purchase_items (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  purchase_id uuid NOT NULL,
  product_id  uuid NOT NULL,
  quantity    integer NOT NULL CHECK (quantity > 0),
  unit_cost   numeric(18, 2) NOT NULL CHECK (unit_cost >= 0),
  landed_cost numeric(18, 2) NOT NULL CHECK (landed_cost >= 0),
  FOREIGN KEY (seller_id, purchase_id) REFERENCES public.acc_purchases (seller_id, id),
  FOREIGN KEY (seller_id, product_id) REFERENCES public.products (seller_id, id)
);
CREATE INDEX idx_acc_purchase_items_purchase ON public.acc_purchase_items (seller_id, purchase_id);

CREATE TABLE public.acc_cheques (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id      uuid NOT NULL REFERENCES public.sellers (id),
  direction      text NOT NULL CHECK (direction IN ('received', 'issued')),
  cheque_number  text NOT NULL CHECK (length(btrim(cheque_number)) BETWEEN 1 AND 40),
  bank_name      text CHECK (bank_name IS NULL OR length(bank_name) <= 60),
  amount         numeric(18, 0) NOT NULL CHECK (amount > 0),
  due_date       date NOT NULL,
  customer_id    uuid,
  supplier_id    uuid,
  status         text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'cleared', 'bounced')),
  settled_on     date,
  created_by     uuid,
  created_at     timestamptz NOT NULL DEFAULT now(),
  CHECK ((direction = 'received') = (customer_id IS NOT NULL) AND (direction = 'issued') = (supplier_id IS NOT NULL)),
  CHECK ((status = 'open') = (settled_on IS NULL)),
  UNIQUE (seller_id, id),
  UNIQUE (seller_id, direction, cheque_number),
  FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  FOREIGN KEY (seller_id, supplier_id) REFERENCES public.suppliers (seller_id, id)
);
CREATE INDEX idx_acc_cheques_due ON public.acc_cheques (seller_id, status, due_date);

CREATE TABLE public.acc_cash_closes (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id     uuid NOT NULL REFERENCES public.sellers (id),
  account_id    uuid NOT NULL,
  close_date    date NOT NULL,
  book_balance  numeric(18, 0) NOT NULL,
  counted       numeric(18, 0) NOT NULL CHECK (counted >= 0),
  difference    numeric(18, 0) NOT NULL,
  entry_id      uuid,
  created_by    uuid,
  created_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (seller_id, account_id, close_date),
  FOREIGN KEY (seller_id, account_id) REFERENCES public.acc_accounts (seller_id, id),
  FOREIGN KEY (seller_id, entry_id) REFERENCES public.acc_entries (seller_id, id)
);

ALTER TABLE public.acc_purchases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_purchase_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_cheques ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.acc_cash_closes ENABLE ROW LEVEL SECURITY;
CREATE POLICY acc_purchases_tenant_select ON public.acc_purchases FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_purchase_items_tenant_select ON public.acc_purchase_items FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_cheques_tenant_select ON public.acc_cheques FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_cash_closes_tenant_select ON public.acc_cash_closes FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_purchases_definer_tenant ON public.acc_purchases FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_purchase_items_definer_tenant ON public.acc_purchase_items FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_cheques_definer_tenant ON public.acc_cheques FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_cash_closes_definer_tenant ON public.acc_cash_closes FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE TRIGGER acc_purchases_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_purchases FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_purchase_items_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_purchase_items FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_cheques_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_cheques FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acc_cash_closes_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acc_cash_closes FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
REVOKE ALL ON public.acc_purchases, public.acc_purchase_items, public.acc_cheques, public.acc_cash_closes FROM anon, authenticated;
GRANT SELECT ON public.acc_purchases, public.acc_purchase_items, public.acc_cheques, public.acc_cash_closes TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.acc_purchases, public.acc_purchase_items, public.acc_cheques, public.acc_cash_closes TO app_definer;
CREATE TRIGGER acc_purchases_audit AFTER INSERT OR UPDATE OR DELETE ON public.acc_purchases
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('acc_purchase', 'seller_id', 'purchase_no,supplier_id,purchase_date,total_amount,status');
CREATE TRIGGER acc_cheques_audit AFTER INSERT OR UPDATE OR DELETE ON public.acc_cheques
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('acc_cheque', 'seller_id', 'direction,cheque_number,amount,due_date,status');

-- ---- posted invoices are changed only by the accounting functions -------------------
-- "Accounting functions" = running as app_definer with the posting flag of this transaction.
-- A user cannot become app_definer; definer functions other than these never set the flag.
CREATE FUNCTION app.acc_posting() RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT current_user = 'app_definer' AND coalesce(current_setting('app.acc_posting', true), '') = 'on'
$$;

CREATE FUNCTION app.acc_guard_invoice() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF app.acc_posting() THEN RETURN coalesce(NEW, OLD); END IF;
  IF TG_OP = 'INSERT' AND NEW.posted_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'only accounting creates invoices of the books' USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'DELETE' AND OLD.posted_entry_id IS NOT NULL THEN
    RAISE EXCEPTION 'invoice % is in the books: cancel or return it in accounting', OLD.order_number USING ERRCODE = '42501';
  END IF;
  IF TG_OP = 'UPDATE' AND (OLD.posted_entry_id IS NOT NULL OR NEW.posted_entry_id IS NOT NULL)
     AND (NEW.posted_entry_id, NEW.customer_id, NEW.order_number, NEW.status, NEW.subtotal, NEW.discount_amount, NEW.shipping_cost,
          NEW.tax_amount, NEW.total_amount, NEW.net_profit, NEW.purchased_at)
         IS DISTINCT FROM
         (OLD.posted_entry_id, OLD.customer_id, OLD.order_number, OLD.status, OLD.subtotal, OLD.discount_amount, OLD.shipping_cost,
          OLD.tax_amount, OLD.total_amount, OLD.net_profit, OLD.purchased_at) THEN
    RAISE EXCEPTION 'invoice % is in the books: change it in accounting', OLD.order_number USING ERRCODE = '42501';
  END IF;
  RETURN coalesce(NEW, OLD);
END $$;
CREATE TRIGGER invoices_acc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.invoices FOR EACH ROW EXECUTE FUNCTION app.acc_guard_invoice();

CREATE FUNCTION app.acc_guard_lines() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE j jsonb := to_jsonb(coalesce(NEW, OLD)); o jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(OLD) END;
BEGIN
  IF app.acc_posting() THEN RETURN coalesce(NEW, OLD); END IF;
  -- read through jsonb: the two tables share invoice_id, only inventory_events has source
  IF j ->> 'source' = 'accounting' OR o ->> 'source' = 'accounting' THEN
    RAISE EXCEPTION 'stock moves of accounting documents change only with their document' USING ERRCODE = '42501';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices i WHERE i.seller_id = (j ->> 'seller_id')::uuid
              AND i.id IN ((j ->> 'invoice_id')::uuid, (o ->> 'invoice_id')::uuid) AND i.posted_entry_id IS NOT NULL) THEN
    RAISE EXCEPTION 'this invoice is in the books: change it in accounting' USING ERRCODE = '42501';
  END IF;
  RETURN coalesce(NEW, OLD);
END $$;
CREATE TRIGGER invoice_items_acc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.invoice_items FOR EACH ROW EXECUTE FUNCTION app.acc_guard_lines();
CREATE TRIGGER inventory_events_acc_guard BEFORE INSERT OR UPDATE OR DELETE ON public.inventory_events FOR EACH ROW EXECUTE FUNCTION app.acc_guard_lines();

-- ---- helpers ---------------------------------------------------------------------------
CREATE FUNCTION app.acc_today() RETURNS date LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT (now() AT TIME ZONE app.business_tz())::date
$$;

CREATE FUNCTION app.acc_on_hand(p_seller uuid, p_product uuid) RETURNS integer LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(sum(quantity), 0)::integer FROM public.inventory_events WHERE seller_id = p_seller AND product_id = p_product
$$;

-- a money account of this seller (cash, bank or card reader), active
CREATE FUNCTION app.acc_money_account(p_seller uuid, p_id uuid) RETURNS uuid LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v uuid;
BEGIN
  SELECT id INTO v FROM public.acc_accounts WHERE seller_id = p_seller AND id = p_id AND kind IN ('cash', 'bank', 'pos') AND active;
  IF v IS NULL THEN RAISE EXCEPTION 'choose an active cash, bank or card-reader account' USING ERRCODE = '22023'; END IF;
  RETURN v;
END $$;

CREATE FUNCTION app.acc_amount(p jsonb, p_key text) RETURNS numeric LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v numeric := round(coalesce(app.parse_amount(p ->> p_key), 0), 0);
BEGIN
  IF v < 0 THEN RAISE EXCEPTION '% cannot be negative', p_key USING ERRCODE = '22023'; END IF;
  RETURN v;
END $$;

CREATE FUNCTION app.acc_date(p jsonb) RETURNS date LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(nullif(p ->> 'date', '')::date, app.acc_today())
$$;

-- payments [{account_id, amount}] -> (lines debiting or crediting the money accounts, total)
CREATE FUNCTION app.acc_payment_lines(p_seller uuid, p_payments jsonb, p_side text, OUT lines jsonb, OUT total numeric)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE x jsonb; v numeric;
BEGIN
  lines := '[]'; total := 0;
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p_payments, '[]')) LOOP
    v := app.acc_amount(x, 'amount');
    CONTINUE WHEN v = 0;
    lines := lines || jsonb_build_object('account_id', app.acc_money_account(p_seller, (x ->> 'account_id')::uuid), p_side, v);
    total := total + v;
  END LOOP;
END $$;

-- ---- sale ------------------------------------------------------------------------------
-- p: {idempotency_key, date?, customer_id?, items:[{product_id, quantity, unit_price, discount_amount?}],
--     discount_amount?, shipping?, tax?, payments:[{account_id, amount}], note?}
CREATE FUNCTION public.acc_sale(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_seller uuid := app.require_seller(); v_key text := 'sale:' || coalesce(p ->> 'idempotency_key', ''); v_date date := app.acc_date(p);
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; x jsonb; pr public.products%ROWTYPE;
  v_q integer; v_price numeric; v_idisc numeric; v_sub numeric := 0; v_ldisc numeric := 0; v_cogs numeric := 0; v_profit numeric := 0;
  v_disc numeric := app.acc_amount(p, 'discount_amount'); v_ship numeric := app.acc_amount(p, 'shipping'); v_tax numeric := app.acc_amount(p, 'tax');
  v_goods numeric; v_total numeric; pay record; v_due numeric; v_no integer; v_number text; v_inv uuid; v_entry uuid; v_at timestamptz;
  v_items jsonb := '[]';
BEGIN
  IF length(v_key) < 12 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT i.id, i.order_number, i.total_amount INTO v_inv, v_number, v_total
    FROM public.acc_entries e JOIN public.invoices i ON i.seller_id = e.seller_id AND i.id = e.source_id
   WHERE e.seller_id = v_seller AND e.idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'total', v_total, 'reused', true); END IF;
  IF v_cust IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN
    RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002';
  END IF;
  IF jsonb_array_length(coalesce(p -> 'items', '[]')) = 0 THEN RAISE EXCEPTION 'an invoice needs at least one item' USING ERRCODE = '22023'; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(p -> 'items') LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_idisc := app.acc_amount(x, 'discount_amount');
    IF v_q IS NULL OR v_q <= 0 THEN RAISE EXCEPTION 'quantity must be a positive whole number' USING ERRCODE = '22023'; END IF;
    IF v_price < 0 OR v_idisc > v_q * v_price THEN RAISE EXCEPTION 'invalid price or discount for %', pr.name USING ERRCODE = '22023'; END IF;
    v_sub := v_sub + v_q * v_price; v_ldisc := v_ldisc + v_idisc;
    v_cogs := v_cogs + v_q * pr.cost_price;
    v_profit := v_profit + v_q * v_price - v_idisc - v_q * pr.cost_price;
    v_items := v_items || jsonb_build_object('product_id', pr.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', pr.cost_price);
  END LOOP;
  v_goods := v_sub - v_ldisc - v_disc;
  IF v_goods < 0 THEN RAISE EXCEPTION 'the discount is larger than the goods' USING ERRCODE = '22023'; END IF;
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'debit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the invoice total (enter the change as less)' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;
  IF v_due > 0 AND v_cust IS NULL THEN RAISE EXCEPTION 'a sale on credit needs a customer' USING ERRCODE = '22023'; END IF;

  LOOP   -- invoice number S-000001.. (skips a number an import already used)
    v_no := app.acc_next_no(v_seller, 'sale');
    v_number := 'S-' || lpad(v_no::text, 6, '0');
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND order_number = v_number);
  END LOOP;
  v_at := CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END;
  PERFORM set_config('app.acc_posting', 'on', true);
  INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount,
                               total_amount, net_profit, purchased_at)
  VALUES (v_seller, v_cust, v_number, 'completed', v_sub, v_ldisc + v_disc, v_ship, v_tax, v_total, v_profit - v_disc, v_at)
  RETURNING id INTO v_inv;
  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT v_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric, (i ->> 'cost')::numeric,
         (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;
  INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
  SELECT v_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'accounting', v_inv
  FROM jsonb_array_elements(v_items) i;
  v_entry := app.acc_post(v_seller, 'sale', v_date, 'فاکتور فروش ' || v_number || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''),
    'invoice', v_inv,
    pay.lines || jsonb_build_array(
      jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', v_due, 'customer_id', v_cust),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'sales'), 'credit', v_goods),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'shipping_income'), 'credit', v_ship),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'tax_payable'), 'credit', v_tax),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'cogs'), 'debit', round(v_cogs, 0)),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', round(v_cogs, 0))),
    v_key);
  UPDATE public.invoices SET posted_entry_id = v_entry WHERE seller_id = v_seller AND id = v_inv;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('invoice_id', v_inv, 'order_number', v_number, 'entry_id', v_entry, 'total', v_total,
                            'paid', pay.total, 'due', v_due, 'cost_of_goods', round(v_cogs, 0), 'reused', false);
END $$;

-- Return (goods back into stock, money back from the accounts it came in through) or cancel (a mistake: nothing happened).
CREATE FUNCTION public.acc_void_sale(p_invoice uuid, p_mode text, p_reason text, p_date date DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); i public.invoices%ROWTYPE; v_entry uuid; v_date date := coalesce(p_date, app.acc_today());
BEGIN
  PERFORM app.acc_require_owner();
  IF p_mode NOT IN ('returned', 'cancelled') THEN RAISE EXCEPTION 'returned or cancelled' USING ERRCODE = '22023'; END IF;
  SELECT * INTO i FROM public.invoices WHERE seller_id = v_seller AND id = p_invoice FOR UPDATE;
  IF NOT FOUND OR i.posted_entry_id IS NULL THEN RAISE EXCEPTION 'not an invoice of the books' USING ERRCODE = 'P0002'; END IF;
  IF i.status <> 'completed' THEN RAISE EXCEPTION 'this invoice is already %', i.status USING ERRCODE = '22023'; END IF;
  v_entry := app.acc_reverse(v_seller, i.posted_entry_id, CASE p_mode WHEN 'returned' THEN 'مرجوعی - ' ELSE 'ابطال - ' END || btrim(coalesce(p_reason, '')), v_date);
  PERFORM set_config('app.acc_posting', 'on', true);
  UPDATE public.invoices SET status = p_mode WHERE seller_id = v_seller AND id = p_invoice;
  IF p_mode = 'returned' THEN
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
    SELECT v_seller, it.product_id, 'return', it.quantity,
           CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END, it.cost_price, 'accounting', p_invoice
    FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = p_invoice;
  ELSE
    -- as with an imported cancelled invoice: it moved no stock
    DELETE FROM public.inventory_events WHERE seller_id = v_seller AND invoice_id = p_invoice;
  END IF;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('invoice_id', p_invoice, 'status', p_mode, 'reversal_entry_id', v_entry);
END $$;

-- ---- purchase --------------------------------------------------------------------------
-- p: {idempotency_key, date?, supplier_id, reference?, items:[{product_id, quantity, unit_cost}], shipping?, tax?, payments?, note?}
CREATE FUNCTION public.acc_purchase(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_seller uuid := app.require_seller(); v_key text := 'purchase:' || coalesce(p ->> 'idempotency_key', ''); v_date date := app.acc_date(p);
  v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; x jsonb; pr public.products%ROWTYPE; v_q integer; v_cost numeric;
  v_goods numeric := 0; v_ship numeric := app.acc_amount(p, 'shipping'); v_tax numeric := app.acc_amount(p, 'tax'); v_total numeric;
  pay record; v_due numeric; v_id uuid; v_no integer; v_entry uuid; v_landed numeric; v_onhand integer; v_items jsonb := '[]';
BEGIN
  IF length(v_key) < 16 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT pu.id, pu.purchase_no, pu.total_amount INTO v_id, v_no, v_total
    FROM public.acc_entries e JOIN public.acc_purchases pu ON pu.seller_id = e.seller_id AND pu.id = e.source_id
   WHERE e.seller_id = v_seller AND e.idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('purchase_id', v_id, 'purchase_no', v_no, 'total', v_total, 'reused', true); END IF;
  IF NOT EXISTS (SELECT 1 FROM public.suppliers WHERE seller_id = v_seller AND id = v_sup AND active) THEN
    RAISE EXCEPTION 'choose an active supplier' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(coalesce(p -> 'items', '[]')) = 0 THEN RAISE EXCEPTION 'a purchase needs at least one item' USING ERRCODE = '22023'; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(p -> 'items') LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer; v_cost := app.parse_amount(x ->> 'unit_cost');
    IF v_q IS NULL OR v_q <= 0 OR v_cost IS NULL OR v_cost < 0 THEN RAISE EXCEPTION 'invalid quantity or cost for %', pr.name USING ERRCODE = '22023'; END IF;
    v_goods := v_goods + v_q * v_cost;
    v_items := v_items || jsonb_build_object('product_id', pr.id, 'q', v_q, 'cost', v_cost);
  END LOOP;
  v_goods := round(v_goods, 0);
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'credit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the purchase total' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;

  v_no := app.acc_next_no(v_seller, 'purchase');
  v_id := gen_random_uuid();
  v_entry := app.acc_post(v_seller, 'purchase', v_date,
    'خرید شماره ' || v_no || coalesce(' (فاکتور ' || nullif(btrim(p ->> 'reference'), '') || ')', '') || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''),
    'purchase', v_id,
    jsonb_build_array(
      jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'debit', v_goods + v_ship),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'tax_payable'), 'debit', v_tax),
      jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'credit', v_due, 'supplier_id', v_sup)) || pay.lines,
    v_key);
  INSERT INTO public.acc_purchases (id, seller_id, purchase_no, supplier_id, purchase_date, reference, goods_amount, shipping, tax_amount,
                                    total_amount, paid_amount, entry_id, note, created_by)
  VALUES (v_id, v_seller, v_no, v_sup, v_date, nullif(btrim(p ->> 'reference'), ''), v_goods, v_ship, v_tax, v_total, pay.total, v_entry,
          nullif(btrim(p ->> 'note'), ''), app.current_user_id());
  PERFORM set_config('app.acc_posting', 'on', true);
  FOR x IN SELECT value FROM jsonb_array_elements(v_items) LOOP
    -- landed cost: the shipping spread over the goods by value
    v_landed := (x ->> 'cost')::numeric * CASE WHEN v_goods > 0 THEN (v_goods + v_ship) / v_goods ELSE 1 END;
    INSERT INTO public.acc_purchase_items (seller_id, purchase_id, product_id, quantity, unit_cost, landed_cost)
    VALUES (v_seller, v_id, (x ->> 'product_id')::uuid, (x ->> 'q')::integer, (x ->> 'cost')::numeric, round(v_landed, 2));
    -- moving average cost (stock below zero counts as zero)
    v_onhand := greatest(app.acc_on_hand(v_seller, (x ->> 'product_id')::uuid), 0);
    UPDATE public.products SET cost_price = round((v_onhand * cost_price + (x ->> 'q')::integer * v_landed) / (v_onhand + (x ->> 'q')::integer), 2)
     WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source)
    VALUES (v_seller, (x ->> 'product_id')::uuid, 'receipt', (x ->> 'q')::integer,
            CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END, round(v_landed, 2), 'accounting');
  END LOOP;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('purchase_id', v_id, 'purchase_no', v_no, 'entry_id', v_entry, 'total', v_total, 'paid', pay.total, 'due', v_due, 'reused', false);
END $$;

CREATE FUNCTION public.acc_void_purchase(p_purchase uuid, p_reason text, p_date date DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); pu public.acc_purchases%ROWTYPE; it record; v_entry uuid; v_onhand integer;
  v_date date := coalesce(p_date, app.acc_today());
BEGIN
  PERFORM app.acc_require_owner();
  SELECT * INTO pu FROM public.acc_purchases WHERE seller_id = v_seller AND id = p_purchase FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'purchase not found' USING ERRCODE = 'P0002'; END IF;
  IF pu.status = 'void' THEN RAISE EXCEPTION 'already void' USING ERRCODE = '22023'; END IF;
  v_entry := app.acc_reverse(v_seller, pu.entry_id, 'ابطال خرید ' || pu.purchase_no || ' - ' || btrim(coalesce(p_reason, '')), v_date);
  UPDATE public.acc_purchases SET status = 'void' WHERE seller_id = v_seller AND id = p_purchase;
  PERFORM set_config('app.acc_posting', 'on', true);
  FOR it IN SELECT * FROM public.acc_purchase_items WHERE seller_id = v_seller AND purchase_id = p_purchase LOOP
    v_onhand := app.acc_on_hand(v_seller, it.product_id);
    -- take the goods out of the average again (when what remains is still in stock)
    UPDATE public.products SET cost_price = CASE WHEN v_onhand - it.quantity > 0
             THEN greatest(round((v_onhand * cost_price - it.quantity * it.landed_cost) / (v_onhand - it.quantity), 2), 0) ELSE cost_price END
     WHERE seller_id = v_seller AND id = it.product_id;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source)
    VALUES (v_seller, it.product_id, 'adjustment', -it.quantity, CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END,
            it.landed_cost, 'accounting');
  END LOOP;
  PERFORM set_config('app.acc_posting', 'off', true);
  RETURN jsonb_build_object('purchase_id', p_purchase, 'status', 'void', 'reversal_entry_id', v_entry);
END $$;

-- ---- expense and money movements ---------------------------------------------------------
-- p: {idempotency_key, date?, account_id (an expense account), amount, paid_from? (money account) | supplier_id? (on account), note?}
CREATE FUNCTION public.acc_expense(p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_amt numeric := app.acc_amount(p, 'amount'); v_acc public.acc_accounts%ROWTYPE;
  v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_from uuid := nullif(p ->> 'paid_from', '')::uuid;
BEGIN
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT * INTO v_acc FROM public.acc_accounts WHERE seller_id = v_seller AND id = (p ->> 'account_id')::uuid AND kind = 'expense' AND active;
  IF NOT FOUND THEN RAISE EXCEPTION 'choose an active expense account' USING ERRCODE = '22023'; END IF;
  IF v_amt <= 0 THEN RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023'; END IF;
  IF num_nonnulls(v_sup, v_from) <> 1 THEN RAISE EXCEPTION 'paid from a money account, or owed to a supplier' USING ERRCODE = '22023'; END IF;
  RETURN app.acc_post(v_seller, 'expense', app.acc_date(p), v_acc.name || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''), NULL, NULL,
    jsonb_build_array(jsonb_build_object('account_id', v_acc.id, 'debit', v_amt),
      CASE WHEN v_from IS NOT NULL THEN jsonb_build_object('account_id', app.acc_money_account(v_seller, v_from), 'credit', v_amt)
           ELSE jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'credit', v_amt, 'supplier_id', v_sup) END),
    'expense:' || coalesce(p ->> 'idempotency_key', ''));
END $$;

-- p: {kind: receipt|payment|transfer|capital|owner_draw, idempotency_key, date?, amount, account_id (money),
--     to_account_id (transfer), customer_id (receipt), supplier_id (payment), note?}
CREATE FUNCTION public.acc_money(p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_kind text := p ->> 'kind'; v_amt numeric := app.acc_amount(p, 'amount');
  v_acc uuid; v_note text := coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''); v_cust uuid := nullif(p ->> 'customer_id', '')::uuid;
  v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_to uuid; v_lines jsonb; v_desc text;
BEGIN
  PERFORM app.acc_ensure_chart(v_seller);
  IF v_kind IN ('capital', 'owner_draw') THEN PERFORM app.acc_require_owner(); END IF;
  IF v_amt <= 0 THEN RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023'; END IF;
  v_acc := app.acc_money_account(v_seller, (p ->> 'account_id')::uuid);
  IF v_kind = 'receipt' THEN
    IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN RAISE EXCEPTION 'choose the customer' USING ERRCODE = '22023'; END IF;
    v_desc := 'دریافت از مشتری';
    v_lines := jsonb_build_array(jsonb_build_object('account_id', v_acc, 'debit', v_amt),
                                 jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'credit', v_amt, 'customer_id', v_cust));
  ELSIF v_kind = 'payment' THEN
    IF NOT EXISTS (SELECT 1 FROM public.suppliers WHERE seller_id = v_seller AND id = v_sup) THEN RAISE EXCEPTION 'choose the supplier' USING ERRCODE = '22023'; END IF;
    v_desc := 'پرداخت به تأمین‌کننده';
    v_lines := jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'debit', v_amt, 'supplier_id', v_sup),
                                 jsonb_build_object('account_id', v_acc, 'credit', v_amt));
  ELSIF v_kind = 'transfer' THEN
    v_to := app.acc_money_account(v_seller, (p ->> 'to_account_id')::uuid);
    IF v_to = v_acc THEN RAISE EXCEPTION 'choose two different accounts' USING ERRCODE = '22023'; END IF;
    v_desc := 'انتقال بین حساب‌ها';
    v_lines := jsonb_build_array(jsonb_build_object('account_id', v_to, 'debit', v_amt), jsonb_build_object('account_id', v_acc, 'credit', v_amt));
  ELSIF v_kind = 'capital' THEN
    v_desc := 'آورده سرمایه';
    v_lines := jsonb_build_array(jsonb_build_object('account_id', v_acc, 'debit', v_amt),
                                 jsonb_build_object('account_id', app.acc_account(v_seller, 'capital'), 'credit', v_amt));
  ELSIF v_kind = 'owner_draw' THEN
    v_desc := 'برداشت مالک';
    v_lines := jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'owner_draw'), 'debit', v_amt),
                                 jsonb_build_object('account_id', v_acc, 'credit', v_amt));
  ELSE
    RAISE EXCEPTION 'unknown kind %', v_kind USING ERRCODE = '22023';
  END IF;
  RETURN app.acc_post(v_seller, v_kind, app.acc_date(p), v_desc || v_note, NULL, NULL, v_lines, 'money:' || coalesce(p ->> 'idempotency_key', ''));
END $$;

-- ---- cheques ----------------------------------------------------------------------------
-- p: {direction: received|issued, idempotency_key, date?, cheque_number, bank_name?, amount, due_date, customer_id | supplier_id}
CREATE FUNCTION public.acc_cheque(p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_dir text := p ->> 'direction'; v_amt numeric := app.acc_amount(p, 'amount');
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_id uuid;
  v_key text := 'cheque:' || coalesce(p ->> 'idempotency_key', '');
BEGIN
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT source_id INTO v_id FROM public.acc_entries WHERE seller_id = v_seller AND idempotency_key = v_key;
  IF FOUND THEN RETURN v_id; END IF;
  IF v_amt <= 0 THEN RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023'; END IF;
  IF v_dir = 'received' AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust) THEN
    RAISE EXCEPTION 'a received cheque needs the customer' USING ERRCODE = '22023';
  END IF;
  IF v_dir = 'issued' AND NOT EXISTS (SELECT 1 FROM public.suppliers WHERE seller_id = v_seller AND id = v_sup) THEN
    RAISE EXCEPTION 'an issued cheque needs the supplier' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.acc_cheques (seller_id, direction, cheque_number, bank_name, amount, due_date, customer_id, supplier_id, created_by)
  VALUES (v_seller, v_dir, btrim(p ->> 'cheque_number'), nullif(btrim(p ->> 'bank_name'), ''), v_amt, (p ->> 'due_date')::date,
          CASE WHEN v_dir = 'received' THEN v_cust END, CASE WHEN v_dir = 'issued' THEN v_sup END, app.current_user_id())
  RETURNING id INTO v_id;
  PERFORM app.acc_post(v_seller, 'cheque', app.acc_date(p),
    CASE v_dir WHEN 'received' THEN 'چک دریافتی ' ELSE 'چک صادره ' END || btrim(p ->> 'cheque_number') || ' سررسید ' || (p ->> 'due_date'),
    'cheque', v_id,
    CASE v_dir WHEN 'received' THEN jsonb_build_array(
        jsonb_build_object('account_id', app.acc_account(v_seller, 'cheques_receivable'), 'debit', v_amt, 'customer_id', v_cust),
        jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'credit', v_amt, 'customer_id', v_cust))
      ELSE jsonb_build_array(
        jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'debit', v_amt, 'supplier_id', v_sup),
        jsonb_build_object('account_id', app.acc_account(v_seller, 'cheques_payable'), 'credit', v_amt, 'supplier_id', v_sup)) END,
    v_key);
  RETURN v_id;
END $$;

-- clear (money moves through p_account) or bounce (the debt is back on the party's account)
CREATE FUNCTION public.acc_settle_cheque(p_cheque uuid, p_action text, p_account uuid DEFAULT NULL, p_date date DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); c public.acc_cheques%ROWTYPE; v_date date := coalesce(p_date, app.acc_today()); v_lines jsonb; v_acc uuid;
BEGIN
  SELECT * INTO c FROM public.acc_cheques WHERE seller_id = v_seller AND id = p_cheque FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'cheque not found' USING ERRCODE = 'P0002'; END IF;
  IF c.status <> 'open' THEN RAISE EXCEPTION 'this cheque is already %', c.status USING ERRCODE = '22023'; END IF;
  IF p_action = 'clear' THEN
    v_acc := app.acc_money_account(v_seller, p_account);
    v_lines := CASE c.direction WHEN 'received' THEN jsonb_build_array(
        jsonb_build_object('account_id', v_acc, 'debit', c.amount),
        jsonb_build_object('account_id', app.acc_account(v_seller, 'cheques_receivable'), 'credit', c.amount, 'customer_id', c.customer_id))
      ELSE jsonb_build_array(
        jsonb_build_object('account_id', app.acc_account(v_seller, 'cheques_payable'), 'debit', c.amount, 'supplier_id', c.supplier_id),
        jsonb_build_object('account_id', v_acc, 'credit', c.amount)) END;
  ELSIF p_action = 'bounce' THEN
    v_lines := CASE c.direction WHEN 'received' THEN jsonb_build_array(
        jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', c.amount, 'customer_id', c.customer_id),
        jsonb_build_object('account_id', app.acc_account(v_seller, 'cheques_receivable'), 'credit', c.amount, 'customer_id', c.customer_id))
      ELSE jsonb_build_array(
        jsonb_build_object('account_id', app.acc_account(v_seller, 'cheques_payable'), 'debit', c.amount, 'supplier_id', c.supplier_id),
        jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'credit', c.amount, 'supplier_id', c.supplier_id)) END;
  ELSE
    RAISE EXCEPTION 'clear or bounce' USING ERRCODE = '22023';
  END IF;
  UPDATE public.acc_cheques SET status = CASE p_action WHEN 'clear' THEN 'cleared' ELSE 'bounced' END, settled_on = v_date
   WHERE seller_id = v_seller AND id = p_cheque;
  RETURN app.acc_post(v_seller, 'cheque', v_date,
    CASE WHEN p_action = 'clear' THEN 'وصول چک ' ELSE 'برگشت چک ' END || c.cheque_number, 'cheque', c.id, v_lines, 'cheque-' || p_action || ':' || c.id);
END $$;

-- ---- opening balances, stock count, cash close --------------------------------------------
-- p: {idempotency_key, date, money:[{account_id, amount}], customers:[{customer_id, amount}], suppliers:[{supplier_id, amount}],
--     stock:[{product_id, quantity, unit_cost}]}   Whatever does not balance goes to capital.
CREATE FUNCTION public.acc_opening(p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_date date := app.acc_date(p); x jsonb; v_lines jsonb := '[]'; v_dr numeric := 0; v_cr numeric := 0;
  v numeric; v_stock numeric := 0; v_q integer; v_cost numeric; v_onhand integer; v_key text := 'opening:' || coalesce(p ->> 'idempotency_key', ''); v_id uuid;
BEGIN
  PERFORM app.acc_require_owner();
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT id INTO v_id FROM public.acc_entries WHERE seller_id = v_seller AND idempotency_key = v_key;
  IF FOUND THEN RETURN v_id; END IF;
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'money', '[]')) LOOP
    v := app.acc_amount(x, 'amount'); CONTINUE WHEN v = 0;
    v_lines := v_lines || jsonb_build_object('account_id', app.acc_money_account(v_seller, (x ->> 'account_id')::uuid), 'debit', v); v_dr := v_dr + v;
  END LOOP;
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'customers', '[]')) LOOP
    v := app.acc_amount(x, 'amount'); CONTINUE WHEN v = 0;
    IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = (x ->> 'customer_id')::uuid) THEN RAISE EXCEPTION 'unknown customer' USING ERRCODE = 'P0002'; END IF;
    v_lines := v_lines || jsonb_build_object('account_id', app.acc_account(v_seller, 'receivable'), 'debit', v, 'customer_id', x ->> 'customer_id'); v_dr := v_dr + v;
  END LOOP;
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'suppliers', '[]')) LOOP
    v := app.acc_amount(x, 'amount'); CONTINUE WHEN v = 0;
    IF NOT EXISTS (SELECT 1 FROM public.suppliers WHERE seller_id = v_seller AND id = (x ->> 'supplier_id')::uuid) THEN RAISE EXCEPTION 'unknown supplier' USING ERRCODE = 'P0002'; END IF;
    v_lines := v_lines || jsonb_build_object('account_id', app.acc_account(v_seller, 'payable'), 'credit', v, 'supplier_id', x ->> 'supplier_id'); v_cr := v_cr + v;
  END LOOP;
  PERFORM set_config('app.acc_posting', 'on', true);
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'stock', '[]')) LOOP
    v_q := (x ->> 'quantity')::integer; v_cost := app.parse_amount(x ->> 'unit_cost');
    CONTINUE WHEN coalesce(v_q, 0) = 0;
    IF v_q < 0 OR v_cost IS NULL OR v_cost < 0 THEN RAISE EXCEPTION 'invalid opening stock' USING ERRCODE = '22023'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid) THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_onhand := greatest(app.acc_on_hand(v_seller, (x ->> 'product_id')::uuid), 0);
    UPDATE public.products SET cost_price = round((v_onhand * cost_price + v_q * v_cost) / (v_onhand + v_q), 2)
     WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source)
    VALUES (v_seller, (x ->> 'product_id')::uuid, 'receipt', v_q, app.day_start(v_date), v_cost, 'accounting');
    v_stock := v_stock + v_q * v_cost;
  END LOOP;
  PERFORM set_config('app.acc_posting', 'off', true);
  v_stock := round(v_stock, 0);
  IF v_stock > 0 THEN v_lines := v_lines || jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'debit', v_stock); v_dr := v_dr + v_stock; END IF;
  IF v_dr = v_cr AND v_dr = 0 THEN RAISE EXCEPTION 'nothing to open' USING ERRCODE = '22023'; END IF;
  v_lines := v_lines || CASE WHEN v_dr >= v_cr THEN jsonb_build_object('account_id', app.acc_account(v_seller, 'capital'), 'credit', v_dr - v_cr)
                             ELSE jsonb_build_object('account_id', app.acc_account(v_seller, 'capital'), 'debit', v_cr - v_dr) END;
  RETURN app.acc_post(v_seller, 'opening', v_date, 'مانده‌های افتتاحیه', NULL, NULL, v_lines, v_key);
END $$;

-- counted quantity of one product -> stock adjustment at the average cost
CREATE FUNCTION public.acc_stock_count(p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); pr public.products%ROWTYPE; v_counted integer := (p ->> 'counted')::integer; v_onhand integer;
  v_diff integer; v_amt numeric; v_date date := app.acc_date(p); v_entry uuid; v_key text := 'count:' || coalesce(p ->> 'idempotency_key', '');
BEGIN
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT id INTO v_entry FROM public.acc_entries WHERE seller_id = v_seller AND idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('entry_id', v_entry, 'reused', true); END IF;
  SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  IF v_counted IS NULL OR v_counted < 0 THEN RAISE EXCEPTION 'the counted quantity is a whole number, zero or more' USING ERRCODE = '22023'; END IF;
  v_onhand := app.acc_on_hand(v_seller, pr.id);
  v_diff := v_counted - v_onhand;
  IF v_diff = 0 THEN RETURN jsonb_build_object('difference', 0, 'on_hand', v_onhand); END IF;
  v_amt := round(abs(v_diff) * pr.cost_price, 0);
  PERFORM set_config('app.acc_posting', 'on', true);
  INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source)
  VALUES (v_seller, pr.id, 'adjustment', v_diff, CASE WHEN v_date = app.acc_today() THEN now() ELSE app.day_start(v_date) + interval '12 hours' END, pr.cost_price, 'accounting');
  PERFORM set_config('app.acc_posting', 'off', true);
  IF v_amt > 0 THEN
    v_entry := app.acc_post(v_seller, 'stock_adjustment', v_date,
      'شمارش انبار ' || pr.name || ': ' || v_onhand || ' -> ' || v_counted || coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''), NULL, NULL,
      CASE WHEN v_diff < 0 THEN jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory_adjustment'), 'debit', v_amt),
                                                  jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', v_amt))
           ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'debit', v_amt),
                                  jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory_adjustment'), 'credit', v_amt)) END,
      v_key);
  END IF;
  RETURN jsonb_build_object('difference', v_diff, 'on_hand', v_onhand, 'counted', v_counted, 'amount', v_amt, 'entry_id', v_entry);
END $$;

-- end of day: counted cash vs the book balance of a cash account; the difference is over/short
CREATE FUNCTION public.acc_cash_close(p_account uuid, p_counted numeric, p_date date DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_date date := coalesce(p_date, app.acc_today()); v_book numeric; v_diff numeric; v_entry uuid; v_id uuid;
  v_counted numeric := round(p_counted, 0);
BEGIN
  PERFORM app.acc_ensure_chart(v_seller);
  IF NOT EXISTS (SELECT 1 FROM public.acc_accounts WHERE seller_id = v_seller AND id = p_account AND kind = 'cash' AND active) THEN
    RAISE EXCEPTION 'choose an active cash account' USING ERRCODE = '22023';
  END IF;
  IF v_counted IS NULL OR v_counted < 0 THEN RAISE EXCEPTION 'the counted amount is zero or more' USING ERRCODE = '22023'; END IF;
  SELECT coalesce(sum(l.debit - l.credit), 0) INTO v_book
    FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
   WHERE l.seller_id = v_seller AND l.account_id = p_account AND e.entry_date <= v_date;
  v_diff := v_counted - v_book;
  INSERT INTO public.acc_cash_closes (seller_id, account_id, close_date, book_balance, counted, difference, created_by)
  VALUES (v_seller, p_account, v_date, v_book, v_counted, v_diff, app.current_user_id())
  RETURNING id INTO v_id;
  IF v_diff <> 0 THEN
    v_entry := app.acc_post(v_seller, 'cash_close', v_date, CASE WHEN v_diff > 0 THEN 'اضافه صندوق' ELSE 'کسری صندوق' END, 'cash_close', v_id,
      CASE WHEN v_diff > 0 THEN jsonb_build_array(jsonb_build_object('account_id', p_account, 'debit', v_diff),
                                                  jsonb_build_object('account_id', app.acc_account(v_seller, 'cash_over_short'), 'credit', v_diff))
           ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'cash_over_short'), 'debit', -v_diff),
                                  jsonb_build_object('account_id', p_account, 'credit', -v_diff)) END,
      'cash-close:' || v_id);
    UPDATE public.acc_cash_closes SET entry_id = v_entry WHERE seller_id = v_seller AND id = v_id;
  END IF;
  RETURN jsonb_build_object('close_id', v_id, 'book_balance', v_book, 'counted', v_counted, 'difference', v_diff, 'entry_id', v_entry);
END $$;

-- ---- reads for everyone who records ----------------------------------------------------------
-- An invoice of the books for printing: items, how it was paid, what is still due.
CREATE FUNCTION public.acc_invoice_view(p_invoice uuid) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT jsonb_build_object(
    'invoice', jsonb_build_object('id', i.id, 'order_number', i.order_number, 'status', i.status, 'purchased_at', i.purchased_at,
                                  'subtotal', i.subtotal, 'discount_amount', i.discount_amount, 'shipping_cost', i.shipping_cost,
                                  'tax_amount', i.tax_amount, 'total_amount', i.total_amount),
    'seller', (SELECT s.name FROM public.sellers s WHERE s.id = i.seller_id),
    'customer', (SELECT jsonb_build_object('name', coalesce(nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''), c.code), 'phone', c.phone)
                   FROM public.customers c WHERE c.seller_id = i.seller_id AND c.id = i.customer_id),
    'items', (SELECT jsonb_agg(jsonb_build_object('name', pr.name, 'sku', pr.sku, 'quantity', it.quantity, 'unit_price', it.unit_price,
                                                  'discount_amount', it.discount_amount, 'amount', it.quantity * it.unit_price - it.discount_amount) ORDER BY pr.name)
                FROM public.invoice_items it JOIN public.products pr ON pr.seller_id = it.seller_id AND pr.id = it.product_id
               WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id),
    'payments', (SELECT coalesce(jsonb_agg(jsonb_build_object('account', a.name, 'amount', l.debit) ORDER BY l.line_no), '[]')
                   FROM public.acc_lines l JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
                  WHERE l.seller_id = i.seller_id AND l.entry_id = i.posted_entry_id AND a.kind IN ('cash', 'bank', 'pos') AND l.debit > 0),
    'due', (SELECT coalesce(sum(l.debit), 0) FROM public.acc_lines l JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
             WHERE l.seller_id = i.seller_id AND l.entry_id = i.posted_entry_id AND a.kind = 'receivable'))
  FROM public.invoices i
  WHERE i.seller_id = (SELECT app.require_seller()) AND i.id = p_invoice AND i.posted_entry_id IS NOT NULL
$$;

-- Recent documents: the owner sees all, staff see what they recorded themselves.
CREATE FUNCTION public.acc_recent(p_limit integer DEFAULT 30)
RETURNS TABLE (entry_id uuid, entry_no integer, entry_date date, kind text, description text, amount numeric, reversed boolean,
               source_type text, source_id uuid, created_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT e.id, e.entry_no, e.entry_date, e.kind, e.description,
         (SELECT sum(l.debit) FROM public.acc_lines l WHERE l.seller_id = e.seller_id AND l.entry_id = e.id),
         EXISTS (SELECT 1 FROM public.acc_entries r WHERE r.seller_id = e.seller_id AND r.reverses_id = e.id),
         e.source_type, e.source_id, e.created_at
  FROM public.acc_entries e
  WHERE e.seller_id = (SELECT app.require_seller())
    AND (coalesce(app.current_seller_role(), '') = 'owner' OR e.created_by = app.current_user_id())
  ORDER BY e.entry_no DESC
  LIMIT greatest(1, least(p_limit, 200))
$$;

-- Money accounts with their balances (staff see the till they count; the owner sees all).
CREATE FUNCTION public.acc_money_balances() RETURNS TABLE (account_id uuid, code text, name text, kind text, balance numeric)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT a.id, a.code, a.name, a.kind, coalesce(sum(l.debit - l.credit), 0)
  FROM public.acc_accounts a LEFT JOIN public.acc_lines l ON l.seller_id = a.seller_id AND l.account_id = a.id
  WHERE a.seller_id = (SELECT app.require_seller()) AND a.kind IN ('cash', 'bank', 'pos') AND a.active
    AND (coalesce(app.current_seller_role(), '') = 'owner' OR a.kind = 'cash')
  GROUP BY a.id ORDER BY a.code
$$;

CREATE OR REPLACE FUNCTION app.import_invoice_row(p_seller uuid, r jsonb, p_seen text[], p_tz text, p_currency text, OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_rate numeric;  v_status text;  v_at timestamptz;  v_cust uuid;  v_raw text;
  v_ship numeric;  v_tax numeric;  v_extra numeric;  v_given_total numeric;
  v_sub numeric := 0;  v_disc numeric := 0;  v_profit numeric := 0;  v_total numeric;
  it jsonb;  p public.products%ROWTYPE;  v_q integer;  v_price numeric;  v_idisc numeric;  v_cost numeric;
  v_items jsonb := '[]'::jsonb;
  cur public.invoices%ROWTYPE;  v_inv uuid;  v_linked boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := nullif(btrim(app.normalize_digits(r ->> 'order_number')), '');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_order_number', 'order_number', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_rate := app.currency_rate(r ->> 'currency', p_currency);
  IF v_rate IS NULL THEN
    issues := issues || app.issue('error', 'unsupported_currency', 'currency', r ->> 'currency'); fatal := true; outcome := 'error'; RETURN;
  END IF;

  v_status := CASE lower(btrim(coalesce(r ->> 'status', 'completed')))
    WHEN 'completed' THEN 'completed' WHEN 'complete' THEN 'completed' WHEN 'paid' THEN 'completed' WHEN 'تکمیل‌شده' THEN 'completed' WHEN 'تکمیل شده' THEN 'completed'
    WHEN 'cancelled' THEN 'cancelled' WHEN 'canceled' THEN 'cancelled' WHEN 'لغو' THEN 'cancelled' WHEN 'لغوشده' THEN 'cancelled' WHEN 'لغو شده' THEN 'cancelled'
    WHEN 'returned' THEN 'returned' WHEN 'refunded' THEN 'returned' WHEN 'مرجوع' THEN 'returned' WHEN 'مرجوعی' THEN 'returned'
    WHEN 'fraudulent' THEN 'fraudulent' WHEN 'fraud' THEN 'fraudulent' WHEN 'تقلبی' THEN 'fraudulent'
    WHEN 'invalid' THEN 'invalid' WHEN 'نامعتبر' THEN 'invalid' END;
  IF v_status IS NULL THEN issues := issues || app.issue('error', 'invalid_status', 'status', r ->> 'status'); fatal := true; END IF;

  v_raw := btrim(app.normalize_digits(coalesce(r ->> 'purchased_at', '')));
  BEGIN
    -- a time without offset is local time of the seller (business calendar), not UTC
    v_at := CASE WHEN v_raw ~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN v_raw::timestamptz
                 ELSE v_raw::timestamp AT TIME ZONE p_tz END;
  EXCEPTION WHEN OTHERS THEN v_at := NULL;
  END;
  IF v_at IS NULL THEN issues := issues || app.issue('error', 'invalid_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  ELSIF v_at > now() + interval '1 day' THEN issues := issues || app.issue('error', 'future_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  END IF;

  IF nullif(btrim(r ->> 'customer_code'), '') IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = p_seller AND code = app.normalize_code(r ->> 'customer_code');
    IF v_cust IS NULL THEN issues := issues || app.issue('error', 'unknown_customer', 'customer_code', app.normalize_code(r ->> 'customer_code')); fatal := true; END IF;
  END IF;

  v_ship  := coalesce(app.parse_amount(r ->> 'shipping_cost'), 0) * v_rate;
  v_tax   := coalesce(app.parse_amount(r ->> 'tax_amount'), 0) * v_rate;
  v_extra := coalesce(app.parse_amount(r ->> 'discount_amount'), 0) * v_rate;       -- invoice-level discount
  v_given_total := app.parse_amount(r ->> 'total_amount') * v_rate;

  IF jsonb_typeof(r -> 'items') IS DISTINCT FROM 'array' OR jsonb_array_length(r -> 'items') = 0 THEN
    issues := issues || app.issue('error', 'missing_items', 'items', NULL); fatal := true;
  ELSE
    FOR it IN SELECT value FROM jsonb_array_elements(r -> 'items') LOOP
      SELECT * INTO p FROM public.products WHERE seller_id = p_seller AND sku = app.normalize_sku(it ->> 'sku');
      IF NOT FOUND THEN
        issues := issues || app.issue('error', 'unknown_product', 'sku', app.normalize_sku(it ->> 'sku')); fatal := true; CONTINUE;
      END IF;
      v_q := CASE WHEN app.parse_amount(it ->> 'quantity') = trunc(app.parse_amount(it ->> 'quantity')) THEN app.parse_amount(it ->> 'quantity')::integer END;
      v_price := app.parse_amount(it ->> 'unit_price') * v_rate;
      v_idisc := coalesce(app.parse_amount(it ->> 'discount_amount'), 0) * v_rate;
      v_cost  := coalesce(app.parse_amount(it ->> 'unit_cost') * v_rate, p.cost_price);
      IF v_q IS NULL OR v_q <= 0 THEN issues := issues || app.issue('error', 'invalid_quantity', 'quantity', it ->> 'quantity'); fatal := true; CONTINUE; END IF;
      IF v_price IS NULL THEN issues := issues || app.issue('error', 'invalid_amount', 'unit_price', it ->> 'unit_price'); fatal := true; CONTINUE; END IF;
      IF v_idisc > v_q * v_price THEN issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', it ->> 'discount_amount'); fatal := true; CONTINUE; END IF;
      IF NOT p.is_active THEN issues := issues || app.issue('warning', 'inactive_product', 'sku', p.sku); END IF;
      v_items := v_items || jsonb_build_object('product_id', p.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', v_cost);
      v_sub := v_sub + v_q * v_price;  v_disc := v_disc + v_idisc;  v_profit := v_profit + (v_q * v_price - v_idisc - v_q * v_cost);
    END LOOP;
  END IF;
  IF fatal THEN outcome := 'error'; RETURN; END IF;

  IF v_extra > v_sub - v_disc THEN
    issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', r ->> 'discount_amount'); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_disc := v_disc + v_extra;  v_profit := v_profit - v_extra;
  v_total := v_sub - v_disc + v_ship + v_tax;
  IF v_given_total IS NOT NULL AND abs(v_given_total - v_total) > 1 THEN
    issues := issues || app.issue('warning', 'total_mismatch', 'total_amount', v_given_total::text || ' != ' || v_total::text);
  END IF;

  SELECT * INTO cur FROM public.invoices WHERE seller_id = p_seller AND order_number = key FOR UPDATE;
  -- an invoice of the books (accounting, 0061) is never overwritten by an import
  IF FOUND AND cur.posted_entry_id IS NOT NULL THEN
    issues := issues || app.issue('error', 'invoice_in_accounting', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF FOUND THEN
    v_inv := cur.id;
    v_linked := EXISTS (SELECT 1 FROM public.inventory_events e WHERE e.seller_id = p_seller AND e.invoice_id = v_inv);
    UPDATE public.invoices SET customer_id = coalesce(v_cust, customer_id), status = v_status, subtotal = v_sub,
      discount_amount = v_disc, shipping_cost = v_ship, tax_amount = v_tax, total_amount = v_total,
      net_profit = v_profit, purchased_at = v_at
    WHERE seller_id = p_seller AND id = v_inv;
    DELETE FROM public.invoice_items WHERE seller_id = p_seller AND invoice_id = v_inv;
    outcome := 'updated';
    IF NOT v_linked AND cur.status IN ('completed', 'returned') THEN
      -- stock for this invoice was recorded elsewhere; do not move it twice
      issues := issues || app.issue('warning', 'stock_not_synced', 'order_number', key);
    END IF;
  ELSE
    INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost,
                                 tax_amount, total_amount, net_profit, purchased_at)
    VALUES (p_seller, v_cust, key, v_status, v_sub, v_disc, v_ship, v_tax, v_total, v_profit, v_at)
    RETURNING id INTO v_inv;
    v_linked := true;
    outcome := 'inserted';
  END IF;

  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT p_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric,
         (i ->> 'cost')::numeric, (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;

  -- stock moves follow the invoice: sale for completed/returned, plus the return; cancelled/fraud/invalid move nothing
  IF v_linked THEN
    DELETE FROM public.inventory_events WHERE seller_id = p_seller AND invoice_id = v_inv;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
    SELECT p_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status IN ('completed', 'returned')
    UNION ALL
    SELECT p_seller, (i ->> 'product_id')::uuid, 'return', (i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status = 'returned';
  END IF;
END
$function$;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.acc_sale(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_void_sale(uuid, text, text, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_purchase(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_void_purchase(uuid, text, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_expense(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_money(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_cheque(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_settle_cheque(uuid, text, uuid, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_opening(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_stock_count(jsonb) OWNER TO app_definer;
ALTER FUNCTION public.acc_cash_close(uuid, numeric, date) OWNER TO app_definer;
ALTER FUNCTION public.acc_invoice_view(uuid) OWNER TO app_definer;
ALTER FUNCTION public.acc_recent(integer) OWNER TO app_definer;
ALTER FUNCTION public.acc_money_balances() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.acc_sale(jsonb), public.acc_void_sale(uuid, text, text, date), public.acc_purchase(jsonb), public.acc_void_purchase(uuid, text, date), public.acc_expense(jsonb), public.acc_money(jsonb), public.acc_cheque(jsonb), public.acc_settle_cheque(uuid, text, uuid, date), public.acc_opening(jsonb), public.acc_stock_count(jsonb), public.acc_cash_close(uuid, numeric, date), public.acc_invoice_view(uuid), public.acc_recent(integer), public.acc_money_balances(), app.acc_today(), app.acc_on_hand(uuid, uuid), app.acc_money_account(uuid, uuid), app.acc_amount(jsonb, text), app.acc_date(jsonb), app.acc_payment_lines(uuid, jsonb, text), app.acc_posting(), app.acc_guard_invoice(), app.acc_guard_lines() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.acc_sale(jsonb), public.acc_void_sale(uuid, text, text, date), public.acc_purchase(jsonb), public.acc_void_purchase(uuid, text, date), public.acc_expense(jsonb), public.acc_money(jsonb), public.acc_cheque(jsonb), public.acc_settle_cheque(uuid, text, uuid, date), public.acc_opening(jsonb), public.acc_stock_count(jsonb), public.acc_cash_close(uuid, numeric, date), public.acc_invoice_view(uuid), public.acc_recent(integer), public.acc_money_balances() TO authenticated;
GRANT EXECUTE ON FUNCTION app.acc_today(), app.acc_on_hand(uuid, uuid), app.acc_money_account(uuid, uuid), app.acc_amount(jsonb, text), app.acc_date(jsonb), app.acc_payment_lines(uuid, jsonb, text) TO app_definer;
GRANT EXECUTE ON FUNCTION app.acc_posting(), app.acc_guard_invoice(), app.acc_guard_lines() TO app_definer, authenticated;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.invoices WHERE posted_entry_id IS NOT NULL) OR EXISTS (SELECT 1 FROM public.inventory_events WHERE source = 'accounting')
      OR EXISTS (SELECT 1 FROM public.acc_purchases) OR EXISTS (SELECT 1 FROM public.acc_cheques) OR EXISTS (SELECT 1 FROM public.acc_cash_closes))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0061: accounting documents exist (export them, then use --allow-data-loss)';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION app.import_invoice_row(p_seller uuid, r jsonb, p_seen text[], p_tz text, p_currency text, OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_rate numeric;  v_status text;  v_at timestamptz;  v_cust uuid;  v_raw text;
  v_ship numeric;  v_tax numeric;  v_extra numeric;  v_given_total numeric;
  v_sub numeric := 0;  v_disc numeric := 0;  v_profit numeric := 0;  v_total numeric;
  it jsonb;  p public.products%ROWTYPE;  v_q integer;  v_price numeric;  v_idisc numeric;  v_cost numeric;
  v_items jsonb := '[]'::jsonb;
  cur public.invoices%ROWTYPE;  v_inv uuid;  v_linked boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := nullif(btrim(app.normalize_digits(r ->> 'order_number')), '');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_order_number', 'order_number', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'order_number', key); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_rate := app.currency_rate(r ->> 'currency', p_currency);
  IF v_rate IS NULL THEN
    issues := issues || app.issue('error', 'unsupported_currency', 'currency', r ->> 'currency'); fatal := true; outcome := 'error'; RETURN;
  END IF;

  v_status := CASE lower(btrim(coalesce(r ->> 'status', 'completed')))
    WHEN 'completed' THEN 'completed' WHEN 'complete' THEN 'completed' WHEN 'paid' THEN 'completed' WHEN 'تکمیل‌شده' THEN 'completed' WHEN 'تکمیل شده' THEN 'completed'
    WHEN 'cancelled' THEN 'cancelled' WHEN 'canceled' THEN 'cancelled' WHEN 'لغو' THEN 'cancelled' WHEN 'لغوشده' THEN 'cancelled' WHEN 'لغو شده' THEN 'cancelled'
    WHEN 'returned' THEN 'returned' WHEN 'refunded' THEN 'returned' WHEN 'مرجوع' THEN 'returned' WHEN 'مرجوعی' THEN 'returned'
    WHEN 'fraudulent' THEN 'fraudulent' WHEN 'fraud' THEN 'fraudulent' WHEN 'تقلبی' THEN 'fraudulent'
    WHEN 'invalid' THEN 'invalid' WHEN 'نامعتبر' THEN 'invalid' END;
  IF v_status IS NULL THEN issues := issues || app.issue('error', 'invalid_status', 'status', r ->> 'status'); fatal := true; END IF;

  v_raw := btrim(app.normalize_digits(coalesce(r ->> 'purchased_at', '')));
  BEGIN
    -- a time without offset is local time of the seller (business calendar), not UTC
    v_at := CASE WHEN v_raw ~ '(Z|z|[+-][0-9]{2}(:?[0-9]{2})?)$' THEN v_raw::timestamptz
                 ELSE v_raw::timestamp AT TIME ZONE p_tz END;
  EXCEPTION WHEN OTHERS THEN v_at := NULL;
  END;
  IF v_at IS NULL THEN issues := issues || app.issue('error', 'invalid_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  ELSIF v_at > now() + interval '1 day' THEN issues := issues || app.issue('error', 'future_date', 'purchased_at', left(v_raw, 40)); fatal := true;
  END IF;

  IF nullif(btrim(r ->> 'customer_code'), '') IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = p_seller AND code = app.normalize_code(r ->> 'customer_code');
    IF v_cust IS NULL THEN issues := issues || app.issue('error', 'unknown_customer', 'customer_code', app.normalize_code(r ->> 'customer_code')); fatal := true; END IF;
  END IF;

  v_ship  := coalesce(app.parse_amount(r ->> 'shipping_cost'), 0) * v_rate;
  v_tax   := coalesce(app.parse_amount(r ->> 'tax_amount'), 0) * v_rate;
  v_extra := coalesce(app.parse_amount(r ->> 'discount_amount'), 0) * v_rate;       -- invoice-level discount
  v_given_total := app.parse_amount(r ->> 'total_amount') * v_rate;

  IF jsonb_typeof(r -> 'items') IS DISTINCT FROM 'array' OR jsonb_array_length(r -> 'items') = 0 THEN
    issues := issues || app.issue('error', 'missing_items', 'items', NULL); fatal := true;
  ELSE
    FOR it IN SELECT value FROM jsonb_array_elements(r -> 'items') LOOP
      SELECT * INTO p FROM public.products WHERE seller_id = p_seller AND sku = app.normalize_sku(it ->> 'sku');
      IF NOT FOUND THEN
        issues := issues || app.issue('error', 'unknown_product', 'sku', app.normalize_sku(it ->> 'sku')); fatal := true; CONTINUE;
      END IF;
      v_q := CASE WHEN app.parse_amount(it ->> 'quantity') = trunc(app.parse_amount(it ->> 'quantity')) THEN app.parse_amount(it ->> 'quantity')::integer END;
      v_price := app.parse_amount(it ->> 'unit_price') * v_rate;
      v_idisc := coalesce(app.parse_amount(it ->> 'discount_amount'), 0) * v_rate;
      v_cost  := coalesce(app.parse_amount(it ->> 'unit_cost') * v_rate, p.cost_price);
      IF v_q IS NULL OR v_q <= 0 THEN issues := issues || app.issue('error', 'invalid_quantity', 'quantity', it ->> 'quantity'); fatal := true; CONTINUE; END IF;
      IF v_price IS NULL THEN issues := issues || app.issue('error', 'invalid_amount', 'unit_price', it ->> 'unit_price'); fatal := true; CONTINUE; END IF;
      IF v_idisc > v_q * v_price THEN issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', it ->> 'discount_amount'); fatal := true; CONTINUE; END IF;
      IF NOT p.is_active THEN issues := issues || app.issue('warning', 'inactive_product', 'sku', p.sku); END IF;
      v_items := v_items || jsonb_build_object('product_id', p.id, 'q', v_q, 'price', v_price, 'disc', v_idisc, 'cost', v_cost);
      v_sub := v_sub + v_q * v_price;  v_disc := v_disc + v_idisc;  v_profit := v_profit + (v_q * v_price - v_idisc - v_q * v_cost);
    END LOOP;
  END IF;
  IF fatal THEN outcome := 'error'; RETURN; END IF;

  IF v_extra > v_sub - v_disc THEN
    issues := issues || app.issue('error', 'invalid_discount', 'discount_amount', r ->> 'discount_amount'); fatal := true; outcome := 'error'; RETURN;
  END IF;
  v_disc := v_disc + v_extra;  v_profit := v_profit - v_extra;
  v_total := v_sub - v_disc + v_ship + v_tax;
  IF v_given_total IS NOT NULL AND abs(v_given_total - v_total) > 1 THEN
    issues := issues || app.issue('warning', 'total_mismatch', 'total_amount', v_given_total::text || ' != ' || v_total::text);
  END IF;

  SELECT * INTO cur FROM public.invoices WHERE seller_id = p_seller AND order_number = key FOR UPDATE;
  IF FOUND THEN
    v_inv := cur.id;
    v_linked := EXISTS (SELECT 1 FROM public.inventory_events e WHERE e.seller_id = p_seller AND e.invoice_id = v_inv);
    UPDATE public.invoices SET customer_id = coalesce(v_cust, customer_id), status = v_status, subtotal = v_sub,
      discount_amount = v_disc, shipping_cost = v_ship, tax_amount = v_tax, total_amount = v_total,
      net_profit = v_profit, purchased_at = v_at
    WHERE seller_id = p_seller AND id = v_inv;
    DELETE FROM public.invoice_items WHERE seller_id = p_seller AND invoice_id = v_inv;
    outcome := 'updated';
    IF NOT v_linked AND cur.status IN ('completed', 'returned') THEN
      -- stock for this invoice was recorded elsewhere; do not move it twice
      issues := issues || app.issue('warning', 'stock_not_synced', 'order_number', key);
    END IF;
  ELSE
    INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost,
                                 tax_amount, total_amount, net_profit, purchased_at)
    VALUES (p_seller, v_cust, key, v_status, v_sub, v_disc, v_ship, v_tax, v_total, v_profit, v_at)
    RETURNING id INTO v_inv;
    v_linked := true;
    outcome := 'inserted';
  END IF;

  INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
  SELECT p_seller, v_inv, (i ->> 'product_id')::uuid, (i ->> 'q')::integer, (i ->> 'price')::numeric, (i ->> 'disc')::numeric,
         (i ->> 'cost')::numeric, (i ->> 'q')::integer * (i ->> 'price')::numeric - (i ->> 'disc')::numeric - (i ->> 'q')::integer * (i ->> 'cost')::numeric
  FROM jsonb_array_elements(v_items) i;

  -- stock moves follow the invoice: sale for completed/returned, plus the return; cancelled/fraud/invalid move nothing
  IF v_linked THEN
    DELETE FROM public.inventory_events WHERE seller_id = p_seller AND invoice_id = v_inv;
    INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, unit_cost, source, invoice_id)
    SELECT p_seller, (i ->> 'product_id')::uuid, 'sale', -(i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status IN ('completed', 'returned')
    UNION ALL
    SELECT p_seller, (i ->> 'product_id')::uuid, 'return', (i ->> 'q')::integer, v_at, (i ->> 'cost')::numeric, 'invoice', v_inv
      FROM jsonb_array_elements(v_items) i WHERE v_status = 'returned';
  END IF;
END
$function$;
DROP FUNCTION IF EXISTS app.acc_payment_lines(uuid, jsonb, text);
DROP FUNCTION IF EXISTS app.acc_date(jsonb);
DROP FUNCTION IF EXISTS app.acc_amount(jsonb, text);
DROP FUNCTION IF EXISTS app.acc_money_account(uuid, uuid);
DROP FUNCTION IF EXISTS app.acc_on_hand(uuid, uuid);
DROP FUNCTION IF EXISTS app.acc_today();
DROP FUNCTION IF EXISTS public.acc_money_balances();
DROP FUNCTION IF EXISTS public.acc_recent(integer);
DROP FUNCTION IF EXISTS public.acc_invoice_view(uuid);
DROP FUNCTION IF EXISTS public.acc_cash_close(uuid, numeric, date);
DROP FUNCTION IF EXISTS public.acc_stock_count(jsonb);
DROP FUNCTION IF EXISTS public.acc_opening(jsonb);
DROP FUNCTION IF EXISTS public.acc_settle_cheque(uuid, text, uuid, date);
DROP FUNCTION IF EXISTS public.acc_cheque(jsonb);
DROP FUNCTION IF EXISTS public.acc_money(jsonb);
DROP FUNCTION IF EXISTS public.acc_expense(jsonb);
DROP FUNCTION IF EXISTS public.acc_void_purchase(uuid, text, date);
DROP FUNCTION IF EXISTS public.acc_purchase(jsonb);
DROP FUNCTION IF EXISTS public.acc_void_sale(uuid, text, text, date);
DROP FUNCTION IF EXISTS public.acc_sale(jsonb);
DROP TRIGGER IF EXISTS inventory_events_acc_guard ON public.inventory_events;
DROP TRIGGER IF EXISTS invoice_items_acc_guard ON public.invoice_items;
DROP TRIGGER IF EXISTS invoices_acc_guard ON public.invoices;
DROP FUNCTION IF EXISTS app.acc_guard_lines();
DROP FUNCTION IF EXISTS app.acc_guard_invoice();
DROP FUNCTION IF EXISTS app.acc_posting();
DROP TABLE IF EXISTS public.acc_cash_closes;
DROP TABLE IF EXISTS public.acc_cheques;
DROP TABLE IF EXISTS public.acc_purchase_items;
DROP TABLE IF EXISTS public.acc_purchases;
DELETE FROM public.inventory_events WHERE source = 'accounting';
ALTER TABLE public.inventory_events DROP CONSTRAINT inventory_events_source_check;
ALTER TABLE public.inventory_events ADD CONSTRAINT inventory_events_source_check CHECK (source = ANY (ARRAY['manual'::text, 'invoice'::text, 'import'::text]));
DROP INDEX IF EXISTS public.idx_invoices_posted;
ALTER TABLE public.invoices DROP COLUMN IF EXISTS posted_entry_id;
