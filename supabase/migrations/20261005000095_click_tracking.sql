-- =============================================================================
-- 20261005000095_click_tracking
-- campaign_logs.clicked_at existed since 0005 and the KPI page counts it
-- (click-through rate), but nothing ever set it: the funnel stopped at
-- "delivered" and a message's effect showed only at a purchase, days later.
-- - messaging_settings.click_url: where the store wants customers to land
--   (its site, Instagram page, a WhatsApp link). https only; owner only;
--   audited. Empty = messages carry no link, exactly as before.
-- - campaign_logs.link_code: a short random code per message (10 base62
--   characters, ~59 bits). The link is APP_BASE_URL/r/<code>: short, because
--   a Persian SMS part holds 70 characters and every character costs.
-- - public.record_click(code, at, counted): the public redirect route calls
--   it (app_public_actions, no seller claim, like delivery receipts). It
--   returns the store's click_url; with counted it sets clicked_at once, for
--   a message actually sent and within 30 days of sending. The route does not
--   count link previews and scanners (HEAD, known bot user agents).
--   The destination receives nothing about the customer.
-- Down: the columns and the function are dropped (clicks recorded so far are
-- lost; clicked_at itself stays, it predates this migration).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

-- 1. a short random code: 10 characters of [0-9A-Za-z] from the random bytes of a v4 uuid (version and variant
--    bytes skipped)
CREATE OR REPLACE FUNCTION app.random_code10()
 RETURNS text
 LANGUAGE sql
 VOLATILE
 SET search_path TO ''
AS $function$
  SELECT string_agg(substr('0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz', 1 + get_byte(b, i) % 62, 1), '' ORDER BY i)
  FROM (SELECT uuid_send(gen_random_uuid()) AS b) u, unnest(ARRAY[0, 1, 2, 3, 4, 5, 9, 10, 11, 12]) AS i
$function$;

ALTER TABLE public.campaign_logs ADD COLUMN link_code text NOT NULL DEFAULT app.random_code10();
CREATE UNIQUE INDEX uq_campaign_logs_link_code ON public.campaign_logs (link_code);
COMMENT ON COLUMN public.campaign_logs.link_code IS 'the message''s short link code (0095): APP_BASE_URL/r/<code> records the click';

-- 2. where a click lands
ALTER TABLE public.messaging_settings
  ADD COLUMN click_url text CONSTRAINT messaging_settings_click_url_check CHECK (click_url ~ '^https://[^\s/$.?#][^\s]{2,}$' AND char_length(click_url) <= 300);
COMMENT ON COLUMN public.messaging_settings.click_url IS 'where a message''s link lands (0095); NULL = messages carry no link';
GRANT UPDATE (click_url) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url');

-- 3. the click: system path (no seller claim; the code identifies one message). Returns the destination, or NULL.
CREATE OR REPLACE FUNCTION public.record_click(p_code text, p_at timestamptz DEFAULT now(), p_counted boolean DEFAULT true)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  l   record;
  url text;
BEGIN
  IF p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' THEN RETURN NULL; END IF;
  SELECT g.id, g.seller_id, g.sent_at, g.clicked_at INTO l FROM public.campaign_logs g WHERE g.link_code = p_code;
  IF NOT FOUND OR l.sent_at IS NULL THEN RETURN NULL; END IF;
  SELECT m.click_url INTO url FROM public.messaging_settings m WHERE m.seller_id = l.seller_id;
  IF url IS NULL THEN RETURN NULL; END IF;
  IF p_counted AND l.clicked_at IS NULL AND p_at >= l.sent_at AND p_at < l.sent_at + interval '30 days' THEN
    UPDATE public.campaign_logs SET clicked_at = p_at WHERE id = l.id AND clicked_at IS NULL;
  END IF;
  RETURN url;
END
$function$;
REVOKE ALL ON FUNCTION public.record_click(text, timestamptz, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_click(text, timestamptz, boolean) TO app_public_actions;

-- 4. the worker reads the codes of the messages it is sending (its own seller's, by RLS)
CREATE OR REPLACE FUNCTION public.message_link_codes(p_log_ids uuid[])
 RETURNS TABLE (log_id uuid, link_code text, click_url text)
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT g.id, g.link_code, m.click_url
  FROM public.campaign_logs g
  JOIN public.messaging_settings m ON m.seller_id = g.seller_id
  WHERE g.id = ANY (p_log_ids) AND g.seller_id = app.require_seller()
$function$;
ALTER FUNCTION public.message_link_codes(uuid[]) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.message_link_codes(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.message_link_codes(uuid[]) TO app_worker;

-- the store's destination, for the worker before it claims a batch (it prices the SMS footer with the link)
CREATE OR REPLACE FUNCTION public.store_click_url()
 RETURNS text
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT m.click_url FROM public.messaging_settings m WHERE m.seller_id = app.require_seller()
$function$;
ALTER FUNCTION public.store_click_url() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.store_click_url() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.store_click_url() TO app_worker;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
DROP FUNCTION IF EXISTS public.store_click_url();
DROP FUNCTION IF EXISTS public.message_link_codes(uuid[]);
DROP FUNCTION IF EXISTS public.record_click(text, timestamptz, boolean);
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct');
REVOKE UPDATE (click_url) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS click_url;
DROP INDEX IF EXISTS public.uq_campaign_logs_link_code;
ALTER TABLE public.campaign_logs DROP COLUMN IF EXISTS link_code;
DROP FUNCTION IF EXISTS app.random_code10();
