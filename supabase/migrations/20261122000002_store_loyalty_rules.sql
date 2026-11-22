-- +migrate Up

ALTER TABLE public.loyalty_programs
  ADD COLUMN max_points_per_invoice integer CHECK (max_points_per_invoice > 0),
  ADD COLUMN max_discount_per_invoice numeric(14,2) CHECK (max_discount_per_invoice >= 0);

CREATE OR REPLACE FUNCTION public.accrue_loyalty(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.loyalty_programs%ROWTYPE;
  v_day     timestamptz := app.day_start(p_as_of);
  v_store   text;
  r         record;
  v_reversed_ids jsonb;
  v_ids     uuid[];
  v_earned  integer := 0;  v_reversed integer := 0;  v_expired integer := 0;  v_up integer := 0;  v_down integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RETURN jsonb_build_object('enabled', false); END IF;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- 1. earn: valid completed invoices past the return hold, once each.
  -- 0090: one statement for all of them, not one round of lookups per invoice. A first run after an import goes through
  -- years of invoices while the accounts table grows inside the same transaction, and per-row lookups planned on the
  -- empty table turned that into hours (quadratic). Same result: an account for every buyer, points per invoice with
  -- the tier the account had when the run started, the running balance per account in purchase order.
  WITH cand AS (
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
  )
  , new_accounts AS (
    INSERT INTO public.loyalty_accounts (seller_id, customer_id)
    SELECT DISTINCT v_seller, cand.customer_id FROM cand
    ON CONFLICT (seller_id, customer_id) DO NOTHING
  )
  SELECT array_agg(DISTINCT cand.customer_id) INTO v_ids FROM cand;
  WITH cand AS (
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
  ), acc AS (
    SELECT la.id, la.customer_id, la.points_balance,
           coalesce((SELECT (lt.benefits ->> 'points_multiplier')::numeric FROM public.loyalty_tiers lt
                      WHERE lt.seller_id = v_seller AND lt.code = la.tier), 1) AS mult
    FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.customer_id = ANY (v_ids)
    FOR UPDATE
  ), pts AS (
    SELECT cand.id, cand.purchased_at, acc.id AS account_id, acc.points_balance AS start_balance,
           least(floor(cand.paid / pg.toman_per_point * acc.mult), pg.max_points_per_invoice)::integer AS points
    FROM cand JOIN acc ON acc.customer_id = cand.customer_id
  ), run AS (
    SELECT pts.*, pts.start_balance + sum(pts.points) OVER (PARTITION BY pts.account_id ORDER BY pts.purchased_at, pts.id) AS balance_after
    FROM pts WHERE pts.points > 0
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
    SELECT v_seller, run.account_id, 'earn', 1, run.points, run.balance_after, run.points,
           run.purchased_at + make_interval(days => pg.points_valid_days), 'invoice', run.id, run.purchased_at, 'امتیاز خرید',
           'earn:invoice:' || run.id
    FROM run ORDER BY run.purchased_at, run.id
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance + tot.points, lifetime_points = la.lifetime_points + tot.points
    FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_earned FROM upd;

  -- 2. reverse: an invoice that earned and is no longer a valid completed one (0090: one statement; per account in
  -- ledger order)
  -- the invoices already reversed, as one sorted set (a binary search per row). Checked with NOT EXISTS against the ledger
  -- instead, the planner, still sizing the ledger as it was before this run's points, scanned the whole ledger per row.
  v_reversed_ids := app.loyalty_reversed_invoices(v_seller);
  SELECT array_agg(DISTINCT t.loyalty_account_id) INTO v_ids
  FROM public.loyalty_transactions t
  WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice' AND t.remaining_points > 0
    AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
    AND NOT v_reversed_ids ? t.source_entity_id::text;
  WITH lots AS (
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.source_entity_id, t.seq
    FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice' AND t.remaining_points > 0
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
      AND NOT v_reversed_ids ? t.source_entity_id::text
    FOR UPDATE
  ), acc AS (
    SELECT la.id, la.points_balance FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.id = ANY (v_ids) FOR UPDATE
  ), run AS (
    SELECT lots.*, acc.points_balance - sum(lots.remaining_points) OVER (PARTITION BY lots.loyalty_account_id ORDER BY lots.seq) AS balance_after
    FROM lots JOIN acc ON acc.id = lots.loyalty_account_id
  ), spent AS (
    UPDATE public.loyalty_transactions t SET remaining_points = 0 FROM run WHERE t.id = run.id
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    SELECT v_seller, run.loyalty_account_id, 'reverse', -1, run.remaining_points, run.balance_after, 'invoice', run.source_entity_id,
           'برگشت امتیاز فاکتور مرجوعی یا لغوشده', 'reverse:invoice:' || run.source_entity_id
    FROM run ORDER BY run.seq
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance - tot.points FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_reversed FROM upd;

  -- 3. expire lots (0090: one statement; per account in ledger order)
  SELECT array_agg(DISTINCT t.loyalty_account_id) INTO v_ids FROM public.loyalty_transactions t
  WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day;
  WITH lots AS (
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.seq FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day
    FOR UPDATE
  ), acc AS (
    SELECT la.id, la.points_balance FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.id = ANY (v_ids) FOR UPDATE
  ), run AS (
    SELECT lots.*, acc.points_balance - sum(lots.remaining_points) OVER (PARTITION BY lots.loyalty_account_id ORDER BY lots.seq) AS balance_after
    FROM lots JOIN acc ON acc.id = lots.loyalty_account_id
  ), spent AS (
    UPDATE public.loyalty_transactions t SET remaining_points = 0 FROM run WHERE t.id = run.id
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    SELECT v_seller, run.loyalty_account_id, 'expire', -1, run.remaining_points, run.balance_after, 'system', run.id, 'انقضای امتیاز',
           'expire:' || run.id
    FROM run ORDER BY run.seq
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance - tot.points FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_expired FROM upd;

  v_reversed_ids := app.loyalty_reversed_invoices(v_seller);    -- 0090: as in step 2, with this run's reversals
  -- 4. tiers: points earned (and not reversed) on purchases inside the window
  FOR r IN
    WITH q AS (
      SELECT la.id, la.customer_id, la.tier, la.tier_expires_at,
             coalesce((SELECT sum(t.points) FROM public.loyalty_transactions t
                        WHERE t.seller_id = v_seller AND t.loyalty_account_id = la.id AND t.transaction_type = 'earn'
                          AND t.earned_at >= v_day - make_interval(days => pg.tier_window_days) AND t.earned_at < v_day
                          AND NOT v_reversed_ids ? t.source_entity_id::text), 0) AS qualifying
      FROM public.loyalty_accounts la WHERE la.seller_id = v_seller
    )
    SELECT q.*, nt.code AS new_tier, nt.name AS new_name, nt.min_points AS new_min, nt.benefits AS new_benefits,
           ct.min_points AS cur_min
    FROM q
    CROSS JOIN LATERAL (SELECT * FROM public.loyalty_tiers lt WHERE lt.seller_id = v_seller AND lt.min_points <= q.qualifying
                         ORDER BY lt.min_points DESC LIMIT 1) nt
    LEFT JOIN public.loyalty_tiers ct ON ct.seller_id = v_seller AND ct.code = q.tier
    WHERE q.tier IS DISTINCT FROM nt.code
  LOOP
    IF r.tier IS NULL OR r.new_min > r.cur_min THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      IF r.tier IS NOT NULL THEN
        v_up := v_up + 1;
        -- PDF §12 upgrade notice: a low-risk message through the normal campaign gates
        INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
          recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
        SELECT v_seller, r.customer_id, 'customer', 'loyalty_upgrade', 'ارتقای رده وفاداری',
               format('مشتری به رده %s رسید؛ اطلاع‌رسانی مزایای رده.', r.new_name), 'tier_upgrade',
               jsonb_build_object('tier', r.new_tier, 'tier_name', r.new_name, 'previous_tier', r.tier,
                                  'qualifying_points', r.qualifying, 'threshold', r.new_min, 'benefits', r.new_benefits,
                                  'window_days', pg.tier_window_days),
               1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'approved', now(), 'auto: low risk',
               format('loyalty_upgrade:%s:%s', r.customer_id, r.new_tier), now() + interval '7 days'
        FROM public.customers c WHERE c.seller_id = v_seller AND c.id = r.customer_id AND c.consent_sms AND NOT c.archived_for_marketing
        ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
      END IF;
    ELSIF r.tier_expires_at IS NULL OR r.tier_expires_at <= v_day THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      v_down := v_down + 1;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'earned', v_earned, 'reversed', v_reversed, 'expired', v_expired,
                            'upgraded', v_up, 'downgraded', v_down);
END
$function$;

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
  IF v_ldisc + v_disc > (SELECT max_discount_per_invoice FROM public.loyalty_programs WHERE seller_id = v_seller) THEN
    RAISE EXCEPTION 'مجموع تخفیف از سقف تعیین‌شده برای هر فاکتور بیشتر است.' USING ERRCODE = '23514';
  END IF;
  v_goods := v_sub - v_ldisc - v_disc;
  IF v_goods < 0 THEN RAISE EXCEPTION 'the discount is larger than the goods' USING ERRCODE = '22023'; END IF;
  v_total := v_goods + v_ship + v_tax;
  SELECT * INTO pay FROM app.acc_payment_lines(v_seller, p -> 'payments', 'debit');
  IF pay.total > v_total THEN RAISE EXCEPTION 'paid more than the invoice total (enter the change as less)' USING ERRCODE = '22023'; END IF;
  v_due := v_total - pay.total;
  IF v_due > 0 AND v_cust IS NULL THEN RAISE EXCEPTION 'a sale on credit needs a customer' USING ERRCODE = '22023'; END IF;
  -- 0112: cash-only customers buy on account only when the owner records the sale
  IF v_due > 0 AND coalesce(app.current_seller_role(), '') <> 'owner'
     AND EXISTS (SELECT 1 FROM public.customers c WHERE c.seller_id = v_seller AND c.id = v_cust AND c.cash_only) THEN
    RAISE EXCEPTION 'this customer is cash only: no sale on account' USING ERRCODE = '22023';
  END IF;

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

CREATE OR REPLACE FUNCTION app.wallet_debit_at(p_seller uuid, p_customer uuid, p_amount numeric, p_reason text,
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
  -- Debits for this customer are serialized by the account lock above.
  IF p_source_type = 'invoice' AND EXISTS (
    SELECT 1 FROM public.invoices i JOIN public.loyalty_programs lp ON lp.seller_id = i.seller_id
    WHERE i.seller_id = p_seller AND i.id = p_source_id
      AND i.discount_amount + i.wallet_amount + p_amount > lp.max_discount_per_invoice
  ) THEN
    RAISE EXCEPTION 'مجموع تخفیف و اعتبار مصرفی از سقف این فاکتور بیشتر است.' USING ERRCODE = '23514';
  END IF;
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

-- +migrate Down

CREATE OR REPLACE FUNCTION public.accrue_loyalty(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
 SET plan_cache_mode TO 'force_generic_plan'
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  pg        public.loyalty_programs%ROWTYPE;
  v_day     timestamptz := app.day_start(p_as_of);
  v_store   text;
  r         record;
  v_reversed_ids jsonb;
  v_ids     uuid[];
  v_earned  integer := 0;  v_reversed integer := 0;  v_expired integer := 0;  v_up integer := 0;  v_down integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.loyalty_program(v_seller);
  IF NOT pg.enabled THEN RETURN jsonb_build_object('enabled', false); END IF;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- 1. earn: valid completed invoices past the return hold, once each.
  -- 0090: one statement for all of them, not one round of lookups per invoice. A first run after an import goes through
  -- years of invoices while the accounts table grows inside the same transaction, and per-row lookups planned on the
  -- empty table turned that into hours (quadratic). Same result: an account for every buyer, points per invoice with
  -- the tier the account had when the run started, the running balance per account in purchase order.
  WITH cand AS (
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
  )
  , new_accounts AS (
    INSERT INTO public.loyalty_accounts (seller_id, customer_id)
    SELECT DISTINCT v_seller, cand.customer_id FROM cand
    ON CONFLICT (seller_id, customer_id) DO NOTHING
  )
  SELECT array_agg(DISTINCT cand.customer_id) INTO v_ids FROM cand;
  WITH cand AS (
    SELECT i.id, i.customer_id, i.purchased_at, i.total_amount - i.wallet_amount AS paid
    FROM public.v_valid_invoices i JOIN public.customers c ON c.seller_id = i.seller_id AND c.id = i.customer_id
    WHERE i.status = 'completed' AND i.purchased_at < v_day - make_interval(days => pg.return_hold_days)
      AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.loyalty_transactions t WHERE t.seller_id = v_seller AND t.idempotency_key = 'earn:invoice:' || i.id)
  ), acc AS (
    SELECT la.id, la.customer_id, la.points_balance,
           coalesce((SELECT (lt.benefits ->> 'points_multiplier')::numeric FROM public.loyalty_tiers lt
                      WHERE lt.seller_id = v_seller AND lt.code = la.tier), 1) AS mult
    FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.customer_id = ANY (v_ids)
    FOR UPDATE
  ), pts AS (
    SELECT cand.id, cand.purchased_at, acc.id AS account_id, acc.points_balance AS start_balance,
           floor(cand.paid / pg.toman_per_point * acc.mult)::integer AS points
    FROM cand JOIN acc ON acc.customer_id = cand.customer_id
  ), run AS (
    SELECT pts.*, pts.start_balance + sum(pts.points) OVER (PARTITION BY pts.account_id ORDER BY pts.purchased_at, pts.id) AS balance_after
    FROM pts WHERE pts.points > 0
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
    SELECT v_seller, run.account_id, 'earn', 1, run.points, run.balance_after, run.points,
           run.purchased_at + make_interval(days => pg.points_valid_days), 'invoice', run.id, run.purchased_at, 'امتیاز خرید',
           'earn:invoice:' || run.id
    FROM run ORDER BY run.purchased_at, run.id
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance + tot.points, lifetime_points = la.lifetime_points + tot.points
    FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_earned FROM upd;

  -- 2. reverse: an invoice that earned and is no longer a valid completed one (0090: one statement; per account in
  -- ledger order)
  -- the invoices already reversed, as one sorted set (a binary search per row). Checked with NOT EXISTS against the ledger
  -- instead, the planner, still sizing the ledger as it was before this run's points, scanned the whole ledger per row.
  v_reversed_ids := app.loyalty_reversed_invoices(v_seller);
  SELECT array_agg(DISTINCT t.loyalty_account_id) INTO v_ids
  FROM public.loyalty_transactions t
  WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice' AND t.remaining_points > 0
    AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
    AND NOT v_reversed_ids ? t.source_entity_id::text;
  WITH lots AS (
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.source_entity_id, t.seq
    FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.source_entity_type = 'invoice' AND t.remaining_points > 0
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = t.source_entity_id AND i.status = 'completed')
      AND NOT v_reversed_ids ? t.source_entity_id::text
    FOR UPDATE
  ), acc AS (
    SELECT la.id, la.points_balance FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.id = ANY (v_ids) FOR UPDATE
  ), run AS (
    SELECT lots.*, acc.points_balance - sum(lots.remaining_points) OVER (PARTITION BY lots.loyalty_account_id ORDER BY lots.seq) AS balance_after
    FROM lots JOIN acc ON acc.id = lots.loyalty_account_id
  ), spent AS (
    UPDATE public.loyalty_transactions t SET remaining_points = 0 FROM run WHERE t.id = run.id
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    SELECT v_seller, run.loyalty_account_id, 'reverse', -1, run.remaining_points, run.balance_after, 'invoice', run.source_entity_id,
           'برگشت امتیاز فاکتور مرجوعی یا لغوشده', 'reverse:invoice:' || run.source_entity_id
    FROM run ORDER BY run.seq
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance - tot.points FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_reversed FROM upd;

  -- 3. expire lots (0090: one statement; per account in ledger order)
  SELECT array_agg(DISTINCT t.loyalty_account_id) INTO v_ids FROM public.loyalty_transactions t
  WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day;
  WITH lots AS (
    SELECT t.id, t.loyalty_account_id, t.remaining_points, t.seq FROM public.loyalty_transactions t
    WHERE t.seller_id = v_seller AND t.transaction_type = 'earn' AND t.remaining_points > 0 AND t.expires_at <= v_day
    FOR UPDATE
  ), acc AS (
    SELECT la.id, la.points_balance FROM public.loyalty_accounts la
    WHERE la.seller_id = v_seller AND la.id = ANY (v_ids) FOR UPDATE
  ), run AS (
    SELECT lots.*, acc.points_balance - sum(lots.remaining_points) OVER (PARTITION BY lots.loyalty_account_id ORDER BY lots.seq) AS balance_after
    FROM lots JOIN acc ON acc.id = lots.loyalty_account_id
  ), spent AS (
    UPDATE public.loyalty_transactions t SET remaining_points = 0 FROM run WHERE t.id = run.id
  ), ins AS (
    INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
      source_entity_type, source_entity_id, reason, idempotency_key)
    SELECT v_seller, run.loyalty_account_id, 'expire', -1, run.remaining_points, run.balance_after, 'system', run.id, 'انقضای امتیاز',
           'expire:' || run.id
    FROM run ORDER BY run.seq
    RETURNING loyalty_account_id, points
  ), tot AS (
    SELECT ins.loyalty_account_id, sum(ins.points)::integer AS points, count(*)::integer AS n FROM ins GROUP BY 1
  ), upd AS (
    UPDATE public.loyalty_accounts la SET points_balance = la.points_balance - tot.points FROM tot WHERE la.id = tot.loyalty_account_id
    RETURNING tot.n
  )
  SELECT coalesce(sum(upd.n), 0) INTO v_expired FROM upd;

  v_reversed_ids := app.loyalty_reversed_invoices(v_seller);    -- 0090: as in step 2, with this run's reversals
  -- 4. tiers: points earned (and not reversed) on purchases inside the window
  FOR r IN
    WITH q AS (
      SELECT la.id, la.customer_id, la.tier, la.tier_expires_at,
             coalesce((SELECT sum(t.points) FROM public.loyalty_transactions t
                        WHERE t.seller_id = v_seller AND t.loyalty_account_id = la.id AND t.transaction_type = 'earn'
                          AND t.earned_at >= v_day - make_interval(days => pg.tier_window_days) AND t.earned_at < v_day
                          AND NOT v_reversed_ids ? t.source_entity_id::text), 0) AS qualifying
      FROM public.loyalty_accounts la WHERE la.seller_id = v_seller
    )
    SELECT q.*, nt.code AS new_tier, nt.name AS new_name, nt.min_points AS new_min, nt.benefits AS new_benefits,
           ct.min_points AS cur_min
    FROM q
    CROSS JOIN LATERAL (SELECT * FROM public.loyalty_tiers lt WHERE lt.seller_id = v_seller AND lt.min_points <= q.qualifying
                         ORDER BY lt.min_points DESC LIMIT 1) nt
    LEFT JOIN public.loyalty_tiers ct ON ct.seller_id = v_seller AND ct.code = q.tier
    WHERE q.tier IS DISTINCT FROM nt.code
  LOOP
    IF r.tier IS NULL OR r.new_min > r.cur_min THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      IF r.tier IS NOT NULL THEN
        v_up := v_up + 1;
        -- PDF §12 upgrade notice: a low-risk message through the normal campaign gates
        INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
          recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
        SELECT v_seller, r.customer_id, 'customer', 'loyalty_upgrade', 'ارتقای رده وفاداری',
               format('مشتری به رده %s رسید؛ اطلاع‌رسانی مزایای رده.', r.new_name), 'tier_upgrade',
               jsonb_build_object('tier', r.new_tier, 'tier_name', r.new_name, 'previous_tier', r.tier,
                                  'qualifying_points', r.qualifying, 'threshold', r.new_min, 'benefits', r.new_benefits,
                                  'window_days', pg.tier_window_days),
               1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'approved', now(), 'auto: low risk',
               format('loyalty_upgrade:%s:%s', r.customer_id, r.new_tier), now() + interval '7 days'
        FROM public.customers c WHERE c.seller_id = v_seller AND c.id = r.customer_id AND c.consent_sms AND NOT c.archived_for_marketing
        ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
      END IF;
    ELSIF r.tier_expires_at IS NULL OR r.tier_expires_at <= v_day THEN
      UPDATE public.loyalty_accounts
         SET tier = r.new_tier, tier_expires_at = CASE WHEN r.new_min > 0 THEN v_day + make_interval(days => pg.tier_valid_days) END
       WHERE id = r.id;
      v_down := v_down + 1;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('as_of', p_as_of, 'earned', v_earned, 'reversed', v_reversed, 'expired', v_expired,
                            'upgraded', v_up, 'downgraded', v_down);
END
$function$;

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
  -- 0112: cash-only customers buy on account only when the owner records the sale
  IF v_due > 0 AND coalesce(app.current_seller_role(), '') <> 'owner'
     AND EXISTS (SELECT 1 FROM public.customers c WHERE c.seller_id = v_seller AND c.id = v_cust AND c.cash_only) THEN
    RAISE EXCEPTION 'this customer is cash only: no sale on account' USING ERRCODE = '22023';
  END IF;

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

CREATE OR REPLACE FUNCTION app.wallet_debit_at(p_seller uuid, p_customer uuid, p_amount numeric, p_reason text,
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

ALTER TABLE public.loyalty_programs DROP COLUMN max_points_per_invoice, DROP COLUMN max_discount_per_invoice;
