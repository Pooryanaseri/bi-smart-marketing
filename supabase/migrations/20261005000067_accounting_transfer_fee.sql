-- =============================================================================
-- 20261005000067_accounting_transfer_fee
-- A transfer may carry a fee: the gateway (1107), the courier (1108) or the
-- bank pays out less than it holds. One entry: Dr destination (amount − fee),
-- Dr «کارمزد بانک و درگاه» (6105), Cr source (amount); so the clearing
-- accounts reach exactly zero without a second document.
-- - acc_money(p): optional p.fee (>= 0, < amount, transfers only).
-- Down: the old acc_money (transfers with a fee stay in the journal).
-- =============================================================================

-- +migrate Up

-- the system account of bank and gateway fees
CREATE FUNCTION app.acc_fee_account(p_seller uuid) RETURNS uuid LANGUAGE plpgsql STABLE SET search_path = '' AS $$
DECLARE v uuid;
BEGIN
  SELECT id INTO v FROM public.acc_accounts WHERE seller_id = p_seller AND code = '6105' AND is_system;
  IF v IS NULL THEN RAISE EXCEPTION 'the fee account (6105) is missing' USING ERRCODE = 'P0002'; END IF;
  RETURN v;
END $$;
REVOKE ALL ON FUNCTION app.acc_fee_account(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acc_fee_account(uuid) TO app_definer;

CREATE OR REPLACE FUNCTION public.acc_money(p jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_kind text := p ->> 'kind'; v_amt numeric := app.acc_amount(p, 'amount');
  v_acc uuid; v_note text := coalesce(' - ' || nullif(btrim(p ->> 'note'), ''), ''); v_cust uuid := nullif(p ->> 'customer_id', '')::uuid;
  v_sup uuid := nullif(p ->> 'supplier_id', '')::uuid; v_to uuid; v_lines jsonb; v_desc text;
  v_fee numeric := app.acc_amount(p, 'fee');
BEGIN
  IF length(coalesce(p ->> 'idempotency_key', '')) < 8 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);
  IF v_kind IN ('capital', 'owner_draw') THEN PERFORM app.acc_require_owner(); END IF;
  IF v_amt <= 0 THEN RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023'; END IF;
  v_acc := app.acc_money_account(v_seller, (p ->> 'account_id')::uuid);
  IF nullif(btrim(p ->> 'fee'), '') IS NOT NULL AND app.parse_amount(p ->> 'fee') IS NULL THEN
    RAISE EXCEPTION 'the fee is not a valid amount' USING ERRCODE = '22023';
  END IF;
  IF v_fee > 0 AND v_kind <> 'transfer' THEN RAISE EXCEPTION 'a fee is recorded with a transfer only' USING ERRCODE = '22023'; END IF;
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
    -- 0067: the gateway, the courier or the bank keeps a fee: amount leaves the source, amount - fee arrives, the fee is an expense
    IF v_fee >= v_amt THEN RAISE EXCEPTION 'the fee must be less than the amount' USING ERRCODE = '22023'; END IF;
    v_desc := 'انتقال بین حساب‌ها' || CASE WHEN v_fee > 0 THEN ' (کارمزد ' || v_fee || ')' ELSE '' END;
    v_lines := jsonb_build_array(jsonb_build_object('account_id', v_to, 'debit', v_amt - v_fee),
                                 jsonb_build_object('account_id', app.acc_fee_account(v_seller), 'debit', v_fee),
                                 jsonb_build_object('account_id', v_acc, 'credit', v_amt));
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

-- +migrate Down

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
DROP FUNCTION IF EXISTS app.acc_fee_account(uuid);
