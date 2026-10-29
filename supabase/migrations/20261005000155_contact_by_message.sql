-- =============================================================================
-- 20261005000155_contact_by_message
-- «۵ تماس امروز» without the phone call: calling is hard for many sellers (a
-- busy counter, customers who do not pick up, shyness). The same five regulars
-- can get a ready personal message instead, sent by the seller from their own
-- phone (SMS or WhatsApp; nothing goes through the platform's SMS and nothing
-- is sent automatically). The list's rules are unchanged (consent, cool-down).
-- - call_logs.outcome: + 'messaged' (one tap after sending); record_call
--   accepts it. A message also starts the 14-day cool-down.
-- - call_results(days): calls and messages counted apart; «reached» = spoke
--   with them or they answered (an outcome other than no answer / message);
--   purchases within 14 days of the first contact, a message included. Still
--   not incremental (no control group): the page says so.
-- Down: refused while message records exist (--allow-data-loss deletes them).
-- =============================================================================

-- +migrate Up

ALTER TABLE public.call_logs DROP CONSTRAINT call_logs_outcome_check;
ALTER TABLE public.call_logs ADD CONSTRAINT call_logs_outcome_check
  CHECK (outcome IN ('will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number', 'messaged'));

CREATE OR REPLACE FUNCTION public.record_call(p_customer uuid, p_outcome text, p_note text, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_id uuid;
BEGIN
  IF p_outcome NOT IN ('will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number', 'messaged') THEN
    RAISE EXCEPTION 'نتیجه تماس یا پیام نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 200 THEN RAISE EXCEPTION 'invalid idempotency key' USING ERRCODE = '22023'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = p_customer AND erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.call_logs (seller_id, customer_id, outcome, note, called_by, idempotency_key)
  VALUES (v_seller, p_customer, p_outcome, nullif(left(btrim(coalesce(p_note, '')), 300), ''), app.current_user_id(), p_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  RETURN coalesce(v_id, (SELECT id FROM public.call_logs WHERE seller_id = v_seller AND idempotency_key = p_key));
END
$function$;

CREATE OR REPLACE FUNCTION public.call_results(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH c AS (     -- each customer's first contact that got through or was a message (0155: messages count as contact)
    SELECT DISTINCT ON (l.customer_id) l.customer_id, l.called_at, l.outcome FROM public.call_logs l
     WHERE l.called_at >= now() - make_interval(days => p_days) AND l.outcome <> 'no_answer'
     ORDER BY l.customer_id, l.called_at
  ), b AS (
    SELECT c.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM c LEFT JOIN public.v_valid_invoices i ON i.customer_id = c.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.called_at AND i.purchased_at < c.called_at + interval '14 days'
     GROUP BY c.customer_id
  )
  SELECT jsonb_build_object('days', p_days,
    'calls', (SELECT count(*) FROM public.call_logs WHERE called_at >= now() - make_interval(days => p_days) AND outcome <> 'messaged'),
    'messages', (SELECT count(*) FROM public.call_logs WHERE called_at >= now() - make_interval(days => p_days) AND outcome = 'messaged'),
    -- spoke with them, or they answered a message (an outcome after the message)
    'reached', (SELECT count(DISTINCT l.customer_id) FROM public.call_logs l
                 WHERE l.called_at >= now() - make_interval(days => p_days) AND l.outcome IN ('will_buy', 'reached', 'not_interested')),
    'contacted', (SELECT count(*) FROM c),
    'buyers', (SELECT count(*) FROM b WHERE orders > 0),
    'revenue', (SELECT coalesce(sum(revenue), 0) FROM b),
    'net_profit', (SELECT coalesce(sum(net_profit), 0) FROM b))
$function$;

-- +migrate Down

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.call_logs WHERE outcome = 'messaged') AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'message records exist; rerun with --allow-data-loss to delete them';
  END IF;
END $$;
DELETE FROM public.call_logs WHERE outcome = 'messaged';
ALTER TABLE public.call_logs DROP CONSTRAINT call_logs_outcome_check;
ALTER TABLE public.call_logs ADD CONSTRAINT call_logs_outcome_check
  CHECK (outcome IN ('will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number'));

CREATE OR REPLACE FUNCTION public.record_call(p_customer uuid, p_outcome text, p_note text, p_key text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_id uuid;
BEGIN
  IF p_outcome NOT IN ('will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number') THEN
    RAISE EXCEPTION 'نتیجه تماس نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_key IS NULL OR length(p_key) NOT BETWEEN 8 AND 200 THEN RAISE EXCEPTION 'invalid idempotency key' USING ERRCODE = '22023'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = p_customer AND erased_at IS NULL) THEN
    RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002';
  END IF;
  INSERT INTO public.call_logs (seller_id, customer_id, outcome, note, called_by, idempotency_key)
  VALUES (v_seller, p_customer, p_outcome, nullif(left(btrim(coalesce(p_note, '')), 300), ''), app.current_user_id(), p_key)
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_id;
  RETURN coalesce(v_id, (SELECT id FROM public.call_logs WHERE seller_id = v_seller AND idempotency_key = p_key));
END
$function$;

CREATE OR REPLACE FUNCTION public.call_results(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH c AS (
    SELECT DISTINCT ON (l.customer_id) l.customer_id, l.called_at, l.outcome FROM public.call_logs l
     WHERE l.called_at >= now() - make_interval(days => p_days) AND l.outcome <> 'no_answer'
     ORDER BY l.customer_id, l.called_at
  ), b AS (
    SELECT c.customer_id, count(i.id) AS orders, coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit
      FROM c LEFT JOIN public.v_valid_invoices i ON i.customer_id = c.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.called_at AND i.purchased_at < c.called_at + interval '14 days'
     GROUP BY c.customer_id
  )
  SELECT jsonb_build_object('days', p_days,
    'calls', (SELECT count(*) FROM public.call_logs WHERE called_at >= now() - make_interval(days => p_days)),
    'reached', (SELECT count(*) FROM c),
    'buyers', (SELECT count(*) FROM b WHERE orders > 0),
    'revenue', (SELECT coalesce(sum(revenue), 0) FROM b),
    'net_profit', (SELECT coalesce(sum(net_profit), 0) FROM b))
$function$;
