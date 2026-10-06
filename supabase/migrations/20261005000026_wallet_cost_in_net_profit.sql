-- =============================================================================
-- 20261005000026_wallet_cost_in_net_profit
-- PDF §8: net_profit = selling_revenue − product_cost − discount_cost −
-- wallet_cost − shipping − communication − operational. Wallet money spent on
-- an invoice is a cost of that invoice.
--
-- * invoices.wallet_amount: wallet money applied to the invoice, kept by a
--   trigger on wallet_transactions (a debit with source invoice adds, its
--   refund subtracts). Only that trigger may change it (guard trigger).
-- * v_valid_invoices (GR-08, the single source of every analysis): net_profit
--   is now after wallet cost; net_profit_before_wallet and wallet_amount are
--   appended. Sales report, RFM, benchmark and campaign measurement follow.
-- * Campaign measurement no longer charges credit spent on a valid invoice in
--   the window a second time (app.campaign_wallet_cost); the total spent stays
--   in the evidence as wallet_spent_total.
-- * wallet_debit refuses more wallet money than is left to pay on the invoice.
-- Down: drops the column (refused while any invoice carries wallet money,
--   unless --allow-data-loss) and restores the view and both functions.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.invoices ADD COLUMN wallet_amount numeric(14, 2) NOT NULL DEFAULT 0 CHECK (wallet_amount >= 0);

/** Only the wallet sync may set invoices.wallet_amount; nobody writes it directly. */
CREATE FUNCTION app.guard_invoice_wallet_amount() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (TG_OP = 'INSERT' AND NEW.wallet_amount <> 0)
     OR (TG_OP = 'UPDATE' AND NEW.wallet_amount IS DISTINCT FROM OLD.wallet_amount
         -- the sync runs inside the wallet functions (app_definer); a session that sets the GUC itself is not enough
         AND NOT (coalesce(current_setting('app.wallet_sync', true), '') = 'on' AND current_user = 'app_definer')) THEN
    RAISE EXCEPTION 'invoices.wallet_amount is maintained by the wallet ledger' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$$;
CREATE TRIGGER invoices_guard_wallet_amount BEFORE INSERT OR UPDATE OF wallet_amount ON public.invoices
  FOR EACH ROW EXECUTE FUNCTION app.guard_invoice_wallet_amount();

/** A debit linked to an invoice adds to its wallet_amount; the refund of that debit subtracts. */
CREATE FUNCTION app.sync_invoice_wallet_amount() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.source_entity_type = 'invoice' AND NEW.source_entity_id IS NOT NULL
     AND (NEW.transaction_type = 'debit' OR (NEW.transaction_type = 'reversal' AND NEW.direction = 1)) THEN
    PERFORM set_config('app.wallet_sync', 'on', true);
    UPDATE public.invoices
       SET wallet_amount = wallet_amount + CASE WHEN NEW.transaction_type = 'debit' THEN NEW.amount ELSE -NEW.amount END
     WHERE seller_id = NEW.seller_id AND id = NEW.source_entity_id;
    PERFORM set_config('app.wallet_sync', '', true);
  END IF;
  RETURN NULL;
END
$$;
CREATE TRIGGER wallet_transactions_sync_invoice AFTER INSERT ON public.wallet_transactions
  FOR EACH ROW EXECUTE FUNCTION app.sync_invoice_wallet_amount();
GRANT SELECT, UPDATE (wallet_amount) ON public.invoices TO app_definer;

-- GR-08 view: same columns, net_profit after wallet cost; two columns appended
CREATE OR REPLACE VIEW public.v_valid_invoices WITH (security_invoker = true) AS
SELECT id, seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount, total_amount,
       (net_profit - wallet_amount)::numeric(14, 2) AS net_profit,
       purchased_at, created_at, updated_at,
       net_profit AS net_profit_before_wallet,
       wallet_amount
FROM public.invoices
WHERE status NOT IN ('cancelled', 'fraudulent', 'invalid');

/** Campaign credit spent, except on valid completed invoices of the window (already in their net profit). */
CREATE FUNCTION app.campaign_wallet_cost(p_seller uuid, p_campaign_id uuid, p_from timestamptz, p_to timestamptz)
RETURNS numeric
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT coalesce(sum(CASE WHEN t.transaction_type = 'debit' THEN al.amount
                           WHEN t.transaction_type = 'reversal' AND t.direction = 1 THEN -al.amount ELSE 0 END), 0)
  FROM public.wallet_transactions lot
  JOIN public.wallet_allocations al ON al.seller_id = lot.seller_id AND al.credit_transaction_id = lot.id
  JOIN public.wallet_transactions t ON t.seller_id = al.seller_id AND t.id = al.transaction_id
  WHERE lot.seller_id = p_seller AND lot.transaction_type = 'credit'
    AND lot.source_entity_type = 'campaign' AND lot.source_entity_id = p_campaign_id
    AND NOT (t.source_entity_type = 'invoice' AND EXISTS (
          SELECT 1 FROM public.v_valid_invoices i
           WHERE i.seller_id = p_seller AND i.id = t.source_entity_id AND i.status = 'completed'
             AND i.purchased_at >= p_from AND i.purchased_at < p_to))
