-- =============================================================================
-- 20261005000137_customer_page
-- «صفحه من» and the public review.
-- - customers.page_code: a random 10-character code per customer. /m/<code>
--   shows the customer their own wallet (balance, each credit and its expiry),
--   loyalty points and tier, the last purchases (valid invoices, GR-08), and their
--   friend gift link when they have one that is still good. A reason to come back
--   that is entirely real. The receipt page links to it. Opening records nothing;
--   opt-out is one button. Erased customers have no page.
-- - messaging_settings.review_url (https only; the owner's): the feedback page
--   invites a customer who answered 5 to leave a public review there. No
--   incentive is offered for it (no bought reviews); low scores go to the owner
--   as before.
-- Down: drops both columns and restores feedback_page / receipt_page.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.customers ADD COLUMN page_code text NOT NULL DEFAULT app.random_code10();
CREATE UNIQUE INDEX uq_customers_page_code ON public.customers (page_code);
ALTER TABLE public.messaging_settings ADD COLUMN review_url text
  CONSTRAINT messaging_settings_review_url_check CHECK (review_url ~ '^https://[^[:space:]]{4,}$' AND char_length(review_url) <= 300);
GRANT UPDATE (review_url) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled,owner_brief_enabled,owner_bale_chat_id,review_url');

CREATE OR REPLACE FUNCTION public.customer_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'first_name', cu.first_name,
    'wallet', coalesce((SELECT w.balance FROM public.wallet_accounts w WHERE w.seller_id = cu.seller_id AND w.customer_id = cu.id), 0),
    'credits', (SELECT coalesce(jsonb_agg(jsonb_build_object('amount', t.remaining_amount, 'expires_at', t.expires_at, 'reason', t.reason)
                  ORDER BY t.expires_at NULLS LAST), '[]'::jsonb)
                  FROM public.wallet_transactions t JOIN public.wallet_accounts w ON w.id = t.wallet_account_id
                 WHERE w.seller_id = cu.seller_id AND w.customer_id = cu.id AND t.transaction_type = 'credit' AND t.remaining_amount > 0
                   AND (t.expires_at IS NULL OR t.expires_at > now())),
    'points', (SELECT jsonb_build_object('points', l.points_balance, 'tier', coalesce(lt.name, l.tier))
                 FROM public.loyalty_accounts l LEFT JOIN public.loyalty_tiers lt ON lt.seller_id = l.seller_id AND lt.code = l.tier
                WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id AND l.points_balance > 0),
    'purchases', (SELECT coalesce(jsonb_agg(x ORDER BY x ->> 'at' DESC), '[]'::jsonb) FROM (
                    SELECT jsonb_build_object('at', i.purchased_at, 'number', i.order_number, 'total', i.total_amount) AS x
                      FROM public.v_valid_invoices i WHERE i.seller_id = cu.seller_id AND i.customer_id = cu.id AND i.status = 'completed'
                     ORDER BY i.purchased_at DESC LIMIT 5) q),
    'gift', (SELECT jsonb_build_object('link', g.code, 'amount', pg.referee_reward, 'days', pg.referee_reward_days)
               FROM public.gift_links g JOIN public.referral_programs pg ON pg.seller_id = g.seller_id
              WHERE g.seller_id = cu.seller_id AND g.customer_id = cu.id AND g.kind = 'friend' AND g.active AND pg.enabled
                AND pg.referee_reward > 0 AND g.eligible_checked_at > now() - interval '60 days'),
    'subscribed', cu.consent_sms AND NOT cu.archived_for_marketing)
  FROM public.customers cu JOIN public.sellers s ON s.id = cu.seller_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND cu.page_code = p_code AND cu.erased_at IS NULL AND s.status = 'active'
