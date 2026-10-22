-- =============================================================================
-- 20261005000085_returns_analysis
-- Where returns come from and what they cost. A returned order already counts
-- in each customer's cost to serve (0078); the store could not see which
-- products, payment methods, channels or customers drive returns, nor why.
-- - return_reasons: one reason per returned invoice (size_fit, defective,
--   not_as_described, wrong_item, quality, late_delivery, changed_mind,
--   other) with a note; recorded by any member (set_return_reason, which
--   accepts only a returned order of the caller's store) or by the import
--   (CSV column return_reason / «دلیل مرجوعی», key or Persian label; dropped
--   when the order is no longer returned). Its own table, so the nightly
--   snapshots stay fresh; RLS per seller; audited.
-- - app.wilson_lo / wilson_hi: Wilson 95% interval of a proportion.
-- - public.return_rates(as_of, days): valid completed / returned orders of
--   the window (GR-08) per overall, product, category, payment method,
--   discounted vs full price, acquisition channel, and customers who return
--   significantly more than the store (3+ orders). Each group: rate, 95%
--   interval, verdict high / low / normal (the interval against the store's
--   rate; insufficient under 20 orders), the cost of its returns (courier
--   both ways + the unrefunded online gateway fee, from the 0078 costs) and
--   its reasons. A return is of the whole order: a product's rate is that of
--   the orders containing it.
-- Down: refused while reasons are recorded (--allow-data-loss).
-- =============================================================================

-- +migrate Up

-- 1. why an order came back: one reason per returned invoice, recorded by any member (or the import). A table of its
--    own: writing it does not touch the invoice, so the nightly snapshots (0072-0077) stay fresh
CREATE TABLE public.return_reasons (
  seller_id   uuid NOT NULL REFERENCES public.sellers (id),
  invoice_id  uuid NOT NULL,
  reason      text NOT NULL CONSTRAINT return_reasons_reason_check CHECK (reason IN ('size_fit', 'defective', 'not_as_described', 'wrong_item', 'quality', 'late_delivery', 'changed_mind', 'other')),
  note        text CONSTRAINT return_reasons_note_check CHECK (length(note) <= 200),
  source      text NOT NULL DEFAULT 'manual' CONSTRAINT return_reasons_source_check CHECK (source IN ('manual', 'import')),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (seller_id, invoice_id),
  CONSTRAINT return_reasons_invoice_fk FOREIGN KEY (seller_id, invoice_id) REFERENCES public.invoices (seller_id, id) ON DELETE CASCADE
);
CREATE INDEX idx_return_reasons_seller_reason ON public.return_reasons (seller_id, reason);
CREATE INDEX idx_return_reasons_seller_created ON public.return_reasons (seller_id, created_at);
ALTER TABLE public.return_reasons ENABLE ROW LEVEL SECURITY;
CREATE POLICY return_reasons_tenant_select ON public.return_reasons FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY return_reasons_tenant_insert ON public.return_reasons FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY return_reasons_tenant_update ON public.return_reasons FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY return_reasons_tenant_delete ON public.return_reasons FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY return_reasons_definer_tenant ON public.return_reasons FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.return_reasons FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.return_reasons TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.return_reasons TO app_definer;
CREATE TRIGGER return_reasons_enforce_seller_id BEFORE INSERT OR UPDATE ON public.return_reasons
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER return_reasons_touch_updated_at BEFORE UPDATE ON public.return_reasons
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER return_reasons_audit AFTER INSERT OR DELETE OR UPDATE ON public.return_reasons
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('return_reason', 'seller_id', 'invoice_id,reason,note,source');

-- a reason key from its key or Persian label (files, the API); NULL when unknown
CREATE OR REPLACE FUNCTION app.return_reason_of(p_raw text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN v IN ('size_fit', 'defective', 'not_as_described', 'wrong_item', 'quality', 'late_delivery', 'changed_mind', 'other') THEN v
    WHEN v IN ('سایز', 'اندازه', 'سایز نامناسب', 'اندازه نامناسب', 'size') THEN 'size_fit'
    WHEN v IN ('معیوب', 'خراب', 'آسیب دیده', 'شکسته', 'defect', 'damaged') THEN 'defective'
    WHEN v IN ('مغایرت با توضیحات', 'مغایرت با عکس', 'مغایرت', 'not as described') THEN 'not_as_described'
    WHEN v IN ('ارسال اشتباه', 'کالای اشتباه', 'wrong item') THEN 'wrong_item'
    WHEN v IN ('کیفیت', 'کیفیت پایین') THEN 'quality'
    WHEN v IN ('دیر رسیدن', 'تأخیر ارسال', 'تاخیر ارسال', 'late') THEN 'late_delivery'
    WHEN v IN ('پشیمانی', 'انصراف', 'منصرف شد', 'changed mind') THEN 'changed_mind'
    WHEN v IN ('سایر', 'دیگر') THEN 'other'
  END
  FROM (SELECT lower(btrim(replace(replace(coalesce(p_raw, ''), chr(8204), ' '), '_', ' '))) AS w) x,
       LATERAL (SELECT CASE WHEN replace(x.w, ' ', '_') IN ('size_fit', 'defective', 'not_as_described', 'wrong_item', 'quality', 'late_delivery', 'changed_mind', 'other') THEN replace(x.w, ' ', '_') ELSE x.w END AS v) y
$function$;
GRANT EXECUTE ON FUNCTION app.return_reason_of(text) TO authenticated, app_definer;

-- record (or with NULL clear) the reason of a returned order; RLS scopes the invoice to the caller's store
CREATE OR REPLACE FUNCTION public.set_return_reason(p_invoice uuid, p_reason text, p_note text DEFAULT NULL)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND id = p_invoice AND status = 'returned') THEN
    RAISE EXCEPTION 'not a returned order of this store' USING ERRCODE = 'P0002';
  END IF;
  IF v_reason IS NULL THEN
    DELETE FROM public.return_reasons WHERE seller_id = v_seller AND invoice_id = p_invoice;
    RETURN;
  END IF;
  INSERT INTO public.return_reasons (seller_id, invoice_id, reason, note, source)
  VALUES (v_seller, p_invoice, v_reason, nullif(btrim(coalesce(p_note, '')), ''), 'manual')
  ON CONFLICT (seller_id, invoice_id) DO UPDATE SET reason = EXCLUDED.reason, note = EXCLUDED.note, source = 'manual';
END
$function$;
REVOKE ALL ON FUNCTION public.set_return_reason(uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_return_reason(uuid, text, text) TO authenticated;

-- 2. Wilson 95% interval of a proportion x / n (small samples and rates near 0 stay honest)
CREATE OR REPLACE FUNCTION app.wilson_lo(p_x numeric, p_n numeric)
 RETURNS numeric
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE WHEN p_n > 0 THEN greatest(0, ((p_x + 1.9208) - 1.96 * sqrt(p_x * (p_n - p_x) / p_n + 0.9604)) / (p_n + 3.8416)) END
$function$;
CREATE OR REPLACE FUNCTION app.wilson_hi(p_x numeric, p_n numeric)
 RETURNS numeric
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE WHEN p_n > 0 THEN least(1, ((p_x + 1.9208) + 1.96 * sqrt(p_x * (p_n - p_x) / p_n + 0.9604)) / (p_n + 3.8416)) END
$function$;
GRANT EXECUTE ON FUNCTION app.wilson_lo(numeric, numeric), app.wilson_hi(numeric, numeric) TO authenticated, app_definer;

-- 3. Where returns come from and what they cost, for the signed-in seller: valid orders (completed or returned, GR-08)
--    bought in the p_days before p_as_of, per dimension. A group's return rate is 'high' when the lower end of its
--    Wilson 95% interval is above the store's rate (not chance), 'low' when the upper end is below, else 'normal';
--    'insufficient' under 20 orders. Cost of a return (0078 costs, 0 while not entered): the courier both ways
--    (ship_cost_per_order + return_cost_per_order) and the gateway fee of an online payment, which is not refunded.
--    A return is of the whole order: a product's rate is that of the orders containing it.
CREATE OR REPLACE FUNCTION public.return_rates(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(dimension text, key text, label text, orders integer, returned integer, rate numeric, lo numeric, hi numeric,
               verdict text, return_cost numeric, reasons jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT app.require_seller() AS seller),
  st AS (
    SELECT coalesce(a.ship_cost_per_order, 0) AS ship, coalesce(a.return_cost_per_order, 0) AS back, coalesce(a.payment_fee_pct, 0) AS fee
    FROM me LEFT JOIN public.analytics_settings a ON a.seller_id = me.seller
  ),
  inv AS (
    SELECT i.id, i.customer_id, i.status = 'returned' AS ret, i.discount_amount > 0 AS discounted, coalesce(i.payment_method, 'unknown') AS pay,
           CASE WHEN i.status = 'returned' THEN st.ship + st.back + CASE WHEN i.payment_method = 'online' THEN round(i.total_amount * st.fee / 100, 0) ELSE 0 END
                ELSE 0 END AS cost,
           rr.reason
    FROM public.v_valid_invoices i CROSS JOIN st
    LEFT JOIN public.return_reasons rr ON rr.seller_id = i.seller_id AND rr.invoice_id = i.id AND i.status = 'returned'
    WHERE i.status IN ('completed', 'returned')
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ),
  base AS (SELECT count(*) AS n, count(*) FILTER (WHERE ret) AS x FROM inv),
  grp AS (
    SELECT 'overall' AS dimension, 'all' AS key, NULL::text AS label, inv.* FROM inv
    UNION ALL
    SELECT 'payment', inv.pay, NULL, inv.* FROM inv
    UNION ALL
    SELECT 'discount', CASE WHEN inv.discounted THEN 'discounted' ELSE 'full_price' END, NULL, inv.* FROM inv
    UNION ALL
    SELECT 'channel', coalesce(cu.acquisition_channel, CASE WHEN cu.referred_by_customer_id IS NOT NULL THEN 'referral' END, 'unknown'), NULL, inv.*
      FROM inv LEFT JOIN public.customers cu ON cu.id = inv.customer_id
    UNION ALL
    SELECT 'product', pr.id::text, pr.name, inv.*
      FROM inv JOIN (SELECT DISTINCT it.invoice_id, it.product_id FROM public.invoice_items it) ii ON ii.invoice_id = inv.id
      JOIN public.products pr ON pr.id = ii.product_id
    UNION ALL
    SELECT 'category', coalesce(c.id::text, 'none'), c.name, inv.*
      FROM inv JOIN (SELECT DISTINCT it.invoice_id, p.category_id FROM public.invoice_items it JOIN public.products p ON p.id = it.product_id) ii
        ON ii.invoice_id = inv.id
      LEFT JOIN public.product_categories c ON c.id = ii.category_id
    UNION ALL
    SELECT 'customer', inv.customer_id::text, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), inv.*
      FROM inv JOIN public.customers cu ON cu.id = inv.customer_id
  ),
  agg AS (
    SELECT g.dimension, g.key, max(g.label) AS label, count(*)::int AS orders, count(*) FILTER (WHERE g.ret)::int AS returned,
           sum(g.cost) AS return_cost
    FROM grp g GROUP BY g.dimension, g.key
  ),
  rs AS (
    SELECT g.dimension, g.key, jsonb_object_agg(g.reason, g.n) AS reasons
    FROM (SELECT dimension, key, coalesce(reason, 'unrecorded') AS reason, count(*) AS n FROM grp WHERE ret GROUP BY 1, 2, 3) g
    GROUP BY g.dimension, g.key
  )
  SELECT a.dimension, a.key, a.label, a.orders, a.returned,
         round(a.returned::numeric / a.orders, 4),
         round(app.wilson_lo(a.returned, a.orders), 4), round(app.wilson_hi(a.returned, a.orders), 4),
         CASE WHEN a.dimension = 'overall' THEN 'store'
              WHEN a.dimension = 'customer' THEN 'high'      -- listed only when significant (below)
              WHEN a.orders < 20 THEN 'insufficient'
              WHEN app.wilson_lo(a.returned, a.orders) > b.x::numeric / b.n THEN 'high'
              WHEN app.wilson_hi(a.returned, a.orders) < b.x::numeric / b.n THEN 'low'
              ELSE 'normal' END,
         a.return_cost, coalesce(rs.reasons, '{}'::jsonb)
  FROM agg a CROSS JOIN base b
  LEFT JOIN rs ON rs.dimension = a.dimension AND rs.key = a.key
  -- customers: only the ones who return significantly more than the store (serial returners), not the whole list
  WHERE b.n > 0 AND (a.dimension <> 'customer' OR (a.orders >= 3 AND app.wilson_lo(a.returned, a.orders) > b.x::numeric / b.n))
  ORDER BY a.dimension, a.returned::numeric / a.orders DESC, a.orders DESC
$function$;
REVOKE ALL ON FUNCTION public.return_rates(date, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.return_rates(date, integer) TO authenticated, app_definer;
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
  cur public.invoices%ROWTYPE;  v_inv uuid;  v_linked boolean;  v_pm text;  v_pm_raw text;  v_rr text;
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

  -- 0066: how the customer paid (the books put cash on delivery on the courier, not on the gateway); optional
  v_pm_raw := lower(btrim(replace(coalesce(r ->> 'payment_method', ''), chr(8204), ' ')));
  v_pm := CASE WHEN v_pm_raw IN ('cod', 'cash_on_delivery', 'cash on delivery', 'پرداخت در محل', 'در محل', 'نقدی در محل') THEN 'cod'
               WHEN v_pm_raw IN ('online', 'gateway', 'آنلاین', 'اینترنتی', 'درگاه', 'پرداخت آنلاین', 'پرداخت اینترنتی') THEN 'online' END;
  IF v_pm IS NULL AND v_pm_raw <> '' THEN issues := issues || app.issue('warning', 'unknown_payment_method', 'payment_method', left(v_pm_raw, 40)); END IF;
  -- 0085: a returned order's reason (key or Persian label); unknown text is a warning, never a failure
  v_rr := app.return_reason_of(r ->> 'return_reason');
  IF v_rr IS NULL AND btrim(coalesce(r ->> 'return_reason', '')) <> '' THEN
    issues := issues || app.issue('warning', 'unknown_return_reason', 'return_reason', left(r ->> 'return_reason', 40));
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
      net_profit = v_profit, purchased_at = v_at, payment_method = coalesce(v_pm, payment_method)
    WHERE seller_id = p_seller AND id = v_inv;
    DELETE FROM public.invoice_items WHERE seller_id = p_seller AND invoice_id = v_inv;
    outcome := 'updated';
    IF NOT v_linked AND cur.status IN ('completed', 'returned') THEN
      -- stock for this invoice was recorded elsewhere; do not move it twice
      issues := issues || app.issue('warning', 'stock_not_synced', 'order_number', key);
    END IF;
  ELSE
    INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost,
                                 tax_amount, total_amount, net_profit, purchased_at, payment_method)
    VALUES (p_seller, v_cust, key, v_status, v_sub, v_disc, v_ship, v_tax, v_total, v_profit, v_at, v_pm)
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

  -- 0085: the reason follows the order: kept or set while it is returned, dropped when it is not (any more)
  IF v_status <> 'returned' THEN
    DELETE FROM public.return_reasons WHERE seller_id = p_seller AND invoice_id = v_inv;
  ELSIF v_rr IS NOT NULL THEN
    INSERT INTO public.return_reasons (seller_id, invoice_id, reason, source) VALUES (p_seller, v_inv, v_rr, 'import')
    ON CONFLICT (seller_id, invoice_id) DO UPDATE SET reason = EXCLUDED.reason, source = 'import';
  END IF;
END
$function$;

-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.return_reasons)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0085: return reasons are recorded (use --allow-data-loss)';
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
  cur public.invoices%ROWTYPE;  v_inv uuid;  v_linked boolean;  v_pm text;  v_pm_raw text;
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

  -- 0066: how the customer paid (the books put cash on delivery on the courier, not on the gateway); optional
  v_pm_raw := lower(btrim(replace(coalesce(r ->> 'payment_method', ''), chr(8204), ' ')));
  v_pm := CASE WHEN v_pm_raw IN ('cod', 'cash_on_delivery', 'cash on delivery', 'پرداخت در محل', 'در محل', 'نقدی در محل') THEN 'cod'
               WHEN v_pm_raw IN ('online', 'gateway', 'آنلاین', 'اینترنتی', 'درگاه', 'پرداخت آنلاین', 'پرداخت اینترنتی') THEN 'online' END;
  IF v_pm IS NULL AND v_pm_raw <> '' THEN issues := issues || app.issue('warning', 'unknown_payment_method', 'payment_method', left(v_pm_raw, 40)); END IF;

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
      net_profit = v_profit, purchased_at = v_at, payment_method = coalesce(v_pm, payment_method)
    WHERE seller_id = p_seller AND id = v_inv;
    DELETE FROM public.invoice_items WHERE seller_id = p_seller AND invoice_id = v_inv;
    outcome := 'updated';
    IF NOT v_linked AND cur.status IN ('completed', 'returned') THEN
      -- stock for this invoice was recorded elsewhere; do not move it twice
      issues := issues || app.issue('warning', 'stock_not_synced', 'order_number', key);
    END IF;
  ELSE
    INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost,
                                 tax_amount, total_amount, net_profit, purchased_at, payment_method)
    VALUES (p_seller, v_cust, key, v_status, v_sub, v_disc, v_ship, v_tax, v_total, v_profit, v_at, v_pm)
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
DROP FUNCTION IF EXISTS public.return_rates(date, integer);
DROP FUNCTION IF EXISTS app.wilson_hi(numeric, numeric);
DROP FUNCTION IF EXISTS app.wilson_lo(numeric, numeric);
DROP FUNCTION IF EXISTS public.set_return_reason(uuid, text, text);
DROP FUNCTION IF EXISTS app.return_reason_of(text);
DROP TABLE IF EXISTS public.return_reasons;