$$;
REVOKE ALL ON FUNCTION app.campaign_wallet_cost(uuid, uuid, timestamptz, timestamptz) FROM PUBLIC;
GRANT CREATE ON SCHEMA app TO app_definer;
ALTER FUNCTION app.campaign_wallet_cost(uuid, uuid, timestamptz, timestamptz) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA app FROM app_definer;

CREATE OR REPLACE FUNCTION app.measure_campaign_at(p_campaign_id uuid, p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := app.day_start(p_as_of);
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_wallet   numeric := 0;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF c.incentive_type = 'wallet_credit' THEN
    -- credit spent on a valid invoice inside the window is already in that invoice's
    -- net profit (v_valid_invoices, migration 0026); only the rest is charged here
    v_wallet := app.campaign_wallet_cost(v_seller, c.id, c.starts_at, least(v_end, v_cutoff));
  END IF;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost - v_wallet;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'wallet_cost', v_wallet,
    'wallet_spent_total', CASE WHEN c.incentive_type = 'wallet_credit' THEN app.wallet_used_from_campaign(v_seller, c.id, NULL) END,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent outside the window''s invoices (inside them it is already in net profit)');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$function$;

CREATE OR REPLACE FUNCTION public.wallet_debit(p_customer_id uuid, p_amount numeric, p_reason text, p_invoice_id uuid, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  IF p_invoice_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.invoices WHERE seller_id = v_seller AND id = p_invoice_id AND customer_id = p_customer_id) THEN
    RAISE EXCEPTION 'invoice not found for this customer' USING ERRCODE = 'P0002';
  END IF;
  -- wallet money on an invoice can never exceed what the invoice costs (migration 0026)
  IF p_invoice_id IS NOT NULL AND p_amount > (SELECT total_amount - wallet_amount FROM public.invoices
                                               WHERE seller_id = v_seller AND id = p_invoice_id) THEN
    RAISE EXCEPTION 'wallet amount exceeds what is left to pay on this invoice' USING ERRCODE = '23514';
  END IF;
  RETURN app.wallet_debit_at(v_seller, p_customer_id, p_amount, p_reason,
                             CASE WHEN p_invoice_id IS NULL THEN 'manual' ELSE 'invoice' END, p_invoice_id, p_idempotency_key, now());
END
$function$;


-- +migrate Down

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.invoices WHERE wallet_amount <> 0)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0026: invoices carry wallet money (net profit would rise again; use --allow-data-loss after exporting)';
  END IF;
END $$;

