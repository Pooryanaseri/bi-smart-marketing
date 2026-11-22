-- Include posted reward balances on the existing per-invoice receipt.
-- +migrate Up

CREATE OR REPLACE FUNCTION public.claim_receipt_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(request_id uuid, phone text, message text, code text, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_store  text;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled OR NOT s.receipt_enabled THEN RETURN; END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: sent in the morning
  END IF;
  UPDATE public.receipt_requests f SET status = 'failed', last_error = concat_ws(' | ', f.last_error, 'lease expired after max attempts')
   WHERE f.seller_id = v_seller AND f.status = 'sending' AND f.next_attempt_at <= p_now AND f.attempts >= 3;
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'stale'
   WHERE f.seller_id = v_seller AND f.status = 'queued' AND f.queued_at < p_now - interval '2 days';
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'not_contactable'
    FROM public.customers cu
   WHERE f.seller_id = v_seller AND cu.seller_id = f.seller_id AND cu.id = f.customer_id AND f.status IN ('queued', 'sending')
     AND (NOT cu.consent_sms OR cu.archived_for_marketing OR cu.erased_at IS NOT NULL OR cu.sms_undeliverable_at IS NOT NULL);
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'invoice_no_longer_valid'
   WHERE f.seller_id = v_seller AND f.status IN ('queued', 'sending')
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = f.invoice_id AND i.status = 'completed');
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'daily_cap'
   WHERE f.seller_id = v_seller AND f.status = 'queued'
     AND (SELECT count(*) FROM public.campaign_logs l WHERE l.seller_id = v_seller AND l.customer_id = f.customer_id
           AND l.status NOT IN ('suppressed', 'failed') AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;
  RETURN QUERY
  WITH due AS (
    SELECT f.id FROM public.receipt_requests f
    WHERE f.seller_id = v_seller
      AND ((f.status = 'queued' AND (f.next_attempt_at IS NULL OR f.next_attempt_at <= p_now))
        OR (f.status = 'sending' AND f.next_attempt_at <= p_now))
    ORDER BY f.queued_at, f.id LIMIT p_limit
    FOR UPDATE OF f SKIP LOCKED
  ), claimed AS (
    UPDATE public.receipt_requests f SET status = 'sending', attempts = f.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due WHERE f.id = due.id
    RETURNING f.id, f.customer_id, f.code, f.idempotency_key, f.gift_amount
  )
  -- true facts only: the receipt, and the gift when there is one (no deadline, no scarcity: GR-05)
  SELECT cl.id, cu.phone,
         CASE WHEN cl.gift_amount IS NOT NULL
              THEN format('%s: فاکتور خرید شما آماده است. با همین پیوند می‌توانید به دوستتان هدیه خرید اول بدهید.', v_store)
              ELSE format('%s: فاکتور خرید شما آماده است. از خریدتان سپاسگزاریم.', v_store) END ||
         format(E'\nمانده امتیاز قطعی: %s\nمانده کیف پول: %s تومان',
                translate(coalesce(a.points_balance, 0)::text, '0123456789', '۰۱۲۳۴۵۶۷۸۹'),
                translate(trim_scale(coalesce(w.balance, 0))::text, '0123456789.', '۰۱۲۳۴۵۶۷۸۹٫')),
         cl.code, cl.idempotency_key
  FROM claimed cl JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id
  LEFT JOIN public.loyalty_accounts a ON a.seller_id = cu.seller_id AND a.customer_id = cu.id
  LEFT JOIN public.wallet_accounts w ON w.seller_id = cu.seller_id AND w.customer_id = cu.id;
END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.claim_receipt_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(request_id uuid, phone text, message text, code text, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
  v_store  text;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled OR NOT s.receipt_enabled THEN RETURN; END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: sent in the morning
  END IF;
  UPDATE public.receipt_requests f SET status = 'failed', last_error = concat_ws(' | ', f.last_error, 'lease expired after max attempts')
   WHERE f.seller_id = v_seller AND f.status = 'sending' AND f.next_attempt_at <= p_now AND f.attempts >= 3;
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'stale'
   WHERE f.seller_id = v_seller AND f.status = 'queued' AND f.queued_at < p_now - interval '2 days';
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'not_contactable'
    FROM public.customers cu
   WHERE f.seller_id = v_seller AND cu.seller_id = f.seller_id AND cu.id = f.customer_id AND f.status IN ('queued', 'sending')
     AND (NOT cu.consent_sms OR cu.archived_for_marketing OR cu.erased_at IS NOT NULL OR cu.sms_undeliverable_at IS NOT NULL);
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'invoice_no_longer_valid'
   WHERE f.seller_id = v_seller AND f.status IN ('queued', 'sending')
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = f.invoice_id AND i.status = 'completed');
  UPDATE public.receipt_requests f SET status = 'skipped', skip_reason = 'daily_cap'
   WHERE f.seller_id = v_seller AND f.status = 'queued'
     AND (SELECT count(*) FROM public.campaign_logs l WHERE l.seller_id = v_seller AND l.customer_id = f.customer_id
           AND l.status NOT IN ('suppressed', 'failed') AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;
  RETURN QUERY
  WITH due AS (
    SELECT f.id FROM public.receipt_requests f
    WHERE f.seller_id = v_seller
      AND ((f.status = 'queued' AND (f.next_attempt_at IS NULL OR f.next_attempt_at <= p_now))
        OR (f.status = 'sending' AND f.next_attempt_at <= p_now))
    ORDER BY f.queued_at, f.id LIMIT p_limit
    FOR UPDATE OF f SKIP LOCKED
  ), claimed AS (
    UPDATE public.receipt_requests f SET status = 'sending', attempts = f.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due WHERE f.id = due.id
    RETURNING f.id, f.customer_id, f.code, f.idempotency_key, f.gift_amount
  )
  -- true facts only: the receipt, and the gift when there is one (no deadline, no scarcity: GR-05)
  SELECT cl.id, cu.phone,
         CASE WHEN cl.gift_amount IS NOT NULL
              THEN format('%s: فاکتور خرید شما آماده است. با همین پیوند می‌توانید به دوستتان هدیه خرید اول بدهید.', v_store)
              ELSE format('%s: فاکتور خرید شما آماده است. از خریدتان سپاسگزاریم.', v_store) END,
         cl.code, cl.idempotency_key
  FROM claimed cl JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;
