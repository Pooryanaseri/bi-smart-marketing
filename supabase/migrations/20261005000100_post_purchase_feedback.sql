-- =============================================================================
-- 20261005000100_post_purchase_feedback
-- The satisfaction score was a guess from returns; nobody asked the customer.
-- An unhappy customer usually just does not come back.
-- - messaging_settings.feedback_enabled (off by default) / feedback_after_days
--   (3): the owner's choice, audited.
-- - feedback_requests: one per valid completed invoice with a known customer
--   who consents to SMS, after_days after the purchase, at most one per
--   customer in 90 days (idempotency_key feedback:<invoice>). Not for an
--   archived, erased, unreachable (0099) or globally held-out customer.
-- - The worker queues them nightly (queue_feedback_requests) and sends them
--   with the outbox (claim_feedback_batch / report_feedback_send): the store's
--   kill switch, quiet hours and daily cap apply; consent is checked again at
--   send time; 3 attempts; a request not sent within 3 days is dropped.
-- - The message has one short link APP_BASE_URL/f/<code>: a page with five
--   choices and an optional comment, and an opt-out button (withdraws SMS
--   consent like the unsubscribe link). Opening the page records nothing.
--   submit_feedback / opt_out_by_feedback run as app_public_actions without a
--   seller claim, by the code only; one answer per request, within 30 days.
-- - public.feedback_summary(days): sent, answered, response rate, average,
--   distribution and the latest low scores with their comments (evidence).
-- - No incentive is offered for an answer (no bought reviews).
-- Down: refused while answers exist (--allow-data-loss drops them).
-- =============================================================================

-- +migrate Up

-- app_definer owns functions in schema public: it needs CREATE on the schema while ownership moves (not a superuser on Supabase); revoked at the end
GRANT CREATE ON SCHEMA public TO app_definer;

ALTER TABLE public.messaging_settings
  ADD COLUMN feedback_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN feedback_after_days smallint NOT NULL DEFAULT 3 CONSTRAINT messaging_settings_feedback_after_days_check CHECK (feedback_after_days BETWEEN 1 AND 14);
GRANT UPDATE (feedback_enabled, feedback_after_days) ON public.messaging_settings TO authenticated;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url,feedback_enabled,feedback_after_days');