$function$;
REVOKE ALL ON FUNCTION public.customer_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.customer_page(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.opt_out_by_page(p_code text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE c public.customers%ROWTYPE;
BEGIN
  SELECT * INTO c FROM public.customers WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND page_code = p_code AND erased_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown page' USING ERRCODE = 'P0002'; END IF;
  PERFORM set_config('app.consent_source', 'opt_out_link', true);
  PERFORM set_config('app.consent_evidence', 'opt-out on the customer page', true);
  UPDATE public.customers SET consent_sms = false WHERE seller_id = c.seller_id AND id = c.id;
  UPDATE public.campaign_logs SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = c.seller_id AND customer_id = c.id AND status IN ('queued', 'sending')
     AND campaign_id IN (SELECT id FROM public.campaigns WHERE seller_id = c.seller_id AND channel = 'sms');
  UPDATE public.receipt_requests SET status = 'skipped', skip_reason = 'opted_out'
   WHERE seller_id = c.seller_id AND customer_id = c.id AND status IN ('queued', 'sending');
  UPDATE public.feedback_requests SET status = 'skipped', skip_reason = 'opted_out'
   WHERE seller_id = c.seller_id AND customer_id = c.id AND status IN ('queued', 'sending');
  RETURN true;
END
$function$;
REVOKE ALL ON FUNCTION public.opt_out_by_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.opt_out_by_page(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.feedback_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'answered', f.answered_at IS NOT NULL, 'score', f.score,
                            'review_url', (SELECT m.review_url FROM public.messaging_settings m WHERE m.seller_id = f.seller_id),
                            'open', f.sent_at IS NOT NULL AND f.answered_at IS NULL AND now() < f.sent_at + interval '30 days')
  FROM public.feedback_requests f JOIN public.sellers s ON s.id = f.seller_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.sent_at IS NOT NULL
$function$;

CREATE OR REPLACE FUNCTION public.receipt_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'store', s.name, 'first_name', cu.first_name, 'order_number', i.order_number, 'purchased_at', i.purchased_at,
    'items', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', p.name, 'quantity', it.quantity, 'unit_price', it.unit_price,
                       'line_total', it.quantity * it.unit_price - it.discount_amount) ORDER BY p.name), '[]'::jsonb)
                FROM public.invoice_items it JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
               WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id),
    'subtotal', i.subtotal, 'discount', i.discount_amount, 'shipping', i.shipping_cost, 'tax', i.tax_amount,
    'total', i.total_amount, 'wallet', i.wallet_amount,
    'valid', EXISTS (SELECT 1 FROM public.v_valid_invoices v WHERE v.seller_id = i.seller_id AND v.id = i.id),
    'gift', CASE WHEN l.id IS NOT NULL AND l.active THEN jsonb_build_object('amount', r.gift_amount, 'days', r.gift_days, 'link', l.code) END,
    'subscribed', cu.consent_sms AND NOT cu.archived_for_marketing, 'page', cu.page_code)
  FROM public.receipt_requests r
  JOIN public.sellers s ON s.id = r.seller_id
  JOIN public.invoices i ON i.seller_id = r.seller_id AND i.id = r.invoice_id
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  LEFT JOIN public.gift_links l ON l.seller_id = r.seller_id AND l.id = r.gift_link_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND r.code = p_code AND r.sent_at IS NOT NULL AND r.sent_at > now() - interval '365 days'
    AND cu.erased_at IS NULL
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.receipt_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'store', s.name, 'first_name', cu.first_name, 'order_number', i.order_number, 'purchased_at', i.purchased_at,
    'items', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', p.name, 'quantity', it.quantity, 'unit_price', it.unit_price,
                       'line_total', it.quantity * it.unit_price - it.discount_amount) ORDER BY p.name), '[]'::jsonb)
                FROM public.invoice_items it JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
               WHERE it.seller_id = i.seller_id AND it.invoice_id = i.id),
    'subtotal', i.subtotal, 'discount', i.discount_amount, 'shipping', i.shipping_cost, 'tax', i.tax_amount,
    'total', i.total_amount, 'wallet', i.wallet_amount,
    'valid', EXISTS (SELECT 1 FROM public.v_valid_invoices v WHERE v.seller_id = i.seller_id AND v.id = i.id),
    'gift', CASE WHEN l.id IS NOT NULL AND l.active THEN jsonb_build_object('amount', r.gift_amount, 'days', r.gift_days, 'link', l.code) END,
    'subscribed', cu.consent_sms AND NOT cu.archived_for_marketing)
  FROM public.receipt_requests r
  JOIN public.sellers s ON s.id = r.seller_id
  JOIN public.invoices i ON i.seller_id = r.seller_id AND i.id = r.invoice_id
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  LEFT JOIN public.gift_links l ON l.seller_id = r.seller_id AND l.id = r.gift_link_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND r.code = p_code AND r.sent_at IS NOT NULL AND r.sent_at > now() - interval '365 days'
    AND cu.erased_at IS NULL
$function$;

CREATE OR REPLACE FUNCTION public.feedback_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'answered', f.answered_at IS NOT NULL, 'score', f.score,
                            'open', f.sent_at IS NOT NULL AND f.answered_at IS NULL AND now() < f.sent_at + interval '30 days')
  FROM public.feedback_requests f JOIN public.sellers s ON s.id = f.seller_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.sent_at IS NOT NULL
$function$;

DROP FUNCTION IF EXISTS public.opt_out_by_page(text);
DROP FUNCTION IF EXISTS public.customer_page(text);
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days,bale_preferred,birthday_enabled,birthday_discount_pct,receipt_enabled,owner_brief_enabled,owner_bale_chat_id');

REVOKE UPDATE (review_url) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS review_url;
DROP INDEX IF EXISTS public.uq_customers_page_code;
ALTER TABLE public.customers DROP COLUMN IF EXISTS page_code;
