-- =============================================================================
-- 20261005000063_accounting_review_fixes
-- Fixes from the independent reviews of the accounting module (0060-0062).
-- Critical:
-- - The commit-time balance check ran as the caller; RLS shows journal lines to
--   the owner only, so every document recorded by staff rolled back at commit.
--   It now runs as app_definer (and uses the index).
-- - The inventory account did not match the stock: stock already on hand when
--   the books start (imports, shop orders, seed) was never booked. Before the
--   first entry it is valued once (on hand x average cost, against capital);
--   acc_stock_value / acc_reconcile_stock show and book any later difference
--   (e.g. stock moved by a CSV import or the shop after the books started).
-- Important:
-- - a missing idempotency key is refused (it merged two expenses into one);
-- - a purchase whose goods were sold is not voided (stock credited twice);
-- - the lock date is checked before a stock count moves stock and before a
--   cancel rewrites an invoice's stock history (app.acc_assert_open);
-- - products are locked before their stock and average cost are read;
-- - opening and cash-close entries are not reversed generically (side effects);
--   a mistyped open cheque can be voided (acc_void_cheque, owner);
-- - staff date documents within the last 7 days; bouncing a cheque is the owner's;
-- - products.cost_price (the average cost of the books) is changed by staff only
--   through accounting; purchases, their items and cash closes are owner-only reads;
-- - invoices.posted_entry_id references the journal; indexes on foreign keys.
-- Reversible: Down restores the previous definitions exactly.
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema app: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA app TO app_definer;

CREATE FUNCTION app.acc_assert_open(p_seller uuid, p_date date) RETURNS void LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v_lock date;
BEGIN
  SELECT locked_until INTO v_lock FROM public.acc_settings WHERE seller_id = p_seller;
  IF v_lock IS NOT NULL AND p_date <= v_lock THEN
    RAISE EXCEPTION 'the books are locked until %: date the entry later', v_lock USING ERRCODE = '55000';
  END IF;
END $$;

-- value of the stock on hand at the average cost (negative stock counts as none)
CREATE FUNCTION app.acc_stock_value(p_seller uuid) RETURNS numeric LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT coalesce(round(sum(greatest(s.q, 0) * p.cost_price), 0), 0)
  FROM public.products p
  JOIN (SELECT product_id, sum(quantity) AS q FROM public.inventory_events WHERE seller_id = p_seller GROUP BY product_id) s ON s.product_id = p.id
  WHERE p.seller_id = p_seller
$$;

CREATE FUNCTION app.acc_book_opening_stock(p_seller uuid) RETURNS void LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE v numeric;
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_entries WHERE seller_id = p_seller) THEN RETURN; END IF;
  v := app.acc_stock_value(p_seller);
  IF v > 0 THEN
    PERFORM app.acc_post(p_seller, 'opening', (now() AT TIME ZONE app.business_tz())::date, 'ارزش موجودی کالا هنگام شروع دفاتر', NULL, NULL,
      jsonb_build_array(jsonb_build_object('account_id', app.acc_account(p_seller, 'inventory'), 'debit', v),
                        jsonb_build_object('account_id', app.acc_account(p_seller, 'capital'), 'credit', v)),
      'auto-opening-stock');
  END IF;
END $$;

CREATE OR REPLACE FUNCTION app.acc_check_balanced()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- through jsonb: NEW.entry_id does not exist when this fires on acc_entries (0062)
DECLARE v_d numeric; v_c numeric; v_n integer; v_id uuid := (to_jsonb(NEW) ->> CASE TG_TABLE_NAME WHEN 'acc_entries' THEN 'id' ELSE 'entry_id' END)::uuid;
BEGIN
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0), count(*) INTO v_d, v_c, v_n FROM public.acc_lines
   WHERE seller_id = (to_jsonb(NEW) ->> 'seller_id')::uuid AND entry_id = v_id;   -- 0063: index, and runs as the definer: staff cannot read lines
  IF v_n < 2 OR v_d <> v_c OR v_d = 0 THEN
    RAISE EXCEPTION 'journal entry % does not balance (debit %, credit %, % lines)', v_id, v_d, v_c, v_n USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $function$;

CREATE OR REPLACE FUNCTION app.acc_ensure_chart(p_seller uuid)
 RETURNS void
 LANGUAGE sql
 SET search_path TO ''
AS $function$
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
  -- 0063: before the first entry, the stock already on hand (imports, shop orders) is valued into the books
  SELECT app.acc_book_opening_stock(p_seller);