CREATE OR REPLACE FUNCTION app.measure_campaign_at(p_campaign_id uuid, p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_cutoff   timestamptz := app.day_start(p_as_of);
  v_end      timestamptz;
  v_complete boolean;
  g          record;
  v_cost     numeric;
  v_wallet   numeric := 0;
  v_incr     numeric;
  v_delta    numeric;
  v_z        numeric;
  v_outcome  text;
  v_ev       jsonb;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.starts_at IS NULL OR c.status NOT IN ('running', 'completed', 'measured') THEN
    RAISE EXCEPTION 'campaign has not started (status %)', c.status USING ERRCODE = '55000';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.min_group_size := 10; s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0;
  END IF;

  v_end := c.starts_at + make_interval(days => c.attribution_window_days);
  v_complete := v_cutoff >= v_end;

  WITH per_customer AS (
    SELECT a.group_name, a.customer_id,
           count(i.id) AS orders,
           coalesce(sum(i.net_profit), 0) AS profit,
           coalesce(sum(i.total_amount), 0) AS revenue
    FROM public.campaign_assignments a
    LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id
     AND i.status = 'completed'
     AND i.purchased_at >= c.starts_at
     AND i.purchased_at < least(v_end, v_cutoff)
    WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name IN ('treatment', 'control')
    GROUP BY a.group_name, a.customer_id
  )
  SELECT
    count(*) FILTER (WHERE group_name = 'treatment')                                    AS n_t,
    count(*) FILTER (WHERE group_name = 'control')                                      AS n_c,
    count(*) FILTER (WHERE group_name = 'treatment' AND orders > 0)                     AS conv_t,
    count(*) FILTER (WHERE group_name = 'control' AND orders > 0)                       AS conv_c,
    coalesce(sum(profit) FILTER (WHERE group_name = 'treatment'), 0)                    AS profit_t,
    coalesce(sum(profit) FILTER (WHERE group_name = 'control'), 0)                      AS profit_c,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'treatment'), 0)                   AS revenue_t,
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms WHEN 'email' THEN s.cost_per_message_email
                        ELSE s.cost_per_message_push END
    INTO v_cost
  FROM public.campaign_logs WHERE seller_id = v_seller AND campaign_id = c.id;

  IF c.incentive_type = 'wallet_credit' THEN
    v_wallet := app.wallet_used_from_campaign(v_seller, c.id, NULL);
  END IF;

  IF g.n_t > 0 AND g.n_c > 0 THEN
    v_incr  := round(g.n_t * (g.profit_t / g.n_t - g.profit_c / g.n_c), 0);
    v_delta := v_incr - v_cost - v_wallet;
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    WHEN v_delta > 0 THEN 'positive'
    ELSE 'not_positive' END;

  v_ev := jsonb_build_object(
    'as_of', p_as_of,
    'window', jsonb_build_object('from', c.starts_at, 'to', v_end, 'days', c.attribution_window_days, 'complete', v_complete),
    'method', 'intent-to-treat; Y = net profit of valid completed invoices in the window',
    'treatment', jsonb_build_object('customers', g.n_t, 'converters', g.conv_t,
        'conversion_rate', CASE WHEN g.n_t > 0 THEN round(g.conv_t::numeric / g.n_t, 4) END,
        'net_profit', g.profit_t, 'revenue', g.revenue_t,
        'mean_net_profit', CASE WHEN g.n_t > 0 THEN round(g.profit_t / g.n_t, 0) END),
    'control', jsonb_build_object('customers', g.n_c, 'converters', g.conv_c,
        'conversion_rate', CASE WHEN g.n_c > 0 THEN round(g.conv_c::numeric / g.n_c, 4) END,
        'net_profit', g.profit_c, 'revenue', g.revenue_c,
        'mean_net_profit', CASE WHEN g.n_c > 0 THEN round(g.profit_c / g.n_c, 0) END),
    'lift_incremental_mean_net_profit', CASE WHEN g.n_t > 0 AND g.n_c > 0 THEN round(g.profit_t / g.n_t - g.profit_c / g.n_c, 0) END,
    'uplift_pct', CASE WHEN g.n_t > 0 AND g.n_c > 0 AND g.profit_c > 0
                       THEN round(((g.profit_t / g.n_t) / (g.profit_c / g.n_c) - 1) * 100, 1) END,
    'incremental_net_profit', v_incr,
    'message_cost', v_cost,
    'wallet_cost', v_wallet,
    'delta_net_profit', v_delta,
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent');

  INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
  VALUES (v_seller, c.id, 'campaign', v_outcome, now(), v_ev)
  ON CONFLICT (seller_id, action_type, action_id) DO UPDATE
    SET outcome = EXCLUDED.outcome, measured_at = EXCLUDED.measured_at, evidence = EXCLUDED.evidence;

  IF v_complete AND c.status = 'running' THEN
    UPDATE public.campaigns SET status = 'completed' WHERE id = c.id;
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  ELSIF v_complete AND c.status = 'completed' THEN
    UPDATE public.campaigns SET status = 'measured' WHERE id = c.id;
  END IF;

  RETURN jsonb_build_object('outcome', v_outcome) || v_ev;
END
$function$;

CREATE OR REPLACE FUNCTION public.wallet_debit(p_customer_id uuid, p_amount numeric, p_reason text, p_invoice_id uuid, p_idempotency_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
$function$;


DROP FUNCTION IF EXISTS app.campaign_wallet_cost(uuid, uuid, timestamptz, timestamptz);
DROP VIEW public.v_valid_invoices;
CREATE VIEW public.v_valid_invoices WITH (security_invoker = true) AS
SELECT id, seller_id, customer_id, order_number, status, subtotal, discount_amount, shipping_cost, tax_amount, total_amount,
       net_profit, purchased_at, created_at, updated_at
FROM public.invoices
WHERE status NOT IN ('cancelled', 'fraudulent', 'invalid');
GRANT SELECT ON public.v_valid_invoices TO authenticated, app_definer;
DROP TRIGGER IF EXISTS wallet_transactions_sync_invoice ON public.wallet_transactions;
DROP FUNCTION IF EXISTS app.sync_invoice_wallet_amount();
DROP TRIGGER IF EXISTS invoices_guard_wallet_amount ON public.invoices;
DROP FUNCTION IF EXISTS app.guard_invoice_wallet_amount();
ALTER TABLE public.invoices DROP COLUMN wallet_amount;