CREATE TABLE public.feedback_requests (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id           uuid NOT NULL REFERENCES public.sellers (id),
  customer_id         uuid NOT NULL,
  invoice_id          uuid NOT NULL,
  code                text NOT NULL DEFAULT app.random_code10(),
  status              text NOT NULL DEFAULT 'queued'
    CONSTRAINT feedback_requests_status_check CHECK (status IN ('queued', 'sending', 'sent', 'failed', 'skipped')),
  skip_reason         text,
  queued_at           timestamptz NOT NULL DEFAULT now(),
  next_attempt_at     timestamptz,
  attempts            smallint NOT NULL DEFAULT 0,
  sent_at             timestamptz,
  provider            text,
  provider_message_id text,
  last_error          text,
  score               smallint CONSTRAINT feedback_requests_score_check CHECK (score BETWEEN 1 AND 5),
  comment             text CONSTRAINT feedback_requests_comment_check CHECK (char_length(comment) <= 500),
  answered_at         timestamptz,
  idempotency_key     text NOT NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT feedback_requests_customer_fk FOREIGN KEY (seller_id, customer_id) REFERENCES public.customers (seller_id, id),
  CONSTRAINT feedback_requests_invoice_fk FOREIGN KEY (seller_id, invoice_id) REFERENCES public.invoices (seller_id, id),
  CONSTRAINT feedback_requests_idempotency UNIQUE (seller_id, idempotency_key),
  CONSTRAINT feedback_requests_answer CHECK ((score IS NULL) = (answered_at IS NULL))
);
COMMENT ON TABLE public.feedback_requests IS 'one question after a purchase (0100): how satisfied, 1..5, and an optional comment';
CREATE UNIQUE INDEX uq_feedback_requests_code ON public.feedback_requests (code);
CREATE INDEX idx_feedback_requests_seller_due ON public.feedback_requests (seller_id, status, next_attempt_at);
CREATE INDEX idx_feedback_requests_seller_customer ON public.feedback_requests (seller_id, customer_id, queued_at);
CREATE INDEX idx_feedback_requests_seller_answered ON public.feedback_requests (seller_id, answered_at) WHERE answered_at IS NOT NULL;
ALTER TABLE public.feedback_requests ENABLE ROW LEVEL SECURITY;
CREATE POLICY feedback_requests_tenant_select ON public.feedback_requests FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY feedback_requests_definer_tenant ON public.feedback_requests FOR ALL TO app_definer
  USING (seller_id = (SELECT app.current_seller_id())) WITH CHECK (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.feedback_requests FROM anon, authenticated;
GRANT SELECT ON public.feedback_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.feedback_requests TO app_definer;
CREATE TRIGGER feedback_requests_enforce_seller_id BEFORE INSERT OR UPDATE ON public.feedback_requests
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

-- the night's queue: purchases after_days ago (Tehran date), valid and completed, a customer who may be messaged
CREATE OR REPLACE FUNCTION public.queue_feedback_requests(p_as_of date)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); s public.messaging_settings%ROWTYPE; n integer;
BEGIN
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.feedback_enabled THEN RETURN 0; END IF;
  INSERT INTO public.feedback_requests (seller_id, customer_id, invoice_id, idempotency_key, next_attempt_at)
  SELECT DISTINCT ON (i.customer_id) v_seller, i.customer_id, i.id, 'feedback:' || i.id, NULL
  FROM public.v_valid_invoices i
  JOIN public.customers cu ON cu.seller_id = i.seller_id AND cu.id = i.customer_id
  WHERE i.seller_id = v_seller AND i.status = 'completed'
    AND (i.purchased_at AT TIME ZONE s.timezone)::date = p_as_of - s.feedback_after_days
    AND cu.consent_sms AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND cu.sms_undeliverable_at IS NULL AND NOT app.in_global_holdout(v_seller, cu.id)
    AND NOT EXISTS (SELECT 1 FROM public.feedback_requests f WHERE f.seller_id = v_seller AND f.customer_id = cu.id
                     AND f.queued_at > app.day_start(p_as_of) - interval '90 days')
  ORDER BY i.customer_id, i.purchased_at DESC
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$function$;
ALTER FUNCTION public.queue_feedback_requests(date) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.queue_feedback_requests(date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.queue_feedback_requests(date) TO app_worker;

-- the outbox's claim for questions: same kill switch, quiet hours and daily cap as campaign messages
CREATE OR REPLACE FUNCTION public.claim_feedback_batch(p_limit integer DEFAULT 50, p_now timestamptz DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE (request_id uuid, phone text, message text, code text, idempotency_key text)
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
  IF NOT FOUND OR NOT s.messaging_enabled OR NOT s.feedback_enabled THEN RETURN; END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;
  -- dead letters, stale requests, and what may no longer be sent
  UPDATE public.feedback_requests f SET status = 'failed', last_error = concat_ws(' | ', f.last_error, 'lease expired after max attempts')
   WHERE f.seller_id = v_seller AND f.status = 'sending' AND f.next_attempt_at <= p_now AND f.attempts >= 3;
  UPDATE public.feedback_requests f SET status = 'skipped', skip_reason = 'stale'
   WHERE f.seller_id = v_seller AND f.status = 'queued' AND f.queued_at < p_now - interval '3 days';
  UPDATE public.feedback_requests f SET status = 'skipped', skip_reason = 'not_contactable'
    FROM public.customers cu
   WHERE f.seller_id = v_seller AND cu.seller_id = f.seller_id AND cu.id = f.customer_id AND f.status IN ('queued', 'sending')
     AND (NOT cu.consent_sms OR cu.archived_for_marketing OR cu.erased_at IS NOT NULL OR cu.sms_undeliverable_at IS NOT NULL);
  UPDATE public.feedback_requests f SET status = 'skipped', skip_reason = 'daily_cap'
   WHERE f.seller_id = v_seller AND f.status = 'queued'
     AND (SELECT count(*) FROM public.campaign_logs l WHERE l.seller_id = v_seller AND l.customer_id = f.customer_id
           AND l.status NOT IN ('suppressed', 'failed') AND (l.queued_at AT TIME ZONE s.timezone)::date = v_local::date) >= s.daily_message_cap;
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;
  RETURN QUERY
  WITH due AS (
    SELECT f.id FROM public.feedback_requests f
    WHERE f.seller_id = v_seller
      AND ((f.status = 'queued' AND (f.next_attempt_at IS NULL OR f.next_attempt_at <= p_now))
        OR (f.status = 'sending' AND f.next_attempt_at <= p_now))
    ORDER BY f.queued_at, f.id LIMIT p_limit
    FOR UPDATE OF f SKIP LOCKED
  ), claimed AS (
    UPDATE public.feedback_requests f SET status = 'sending', attempts = f.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due WHERE f.id = due.id
    RETURNING f.id, f.customer_id, f.code, f.idempotency_key
  )
  SELECT cl.id, cu.phone, app.suggestion_message('feedback', 0, v_store), cl.code, cl.idempotency_key
  FROM claimed cl JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;
ALTER FUNCTION public.claim_feedback_batch(integer, timestamptz, integer) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.claim_feedback_batch(integer, timestamptz, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_feedback_batch(integer, timestamptz, integer) TO app_worker;

CREATE OR REPLACE FUNCTION public.report_feedback_send(p_id uuid, p_ok boolean, p_provider text, p_provider_message_id text,
                                                       p_error text, p_now timestamptz DEFAULT now())
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); f public.feedback_requests%ROWTYPE;
BEGIN
  SELECT * INTO f FROM public.feedback_requests WHERE seller_id = v_seller AND id = p_id FOR UPDATE;
  IF NOT FOUND OR f.status <> 'sending' THEN RETURN coalesce(f.status, 'unknown'); END IF;
  IF p_ok THEN
    UPDATE public.feedback_requests SET status = 'sent', sent_at = p_now, next_attempt_at = NULL, provider = p_provider,
           provider_message_id = p_provider_message_id WHERE id = p_id;
    RETURN 'sent';
  END IF;
  UPDATE public.feedback_requests
     SET status = CASE WHEN f.attempts >= 3 THEN 'failed' ELSE 'queued' END,
         next_attempt_at = CASE WHEN f.attempts >= 3 THEN NULL ELSE p_now + make_interval(mins => 10 * f.attempts) END,
         last_error = left(p_error, 300)
   WHERE id = p_id;
  RETURN CASE WHEN f.attempts >= 3 THEN 'failed' ELSE 'queued' END;
END
$function$;
ALTER FUNCTION public.report_feedback_send(uuid, boolean, text, text, text, timestamptz) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.report_feedback_send(uuid, boolean, text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.report_feedback_send(uuid, boolean, text, text, text, timestamptz) TO app_worker;

-- the public page, by code only (system path, app_public_actions): what to show, the answer, the opt-out
CREATE OR REPLACE FUNCTION public.feedback_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'answered', f.answered_at IS NOT NULL, 'score', f.score,
                            'open', f.sent_at IS NOT NULL AND f.answered_at IS NULL AND now() < f.sent_at + interval '30 days')
  FROM public.feedback_requests f JOIN public.sellers s ON s.id = f.seller_id
  WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.sent_at IS NOT NULL
$function$;
REVOKE ALL ON FUNCTION public.feedback_page(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.feedback_page(text) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.submit_feedback(p_code text, p_score integer, p_comment text DEFAULT NULL, p_at timestamptz DEFAULT now())
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.feedback_requests%ROWTYPE;
BEGIN
  IF p_code IS NULL OR p_code !~ '^[0-9A-Za-z]{10}$' OR p_score IS NULL OR p_score NOT BETWEEN 1 AND 5 THEN RETURN 'invalid'; END IF;
  SELECT * INTO f FROM public.feedback_requests WHERE code = p_code FOR UPDATE;
  IF NOT FOUND OR f.sent_at IS NULL THEN RETURN 'unknown'; END IF;
  IF f.answered_at IS NOT NULL THEN RETURN 'answered'; END IF;
  IF p_at >= f.sent_at + interval '30 days' THEN RETURN 'expired'; END IF;
  UPDATE public.feedback_requests SET score = p_score, comment = nullif(left(btrim(p_comment), 500), ''), answered_at = p_at WHERE id = f.id;
  RETURN 'saved';
END
$function$;
REVOKE ALL ON FUNCTION public.submit_feedback(text, integer, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_feedback(text, integer, text, timestamptz) TO app_public_actions;

CREATE OR REPLACE FUNCTION public.opt_out_by_feedback(p_code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.feedback_requests%ROWTYPE; v_pending integer;
BEGIN
  SELECT * INTO f FROM public.feedback_requests WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND code = p_code AND sent_at IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'unknown message' USING ERRCODE = 'P0002'; END IF;
  PERFORM set_config('app.consent_source', 'opt_out_link', true);
  PERFORM set_config('app.consent_evidence', 'opt-out on the feedback page of request ' || f.id, true);
  UPDATE public.customers SET consent_sms = false WHERE seller_id = f.seller_id AND id = f.customer_id;
  UPDATE public.campaign_logs SET status = 'suppressed', suppression_reason = 'opted_out', next_attempt_at = NULL
   WHERE seller_id = f.seller_id AND customer_id = f.customer_id AND status IN ('queued', 'sending')
     AND campaign_id IN (SELECT id FROM public.campaigns WHERE seller_id = f.seller_id AND channel = 'sms');
  GET DIAGNOSTICS v_pending = ROW_COUNT;
  UPDATE public.feedback_requests SET status = 'skipped', skip_reason = 'opted_out'
   WHERE seller_id = f.seller_id AND customer_id = f.customer_id AND status IN ('queued', 'sending');
  RETURN jsonb_build_object('pending_suppressed', v_pending);
END
$function$;
REVOKE ALL ON FUNCTION public.opt_out_by_feedback(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.opt_out_by_feedback(text) TO app_public_actions;

-- the owner's view (RLS): what customers said
CREATE OR REPLACE FUNCTION public.feedback_summary(p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH f AS (SELECT * FROM public.feedback_requests WHERE sent_at >= now() - make_interval(days => p_days))
  SELECT jsonb_build_object(
    'days', p_days,
    'sent', (SELECT count(*) FROM f),
    'answered', (SELECT count(*) FROM f WHERE answered_at IS NOT NULL),
    'response_rate', (SELECT round(count(*) FILTER (WHERE answered_at IS NOT NULL)::numeric / nullif(count(*), 0), 3) FROM f),
    'average', (SELECT round(avg(score), 2) FROM f),
    'distribution', (SELECT jsonb_object_agg(g, (SELECT count(*) FROM f WHERE score = g)) FROM generate_series(1, 5) g),
    'low', (SELECT coalesce(jsonb_agg(jsonb_build_object('customer_id', x.customer_id, 'score', x.score, 'comment', x.comment,
                      'answered_at', x.answered_at, 'customer', x.customer) ORDER BY x.answered_at DESC), '[]'::jsonb)
            FROM (SELECT f.customer_id, f.score, f.comment, f.answered_at,
                         coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code) AS customer
                    FROM f JOIN public.customers cu ON cu.seller_id = f.seller_id AND cu.id = f.customer_id
                   WHERE f.score <= 2 ORDER BY f.answered_at DESC LIMIT 20) x))
$function$;
REVOKE ALL ON FUNCTION public.feedback_summary(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.feedback_summary(integer) TO authenticated;

-- the message text (wording for the store's kind, 0093, applies through app.suggestion_message)

CREATE OR REPLACE FUNCTION app.suggestion_message_base(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام، %s که در %s سراغش را گرفته بودید اکنون موجود است. اگر خواستید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام، ممنون که درباره %s از %s پرسیدید. اگر سؤال دیگری دارید یا خواستید برایتان کنار بگذاریم، کافی است پاسخ دهید.', p_product, p_store)
    -- 0100: the post-purchase question; the link (opinion or opt-out) follows on its own line
    WHEN p_type = 'feedback'
      THEN format('سلام، از خرید شما از %s سپاسگزاریم. اگر فرصت دارید، با یک کلیک بگویید چقدر راضی بودید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

REVOKE CREATE ON SCHEMA public FROM app_definer;

-- +migrate Down
CREATE OR REPLACE FUNCTION app.suggestion_message_base(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام، %s که در %s سراغش را گرفته بودید اکنون موجود است. اگر خواستید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام، ممنون که درباره %s از %s پرسیدید. اگر سؤال دیگری دارید یا خواستید برایتان کنار بگذاریم، کافی است پاسخ دهید.', p_product, p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.feedback_requests WHERE answered_at IS NOT NULL)
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'customers'' answers exist; rerun with --allow-data-loss to drop them';
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.feedback_summary(integer);
DROP FUNCTION IF EXISTS public.opt_out_by_feedback(text);
DROP FUNCTION IF EXISTS public.submit_feedback(text, integer, text, timestamptz);
DROP FUNCTION IF EXISTS public.feedback_page(text);
DROP FUNCTION IF EXISTS public.report_feedback_send(uuid, boolean, text, text, text, timestamptz);
DROP FUNCTION IF EXISTS public.claim_feedback_batch(integer, timestamptz, integer);
DROP FUNCTION IF EXISTS public.queue_feedback_requests(date);
DROP TABLE IF EXISTS public.feedback_requests;
DROP TRIGGER messaging_settings_audit ON public.messaging_settings;
CREATE TRIGGER messaging_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.messaging_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('messaging_settings', 'seller_id', 'messaging_enabled,daily_message_cap,quiet_hours_start,quiet_hours_end,timezone,cost_per_message_sms,cost_per_message_email,cost_per_message_push,high_risk_threshold,max_discount_pct,large_discount_pct,bulk_audience_threshold,min_group_size,unproven_uplift_cap_pp,unproven_message_uplift_pp,wallet_credit_pct_of_aov,wallet_credit_max,wallet_credit_valid_days,unproven_wallet_uplift_pp,targeted_discount_pct,unproven_discount_uplift_pp,inquiry_offer_enabled,inquiry_offer_after_days,inquiry_offer_discount_pct,click_url');
REVOKE UPDATE (feedback_enabled, feedback_after_days) ON public.messaging_settings FROM authenticated;
ALTER TABLE public.messaging_settings DROP COLUMN IF EXISTS feedback_after_days, DROP COLUMN IF EXISTS feedback_enabled;