$function$;

CREATE OR REPLACE FUNCTION app.acc_post(p_seller uuid, p_kind text, p_date date, p_description text, p_source_type text, p_source_id uuid, p_lines jsonb, p_idempotency_key text, p_reverses uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
  -- 0063: staff record recent days only; older dates are the owner's (a back-dated document changes closed months)
  IF coalesce(app.current_seller_role(), '') <> 'owner' AND p_kind <> 'opening' AND p_date < (now() AT TIME ZONE app.business_tz())::date - 7 THEN
    RAISE EXCEPTION 'staff record documents of the last 7 days only' USING ERRCODE = '42501';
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_reverse_entry(p_entry uuid, p_reason text, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_kind text;
BEGIN
  PERFORM app.acc_require_owner();
  SELECT kind INTO v_kind FROM public.acc_entries WHERE seller_id = v_seller AND id = p_entry;
  IF v_kind IN ('sale', 'purchase', 'cheque', 'stock_adjustment', 'opening', 'cash_close') THEN
    RAISE EXCEPTION 'undo this from its document (invoice, purchase, cheque or stock count)' USING ERRCODE = '22023';
  END IF;
  RETURN app.acc_reverse(v_seller, p_entry, p_reason, coalesce(p_date, (now() AT TIME ZONE app.business_tz())::date));
END $function$;

CREATE OR REPLACE FUNCTION public.acc_expense(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_amt numeric := app.acc_amount(p, 'amount'); v_acc public.acc_accounts%ROWTYPE;
  v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_from uuid := nullif(p ->> 'paid_from', '')::uuid;
BEGIN
  IF length(coalesce(p ->> 'idempotency_key', '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_money(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_kind text := p ->> 'kind'; v_amt numeric := app.acc_amount(p, 'amount');
  v_acc uuid; v_note text := coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''); v_cust uuid := nullif(p ->> 'customer_id', '')::uuid;
  v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_to uuid; v_lines jsonb; v_desc text;
BEGIN
  IF length(coalesce(p ->> 'idempotency_key', '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_opening(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_date date := app.acc_date(p); x jsonb; v_lines jsonb := '[]'; v_dr numeric := 0; v_cr numeric := 0;
  v numeric; v_stock numeric := 0; v_q integer; v_cost numeric; v_onhand integer; v_key text := 'opening:' || coalesce(p ->> 'idempotency_key', ''); v_id uuid;
BEGIN
  PERFORM app.acc_require_owner();
  IF length(coalesce(p ->> 'idempotency_key', '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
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
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(coalesce(p -> 'stock', '[]')) li) ORDER BY id FOR UPDATE;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_stock_count(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); pr public.products%ROWTYPE; v_counted integer := (p ->> 'counted')::integer; v_onhand integer;
  v_diff integer; v_amt numeric; v_date date := app.acc_date(p); v_entry uuid; v_key text := 'count:' || coalesce(p ->> 'idempotency_key', '');
BEGIN
  IF length(coalesce(p ->> 'idempotency_key', '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  SELECT id INTO v_entry FROM public.acc_entries WHERE seller_id = v_seller AND idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('entry_id', v_entry, 'reused', true); END IF;
  SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
  IF v_counted IS NULL OR v_counted < 0 THEN RAISE EXCEPTION 'the counted quantity is a whole number, zero or more' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_assert_open(v_seller, v_date);
  PERFORM 1 FROM public.products WHERE seller_id = v_seller AND id = pr.id FOR UPDATE;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_cheque(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_dir text := p ->> 'direction'; v_amt numeric := app.acc_amount(p, 'amount');
  v_cust uuid := nullif(p ->> 'customer_id', '')::uuid; v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_id uuid;
  v_key text := 'cheque:' || coalesce(p ->> 'idempotency_key', '');
BEGIN
  IF length(coalesce(p ->> 'idempotency_key', '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_void_purchase(p_purchase uuid, p_reason text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); pu public.acc_purchases%ROWTYPE; it record; v_entry uuid; v_onhand integer;
  v_date date := coalesce(p_date, app.acc_today());
BEGIN
  PERFORM app.acc_require_owner();
  SELECT * INTO pu FROM public.acc_purchases WHERE seller_id = v_seller AND id = p_purchase FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'purchase not found' USING ERRCODE = 'P0002'; END IF;
  IF pu.status = 'void' THEN RAISE EXCEPTION 'already void' USING ERRCODE = '22023'; END IF;
  IF EXISTS (SELECT 1 FROM public.acc_purchase_items pi WHERE pi.seller_id = v_seller AND pi.purchase_id = p_purchase
               AND app.acc_on_hand(v_seller, pi.product_id) < pi.quantity) THEN
    RAISE EXCEPTION 'goods of this purchase were already sold: record a stock count or a new purchase instead' USING ERRCODE = '22023';
  END IF;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_void_sale(p_invoice uuid, p_mode text, p_reason text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); i public.invoices%ROWTYPE; v_entry uuid; v_date date := coalesce(p_date, app.acc_today());
BEGIN
  PERFORM app.acc_require_owner();
  IF p_mode NOT IN ('returned', 'cancelled') THEN RAISE EXCEPTION 'returned or cancelled' USING ERRCODE = '22023'; END IF;
  SELECT * INTO i FROM public.invoices WHERE seller_id = v_seller AND id = p_invoice FOR UPDATE;
  IF NOT FOUND OR i.posted_entry_id IS NULL THEN RAISE EXCEPTION 'not an invoice of the books' USING ERRCODE = 'P0002'; END IF;
  IF i.status <> 'completed' THEN RAISE EXCEPTION 'this invoice is already %', i.status USING ERRCODE = '22023'; END IF;
  IF p_mode = 'cancelled' THEN PERFORM app.acc_assert_open(v_seller, (i.purchased_at AT TIME ZONE app.business_tz())::date); END IF;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_purchase(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- 0063: lock the products (in a fixed order) before reading their stock and average cost
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(p -> 'items') li) ORDER BY id FOR UPDATE;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- 0063: lock the products (in a fixed order) before reading their stock and average cost
  PERFORM 1 FROM public.products WHERE seller_id = v_seller
     AND id IN (SELECT (li ->> 'product_id')::uuid FROM jsonb_array_elements(p -> 'items') li) ORDER BY id FOR UPDATE;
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_settle_cheque(p_cheque uuid, p_action text, p_account uuid DEFAULT NULL::uuid, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    PERFORM app.acc_require_owner();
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
END $function$;

-- stock at the average cost vs the inventory account (owner)
CREATE FUNCTION public.acc_stock_value() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v_stock numeric; v_book numeric;
BEGIN
  PERFORM app.acc_require_owner();
  v_stock := app.acc_stock_value(v_seller);
  SELECT coalesce(sum(l.debit - l.credit), 0) INTO v_book FROM public.acc_lines l
   WHERE l.seller_id = v_seller AND l.account_id = app.acc_account(v_seller, 'inventory');
  RETURN jsonb_build_object('stock_value', v_stock, 'book_value', v_book, 'difference', v_stock - v_book);
END $$;

-- book the difference (stock moved outside the books: CSV import, shop orders, a changed average cost)
CREATE FUNCTION public.acc_reconcile_stock(p_idempotency_key text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); v jsonb; d numeric;
BEGIN
  PERFORM app.acc_require_owner();
  IF length(coalesce(p_idempotency_key, '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  v := public.acc_stock_value();
  d := (v ->> 'difference')::numeric;
  IF d <> 0 THEN
    PERFORM app.acc_post(v_seller, 'stock_adjustment', (now() AT TIME ZONE app.business_tz())::date,
      'تطبیق حساب موجودی کالا با انبار (جابه‌جایی کالا بیرون از دفاتر)', NULL, NULL,
      CASE WHEN d > 0 THEN jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'debit', d),
                                             jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory_adjustment'), 'credit', d))
           ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory_adjustment'), 'debit', -d),
                                  jsonb_build_object('account_id', app.acc_account(v_seller, 'inventory'), 'credit', -d)) END,
      'reconcile:' || p_idempotency_key);
  END IF;
  RETURN v;
END $$;

-- a mistyped cheque that is still open: its entry is reversed and it no longer counts (owner)
CREATE FUNCTION public.acc_void_cheque(p_cheque uuid, p_reason text) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_seller uuid := app.require_seller(); c public.acc_cheques%ROWTYPE; v_entry uuid;
BEGIN
  PERFORM app.acc_require_owner();
  SELECT * INTO c FROM public.acc_cheques WHERE seller_id = v_seller AND id = p_cheque FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'cheque not found' USING ERRCODE = 'P0002'; END IF;
  IF c.status <> 'open' THEN RAISE EXCEPTION 'this cheque is already %', c.status USING ERRCODE = '22023'; END IF;
  SELECT id INTO v_entry FROM public.acc_entries WHERE seller_id = v_seller AND source_type = 'cheque' AND source_id = c.id AND kind = 'cheque' ORDER BY entry_no LIMIT 1;
  UPDATE public.acc_cheques SET status = 'void', settled_on = (now() AT TIME ZONE app.business_tz())::date WHERE seller_id = v_seller AND id = c.id;
  RETURN app.acc_reverse(v_seller, v_entry, coalesce(nullif(btrim(p_reason), ''), 'ابطال چک'), (now() AT TIME ZONE app.business_tz())::date);
END $$;

ALTER TABLE public.acc_cheques DROP CONSTRAINT acc_cheques_status_check;
ALTER TABLE public.acc_cheques ADD CONSTRAINT acc_cheques_status_check CHECK (status IN ('open', 'cleared', 'bounced', 'void'));

-- staff change the average cost of the books only through accounting
CREATE FUNCTION app.acc_guard_cost() RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
BEGIN
  IF NEW.cost_price IS DISTINCT FROM OLD.cost_price AND NOT app.acc_posting()
     AND coalesce(app.current_seller_role(), '') <> 'owner' AND NOT app.is_trusted_server_role()
     AND EXISTS (SELECT 1 FROM public.acc_settings s WHERE s.seller_id = NEW.seller_id) THEN
    RAISE EXCEPTION 'the cost of goods is kept by the books: record a purchase instead' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER products_acc_guard_cost BEFORE UPDATE OF cost_price ON public.products FOR EACH ROW EXECUTE FUNCTION app.acc_guard_cost();

-- what suppliers charge and what the till held are the owner's
DROP POLICY acc_purchases_tenant_select ON public.acc_purchases;
DROP POLICY acc_purchase_items_tenant_select ON public.acc_purchase_items;
DROP POLICY acc_cash_closes_tenant_select ON public.acc_cash_closes;
CREATE POLICY acc_purchases_owner_select ON public.acc_purchases FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acc_purchase_items_owner_select ON public.acc_purchase_items FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acc_cash_closes_owner_select ON public.acc_cash_closes FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');

ALTER TABLE public.invoices ADD CONSTRAINT invoices_posted_entry_fk FOREIGN KEY (seller_id, posted_entry_id) REFERENCES public.acc_entries (seller_id, id);
CREATE INDEX idx_acc_purchases_supplier ON public.acc_purchases (seller_id, supplier_id);
CREATE INDEX idx_acc_purchase_items_product ON public.acc_purchase_items (seller_id, product_id);
CREATE INDEX idx_acc_cheques_customer ON public.acc_cheques (seller_id, customer_id) WHERE customer_id IS NOT NULL;
CREATE INDEX idx_acc_cheques_supplier ON public.acc_cheques (seller_id, supplier_id) WHERE supplier_id IS NOT NULL;
CREATE INDEX idx_acc_cash_closes_entry ON public.acc_cash_closes (seller_id, entry_id) WHERE entry_id IS NOT NULL;

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION app.acc_check_balanced() OWNER TO app_definer;
ALTER FUNCTION public.acc_stock_value() OWNER TO app_definer;
ALTER FUNCTION public.acc_reconcile_stock(text) OWNER TO app_definer;
ALTER FUNCTION public.acc_void_cheque(uuid, text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION app.acc_assert_open(uuid, date), app.acc_stock_value(uuid), app.acc_book_opening_stock(uuid), app.acc_guard_cost(),
  public.acc_stock_value(), public.acc_reconcile_stock(text), public.acc_void_cheque(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_assert_open(uuid, date), app.acc_stock_value(uuid), app.acc_book_opening_stock(uuid) TO app_definer;
GRANT EXECUTE ON FUNCTION app.acc_guard_cost() TO app_definer, authenticated;
GRANT EXECUTE ON FUNCTION public.acc_stock_value(), public.acc_reconcile_stock(text), public.acc_void_cheque(uuid, text) TO authenticated;

REVOKE CREATE ON SCHEMA app FROM app_definer;

-- +migrate Down
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.acc_cheques WHERE status = 'void') AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0063: void cheques exist (use --allow-data-loss after exporting)';
  END IF;
END $$;
DROP INDEX IF EXISTS public.idx_acc_cash_closes_entry;
DROP INDEX IF EXISTS public.idx_acc_cheques_supplier;
DROP INDEX IF EXISTS public.idx_acc_cheques_customer;
DROP INDEX IF EXISTS public.idx_acc_purchase_items_product;
DROP INDEX IF EXISTS public.idx_acc_purchases_supplier;
ALTER TABLE public.invoices DROP CONSTRAINT IF EXISTS invoices_posted_entry_fk;
DROP POLICY IF EXISTS acc_cash_closes_owner_select ON public.acc_cash_closes;
DROP POLICY IF EXISTS acc_purchase_items_owner_select ON public.acc_purchase_items;
DROP POLICY IF EXISTS acc_purchases_owner_select ON public.acc_purchases;
CREATE POLICY acc_purchases_tenant_select ON public.acc_purchases FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_purchase_items_tenant_select ON public.acc_purchase_items FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acc_cash_closes_tenant_select ON public.acc_cash_closes FOR SELECT TO authenticated USING (seller_id = (SELECT app.current_seller_id()));
DROP TRIGGER IF EXISTS products_acc_guard_cost ON public.products;
DROP FUNCTION IF EXISTS app.acc_guard_cost();
UPDATE public.acc_cheques SET status = 'open', settled_on = NULL WHERE status = 'void';
ALTER TABLE public.acc_cheques DROP CONSTRAINT acc_cheques_status_check;
ALTER TABLE public.acc_cheques ADD CONSTRAINT acc_cheques_status_check CHECK (status = ANY (ARRAY['open'::text, 'cleared'::text, 'bounced'::text]));
DROP FUNCTION IF EXISTS public.acc_void_cheque(uuid, text);
DROP FUNCTION IF EXISTS public.acc_reconcile_stock(text);
DROP FUNCTION IF EXISTS public.acc_stock_value();
CREATE OR REPLACE FUNCTION app.acc_check_balanced()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
-- through jsonb: NEW.entry_id does not exist when this fires on acc_entries (0062)
DECLARE v_d numeric; v_c numeric; v_n integer; v_id uuid := (to_jsonb(NEW) ->> CASE TG_TABLE_NAME WHEN 'acc_entries' THEN 'id' ELSE 'entry_id' END)::uuid;
BEGIN
  SELECT coalesce(sum(debit), 0), coalesce(sum(credit), 0), count(*) INTO v_d, v_c, v_n FROM public.acc_lines WHERE entry_id = v_id;
  IF v_n < 2 OR v_d <> v_c OR v_d = 0 THEN
    RAISE EXCEPTION 'journal entry % does not balance (debit %, credit %, % lines)', v_id, v_d, v_c, v_n USING ERRCODE = '23514';
  END IF;
  RETURN NULL;
END $function$;

CREATE OR REPLACE FUNCTION app.acc_ensure_chart(p_seller uuid)
 RETURNS void
 LANGUAGE sql
 SET search_path TO ''
AS $function$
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
$function$;

CREATE OR REPLACE FUNCTION app.acc_post(p_seller uuid, p_kind text, p_date date, p_description text, p_source_type text, p_source_id uuid, p_lines jsonb, p_idempotency_key text, p_reverses uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_reverse_entry(p_entry uuid, p_reason text, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_kind text;
BEGIN
  PERFORM app.acc_require_owner();
  SELECT kind INTO v_kind FROM public.acc_entries WHERE seller_id = v_seller AND id = p_entry;
  IF v_kind IN ('sale', 'purchase', 'cheque', 'stock_adjustment') THEN
    RAISE EXCEPTION 'undo this from its document (invoice, purchase, cheque or stock count)' USING ERRCODE = '22023';
  END IF;
  RETURN app.acc_reverse(v_seller, p_entry, p_reason, coalesce(p_date, (now() AT TIME ZONE app.business_tz())::date));
END $function$;

CREATE OR REPLACE FUNCTION public.acc_expense(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_money(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_opening(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_stock_count(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_cheque(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_void_purchase(p_purchase uuid, p_reason text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_void_sale(p_invoice uuid, p_mode text, p_reason text, p_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_purchase(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;

CREATE OR REPLACE FUNCTION public.acc_settle_cheque(p_cheque uuid, p_action text, p_account uuid DEFAULT NULL::uuid, p_date date DEFAULT NULL::date)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
END $function$;
ALTER FUNCTION app.acc_check_balanced() OWNER TO CURRENT_USER;
GRANT EXECUTE ON FUNCTION app.acc_check_balanced() TO app_definer;
DROP FUNCTION IF EXISTS app.acc_book_opening_stock(uuid);
DROP FUNCTION IF EXISTS app.acc_stock_value(uuid);
DROP FUNCTION IF EXISTS app.acc_assert_open(uuid, date);
