-- =============================================================================
-- 20261005000041_review_fixes_queue_referral_ssrf
-- Fixes from the independent DB and security review:
-- (1) claim_competitor_checks: two workers could claim the same checks (double
--     requests, rate limit bypassed, attempts counted twice). Advisory lock per
--     seller, FOR UPDATE SKIP LOCKED, status re-checked, attempts from RETURNING.
-- (2) process_referrals: a reward paid in points was marked reversed but the
--     points stayed; now the remaining lot is reversed like accrue_loyalty does.
--     The release reads v_valid_invoices (GR-08), and an order that no longer
--     qualifies lets go of invoices.referral_id.
-- (3) referral_programs: a points reward must be a whole number >= 1 (0.4 used
--     to round to 0 points and abort the whole run).
-- (4) connector_config_error: url_template host must be a public DNS name
--     (no IP literal, localhost or internal name) - SSRF, with the worker's own
--     DNS check (scripts/jobs/competitor-checks.mjs).
-- (5) loyalty upgrade message: no "valid for one year" claim; tier_valid_days
--     is configurable (GR-05).
-- (6) indexes for foreign keys that had none.
-- Down restores every previous definition exactly.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.referral_programs ADD CONSTRAINT referral_programs_points_whole
  CHECK (referrer_reward_type <> 'points' OR (referrer_reward = trunc(referrer_reward) AND referrer_reward >= 1));

CREATE INDEX idx_invoices_referral ON public.invoices (seller_id, referral_id) WHERE referral_id IS NOT NULL;
CREATE INDEX idx_referral_logs_first_order ON public.referral_logs (seller_id, first_order_id) WHERE first_order_id IS NOT NULL;
CREATE INDEX idx_bundle_offers_consequent ON public.bundle_offers (seller_id, consequent_product_id);
CREATE INDEX idx_ml_predictions_model ON public.ml_predictions (seller_id, model_id);
CREATE INDEX idx_loyalty_accounts_tier ON public.loyalty_accounts (seller_id, tier);

CREATE OR REPLACE FUNCTION app.connector_config_error(p_adapter text, p_config jsonb)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_key  text;
  v_auth jsonb := p_config -> 'auth';
  v_url  text := p_config ->> 'url_template';
BEGIN
  IF p_adapter = 'fixture' THEN
    RETURN CASE WHEN p_config = '{}'::jsonb THEN NULL ELSE 'the fixture adapter takes no config' END;
  END IF;
  IF p_adapter <> 'http_json' THEN RETURN 'adapter is fixture or http_json'; END IF;
  IF jsonb_typeof(p_config) <> 'object' THEN RETURN 'config must be an object'; END IF;
  FOR v_key IN SELECT jsonb_object_keys(p_config) LOOP
    IF v_key NOT IN ('url_template', 'auth', 'price_path', 'availability_path', 'in_stock_values', 'out_of_stock_values',
                     'currency', 'timeout_ms', 'max_response_kb', 'note') THEN
      RETURN format('unknown config key "%s" (secrets belong in the worker environment, referenced by auth.secret_env)', v_key);
    END IF;
  END LOOP;
  IF v_url IS NULL OR v_url !~ '^https://[a-z0-9.-]+(:[0-9]{2,5})?/[^\s@]*$' OR length(v_url) > 300 THEN
    RETURN 'url_template must be https://<host>/... without credentials';
  END IF;
  -- review I-1: no IP literals, localhost or internal names (the worker also checks every DNS answer)
  IF substring(v_url FROM '^https://([a-z0-9.-]+)') ~ '^[0-9.]+$'
     OR substring(v_url FROM '^https://([a-z0-9.-]+)') !~ '^([a-z0-9-]+\.)+[a-z]{2,}$'
     OR substring(v_url FROM '^https://([a-z0-9.-]+)') ~ '(^|\.)(localhost|local|internal|intranet|lan|home\.arpa|corp)$' THEN
    RETURN 'url_template host must be a public DNS name (no IP address, localhost or internal name)';
  END IF;
  IF position('{identifier}' IN v_url) = 0 AND position('{url}' IN v_url) = 0 THEN
    RETURN 'url_template needs {identifier} or {url}';
  END IF;
  IF coalesce(p_config ->> 'price_path', '') !~ '^[A-Za-z0-9_]+(\[[0-9]+\])?(\.[A-Za-z0-9_]+(\[[0-9]+\])?){0,9}$' THEN
    RETURN 'price_path is a dot path such as data.offers[0].price';
  END IF;
  IF p_config ? 'availability_path' AND (p_config ->> 'availability_path') !~ '^[A-Za-z0-9_]+(\[[0-9]+\])?(\.[A-Za-z0-9_]+(\[[0-9]+\])?){0,9}$' THEN
    RETURN 'availability_path is a dot path';
  END IF;
  FOR v_key IN SELECT unnest(ARRAY['in_stock_values', 'out_of_stock_values']) LOOP
    IF p_config ? v_key AND (jsonb_typeof(p_config -> v_key) <> 'array' OR jsonb_array_length(p_config -> v_key) > 20) THEN
      RETURN v_key || ' must be an array of at most 20 values';
    END IF;
  END LOOP;
  IF coalesce(p_config ->> 'currency', 'IRT') NOT IN ('IRT', 'IRR') THEN RETURN 'currency is IRT or IRR'; END IF;
  IF p_config ? 'timeout_ms' AND NOT ((p_config ->> 'timeout_ms') ~ '^[0-9]+$' AND (p_config ->> 'timeout_ms')::integer BETWEEN 1000 AND 15000) THEN
    RETURN 'timeout_ms is 1000..15000';
  END IF;
  IF p_config ? 'max_response_kb' AND NOT ((p_config ->> 'max_response_kb') ~ '^[0-9]+$' AND (p_config ->> 'max_response_kb')::integer BETWEEN 1 AND 1024) THEN
    RETURN 'max_response_kb is 1..1024';
  END IF;
  IF v_auth IS NULL OR jsonb_typeof(v_auth) <> 'object' OR coalesce(v_auth ->> 'type', '') NOT IN ('none', 'header', 'query', 'bearer') THEN
    RETURN 'auth.type is none, header, query or bearer';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_object_keys(v_auth) k WHERE k NOT IN ('type', 'name', 'secret_env')) THEN
    RETURN 'auth takes only type, name and secret_env (never the key itself)';
  END IF;
  IF v_auth ->> 'type' <> 'none' AND coalesce(v_auth ->> 'secret_env', '') !~ '^COMPETITOR_[A-Z0-9_]{2,60}$' THEN
    RETURN 'auth.secret_env names a worker environment variable COMPETITOR_*';
  END IF;
  IF v_auth ->> 'type' IN ('header', 'query') AND coalesce(v_auth ->> 'name', '') !~ '^[A-Za-z0-9_-]{1,64}$' THEN
    RETURN 'auth.name is the header or query parameter name';
  END IF;
  RETURN NULL;
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_competitor_checks(p_limit integer DEFAULT 10)
 RETURNS TABLE(check_id uuid, tracking_id uuid, source text, source_url text, competitor_product_identifier text, attempts integer, adapter text, config jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  -- review: two workers claimed the same checks (no lock, status not re-checked). Serialize the claim per
  -- seller (the rate-limit room is computed once at a time), skip locked rows and re-check the status.
  PERFORM pg_advisory_xact_lock(hashtext('competitor_claim:' || v_seller::text));
  RETURN QUERY
  WITH conn AS (
    SELECT cc.source, cc.adapter AS ad, cc.config AS cfg, cc.rate_limit_per_minute -
           (SELECT count(*) FROM public.competitor_checks k JOIN public.competitor_tracking tt ON tt.seller_id = k.seller_id AND tt.id = k.tracking_id
             WHERE k.seller_id = v_seller AND tt.source = cc.source AND k.started_at > now() - interval '1 minute')::integer AS room
    FROM public.competitor_connectors cc
    WHERE cc.seller_id = v_seller AND cc.enabled AND (cc.circuit_open_until IS NULL OR cc.circuit_open_until <= now())
  ), lockable AS (
    SELECT k.id FROM public.competitor_checks k
    WHERE k.seller_id = v_seller AND k.status = 'queued' AND k.next_attempt_at <= now()
    FOR UPDATE OF k SKIP LOCKED
  ), due AS (
    SELECT k.id, t.id AS tid, t.source AS src, t.source_url AS url, t.competitor_product_identifier AS ident, k.attempts AS att,
           row_number() OVER (PARTITION BY t.source ORDER BY k.next_attempt_at, k.created_at) AS rn, conn.room, conn.ad, conn.cfg
    FROM public.competitor_checks k
    JOIN public.competitor_tracking t ON t.seller_id = k.seller_id AND t.id = k.tracking_id AND t.status IN ('active', 'error')
    JOIN conn ON conn.source = t.source
    JOIN lockable lk ON lk.id = k.id
    WHERE k.seller_id = v_seller AND k.status = 'queued' AND k.next_attempt_at <= now()
  ), picked AS (
    SELECT * FROM due WHERE rn <= room ORDER BY rn LIMIT greatest(1, least(p_limit, 100))
  ), upd AS (
    UPDATE public.competitor_checks k SET status = 'running', started_at = now(), attempts = k.attempts + 1
      FROM picked WHERE k.id = picked.id AND k.status = 'queued' RETURNING k.id, k.attempts
  )
  SELECT picked.id, picked.tid, picked.src, picked.url, picked.ident, upd.attempts, picked.ad, picked.cfg FROM picked JOIN upd ON upd.id = picked.id;
END
$function$;

CREATE OR REPLACE FUNCTION public.process_referrals(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  pg       public.referral_programs%ROWTYPE;
  v_day    timestamptz := app.day_start(p_as_of);
  r        record;
  w        jsonb;
  v_q integer := 0;  v_rw integer := 0;  v_rv integer := 0;  v_ex integer := 0;  v_cap integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.referral_program(v_seller);

  -- qualified: the referee's first valid completed order (after registration) of at least the minimum amount
  FOR r IN
    SELECT rl.id, i.id AS inv FROM public.referral_logs rl
    CROSS JOIN LATERAL (
      SELECT i.id FROM public.v_valid_invoices i
       WHERE i.seller_id = v_seller AND i.customer_id = rl.referee_id AND i.status = 'completed'
         AND i.purchased_at >= rl.created_at AND i.purchased_at < v_day AND i.total_amount >= pg.min_order_amount
       ORDER BY i.purchased_at, i.id LIMIT 1) i
    WHERE rl.seller_id = v_seller AND rl.status = 'registered'
  LOOP
    UPDATE public.referral_logs SET status = 'qualified', first_order_id = r.inv WHERE id = r.id;
    UPDATE public.invoices SET referral_id = r.id WHERE seller_id = v_seller AND id = r.inv;
    v_q := v_q + 1;
  END LOOP;

  -- refund before release: back to waiting (the order no longer qualifies); the invoice lets go of the referral
  UPDATE public.invoices i SET referral_id = NULL
    FROM public.referral_logs rl
   WHERE rl.seller_id = v_seller AND rl.status = 'qualified' AND i.seller_id = v_seller AND i.id = rl.first_order_id
     AND i.referral_id = rl.id
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices v WHERE v.seller_id = v_seller AND v.id = rl.first_order_id AND v.status = 'completed');
  UPDATE public.referral_logs rl SET status = 'registered', first_order_id = NULL
   WHERE rl.seller_id = v_seller AND rl.status = 'qualified'
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = rl.first_order_id AND i.status = 'completed');

  -- release after the return window, within the yearly cap
  FOR r IN
    SELECT rl.id, rl.referrer_id FROM public.referral_logs rl
    JOIN public.v_valid_invoices i ON i.seller_id = rl.seller_id AND i.id = rl.first_order_id AND i.status = 'completed'
    WHERE rl.seller_id = v_seller AND rl.status = 'qualified' AND i.purchased_at < v_day - make_interval(days => pg.hold_days)
    ORDER BY i.purchased_at, rl.id
  LOOP
    IF (SELECT count(*) FROM public.referral_logs x WHERE x.seller_id = v_seller AND x.referrer_id = r.referrer_id
          AND x.status = 'rewarded' AND x.rewarded_at > now() - interval '365 days') >= pg.max_rewards_per_year THEN
      UPDATE public.referral_logs SET status = 'rejected', review_note = 'reward cap reached' WHERE id = r.id;
      v_cap := v_cap + 1;
      CONTINUE;
    END IF;
    IF pg.referrer_reward_type = 'wallet' THEN
      PERFORM app.wallet_credit_at(v_seller, r.referrer_id, pg.referrer_reward, 'پاداش معرفی دوست', 'referral', r.id,
                                   NULL, 'referral:referrer:' || r.id, now());
    ELSE
      PERFORM app.loyalty_program(v_seller);
      DECLARE a public.loyalty_accounts%ROWTYPE;  v_bal integer;
      BEGIN
        a := app.loyalty_account_for_update(v_seller, r.referrer_id);
        UPDATE public.loyalty_accounts SET points_balance = points_balance + pg.referrer_reward::integer,
               lifetime_points = lifetime_points + pg.referrer_reward::integer WHERE id = a.id RETURNING points_balance INTO v_bal;
        INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
          remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
        VALUES (v_seller, a.id, 'earn', 1, pg.referrer_reward::integer, v_bal, pg.referrer_reward::integer,
                now() + interval '365 days', 'system', r.id, now(), 'پاداش معرفی دوست', 'referral:referrer:' || r.id);
      END;
    END IF;
    UPDATE public.referral_logs SET status = 'rewarded', rewarded_at = now(), reward_for_referrer = pg.referrer_reward WHERE id = r.id;
    v_rw := v_rw + 1;
  END LOOP;

  -- refund after release: take back what is left of the referrer's credit
  FOR r IN
    SELECT rl.id, t.id AS tx, t.remaining_amount FROM public.referral_logs rl
    LEFT JOIN public.wallet_transactions t ON t.seller_id = rl.seller_id AND t.idempotency_key = 'referral:referrer:' || rl.id
    WHERE rl.seller_id = v_seller AND rl.status = 'rewarded'
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = rl.first_order_id AND i.status = 'completed')
  LOOP
    IF r.tx IS NOT NULL AND r.remaining_amount > 0 THEN
      UPDATE public.wallet_accounts SET balance = balance - r.remaining_amount
       WHERE id = (SELECT wallet_account_id FROM public.wallet_transactions WHERE id = r.tx);
      INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
        reason, source_entity_type, source_entity_id, reversal_of_transaction_id, idempotency_key)
      SELECT v_seller, t.wallet_account_id, 'reversal', -1, r.remaining_amount, a.balance, 'برگشت پاداش معرفی (مرجوعی خرید اول)',
             'referral', r.id, t.id, 'referral:reverse:' || r.id
        FROM public.wallet_transactions t JOIN public.wallet_accounts a ON a.id = t.wallet_account_id WHERE t.id = r.tx;
      INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount)
      SELECT v_seller, x.id, r.tx, r.remaining_amount FROM public.wallet_transactions x WHERE x.seller_id = v_seller AND x.idempotency_key = 'referral:reverse:' || r.id;
      UPDATE public.wallet_transactions SET remaining_amount = 0, consumed_at = now() WHERE id = r.tx;
    ELSIF r.tx IS NULL THEN
      -- a reward paid in points: take back what is left of its lot (review: the points used to stay)
      DECLARE lt record;  v_bal integer;
      BEGIN
        SELECT t.id, t.loyalty_account_id, t.remaining_points INTO lt FROM public.loyalty_transactions t
         WHERE t.seller_id = v_seller AND t.idempotency_key = 'referral:referrer:' || r.id AND t.transaction_type = 'earn' FOR UPDATE;
        IF FOUND AND lt.remaining_points > 0 THEN
          PERFORM 1 FROM public.loyalty_accounts WHERE id = lt.loyalty_account_id FOR UPDATE;
          UPDATE public.loyalty_accounts SET points_balance = points_balance - lt.remaining_points
           WHERE id = lt.loyalty_account_id RETURNING points_balance INTO v_bal;
          UPDATE public.loyalty_transactions SET remaining_points = 0 WHERE id = lt.id;
          INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
            source_entity_type, source_entity_id, reason, idempotency_key)
          VALUES (v_seller, lt.loyalty_account_id, 'reverse', -1, lt.remaining_points, v_bal, 'system', r.id,
                  'برگشت پاداش معرفی (مرجوعی خرید اول)', 'referral:reverse:' || r.id);
        END IF;
      END;
    END IF;
    UPDATE public.referral_logs SET status = 'reversed', review_note = 'first order refunded or cancelled' WHERE id = r.id;
    v_rv := v_rv + 1;
  END LOOP;

  UPDATE public.referral_logs SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('registered', 'review') AND expires_at <= v_day;
  GET DIAGNOSTICS v_ex = ROW_COUNT;

  RETURN jsonb_build_object('as_of', p_as_of, 'qualified', v_q, 'rewarded', v_rw, 'reversed', v_rv, 'expired', v_ex, 'capped', v_cap);
END
$function$;

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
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
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.connector_config_error(p_adapter text, p_config jsonb)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_key  text;
  v_auth jsonb := p_config -> 'auth';
  v_url  text := p_config ->> 'url_template';
BEGIN
  IF p_adapter = 'fixture' THEN
    RETURN CASE WHEN p_config = '{}'::jsonb THEN NULL ELSE 'the fixture adapter takes no config' END;
  END IF;
  IF p_adapter <> 'http_json' THEN RETURN 'adapter is fixture or http_json'; END IF;
  IF jsonb_typeof(p_config) <> 'object' THEN RETURN 'config must be an object'; END IF;
  FOR v_key IN SELECT jsonb_object_keys(p_config) LOOP
    IF v_key NOT IN ('url_template', 'auth', 'price_path', 'availability_path', 'in_stock_values', 'out_of_stock_values',
                     'currency', 'timeout_ms', 'max_response_kb', 'note') THEN
      RETURN format('unknown config key "%s" (secrets belong in the worker environment, referenced by auth.secret_env)', v_key);
    END IF;
  END LOOP;
  IF v_url IS NULL OR v_url !~ '^https://[a-z0-9.-]+(:[0-9]{2,5})?/[^\s@]*$' OR length(v_url) > 300 THEN
    RETURN 'url_template must be https://<host>/... without credentials';
  END IF;
  IF position('{identifier}' IN v_url) = 0 AND position('{url}' IN v_url) = 0 THEN
    RETURN 'url_template needs {identifier} or {url}';
  END IF;
  IF coalesce(p_config ->> 'price_path', '') !~ '^[A-Za-z0-9_]+(\[[0-9]+\])?(\.[A-Za-z0-9_]+(\[[0-9]+\])?){0,9}$' THEN
    RETURN 'price_path is a dot path such as data.offers[0].price';
  END IF;
  IF p_config ? 'availability_path' AND (p_config ->> 'availability_path') !~ '^[A-Za-z0-9_]+(\[[0-9]+\])?(\.[A-Za-z0-9_]+(\[[0-9]+\])?){0,9}$' THEN
    RETURN 'availability_path is a dot path';
  END IF;
  FOR v_key IN SELECT unnest(ARRAY['in_stock_values', 'out_of_stock_values']) LOOP
    IF p_config ? v_key AND (jsonb_typeof(p_config -> v_key) <> 'array' OR jsonb_array_length(p_config -> v_key) > 20) THEN
      RETURN v_key || ' must be an array of at most 20 values';
    END IF;
  END LOOP;
  IF coalesce(p_config ->> 'currency', 'IRT') NOT IN ('IRT', 'IRR') THEN RETURN 'currency is IRT or IRR'; END IF;
  IF p_config ? 'timeout_ms' AND NOT ((p_config ->> 'timeout_ms') ~ '^[0-9]+$' AND (p_config ->> 'timeout_ms')::integer BETWEEN 1000 AND 15000) THEN
    RETURN 'timeout_ms is 1000..15000';
  END IF;
  IF p_config ? 'max_response_kb' AND NOT ((p_config ->> 'max_response_kb') ~ '^[0-9]+$' AND (p_config ->> 'max_response_kb')::integer BETWEEN 1 AND 1024) THEN
    RETURN 'max_response_kb is 1..1024';
  END IF;
  IF v_auth IS NULL OR jsonb_typeof(v_auth) <> 'object' OR coalesce(v_auth ->> 'type', '') NOT IN ('none', 'header', 'query', 'bearer') THEN
    RETURN 'auth.type is none, header, query or bearer';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_object_keys(v_auth) k WHERE k NOT IN ('type', 'name', 'secret_env')) THEN
    RETURN 'auth takes only type, name and secret_env (never the key itself)';
  END IF;
  IF v_auth ->> 'type' <> 'none' AND coalesce(v_auth ->> 'secret_env', '') !~ '^COMPETITOR_[A-Z0-9_]{2,60}$' THEN
    RETURN 'auth.secret_env names a worker environment variable COMPETITOR_*';
  END IF;
  IF v_auth ->> 'type' IN ('header', 'query') AND coalesce(v_auth ->> 'name', '') !~ '^[A-Za-z0-9_-]{1,64}$' THEN
    RETURN 'auth.name is the header or query parameter name';
  END IF;
  RETURN NULL;
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_competitor_checks(p_limit integer DEFAULT 10)
 RETURNS TABLE(check_id uuid, tracking_id uuid, source text, source_url text, competitor_product_identifier text, attempts integer, adapter text, config jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
BEGIN
  RETURN QUERY
  WITH conn AS (
    SELECT cc.source, cc.adapter AS ad, cc.config AS cfg, cc.rate_limit_per_minute -
           (SELECT count(*) FROM public.competitor_checks k JOIN public.competitor_tracking tt ON tt.seller_id = k.seller_id AND tt.id = k.tracking_id
             WHERE k.seller_id = v_seller AND tt.source = cc.source AND k.started_at > now() - interval '1 minute')::integer AS room
    FROM public.competitor_connectors cc
    WHERE cc.seller_id = v_seller AND cc.enabled AND (cc.circuit_open_until IS NULL OR cc.circuit_open_until <= now())
  ), due AS (
    SELECT k.id, t.id AS tid, t.source AS src, t.source_url AS url, t.competitor_product_identifier AS ident, k.attempts AS att,
           row_number() OVER (PARTITION BY t.source ORDER BY k.next_attempt_at, k.created_at) AS rn, conn.room, conn.ad, conn.cfg
    FROM public.competitor_checks k
    JOIN public.competitor_tracking t ON t.seller_id = k.seller_id AND t.id = k.tracking_id AND t.status IN ('active', 'error')
    JOIN conn ON conn.source = t.source
    WHERE k.seller_id = v_seller AND k.status = 'queued' AND k.next_attempt_at <= now()
  ), picked AS (
    SELECT * FROM due WHERE rn <= room ORDER BY rn LIMIT greatest(1, least(p_limit, 100))
  ), upd AS (
    UPDATE public.competitor_checks k SET status = 'running', started_at = now(), attempts = k.attempts + 1
      FROM picked WHERE k.id = picked.id RETURNING k.id
  )
  SELECT picked.id, picked.tid, picked.src, picked.url, picked.ident, picked.att + 1, picked.ad, picked.cfg FROM picked JOIN upd ON upd.id = picked.id;
END
$function$;

CREATE OR REPLACE FUNCTION public.process_referrals(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  pg       public.referral_programs%ROWTYPE;
  v_day    timestamptz := app.day_start(p_as_of);
  r        record;
  w        jsonb;
  v_q integer := 0;  v_rw integer := 0;  v_rv integer := 0;  v_ex integer := 0;  v_cap integer := 0;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  pg := app.referral_program(v_seller);

  -- qualified: the referee's first valid completed order (after registration) of at least the minimum amount
  FOR r IN
    SELECT rl.id, i.id AS inv FROM public.referral_logs rl
    CROSS JOIN LATERAL (
      SELECT i.id FROM public.v_valid_invoices i
       WHERE i.seller_id = v_seller AND i.customer_id = rl.referee_id AND i.status = 'completed'
         AND i.purchased_at >= rl.created_at AND i.purchased_at < v_day AND i.total_amount >= pg.min_order_amount
       ORDER BY i.purchased_at, i.id LIMIT 1) i
    WHERE rl.seller_id = v_seller AND rl.status = 'registered'
  LOOP
    UPDATE public.referral_logs SET status = 'qualified', first_order_id = r.inv WHERE id = r.id;
    UPDATE public.invoices SET referral_id = r.id WHERE seller_id = v_seller AND id = r.inv;
    v_q := v_q + 1;
  END LOOP;

  -- refund before release: back to waiting (the order no longer qualifies)
  UPDATE public.referral_logs rl SET status = 'registered', first_order_id = NULL
   WHERE rl.seller_id = v_seller AND rl.status = 'qualified'
     AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = rl.first_order_id AND i.status = 'completed');

  -- release after the return window, within the yearly cap
  FOR r IN
    SELECT rl.id, rl.referrer_id FROM public.referral_logs rl
    JOIN public.invoices i ON i.seller_id = rl.seller_id AND i.id = rl.first_order_id
    WHERE rl.seller_id = v_seller AND rl.status = 'qualified' AND i.purchased_at < v_day - make_interval(days => pg.hold_days)
    ORDER BY i.purchased_at, rl.id
  LOOP
    IF (SELECT count(*) FROM public.referral_logs x WHERE x.seller_id = v_seller AND x.referrer_id = r.referrer_id
          AND x.status = 'rewarded' AND x.rewarded_at > now() - interval '365 days') >= pg.max_rewards_per_year THEN
      UPDATE public.referral_logs SET status = 'rejected', review_note = 'reward cap reached' WHERE id = r.id;
      v_cap := v_cap + 1;
      CONTINUE;
    END IF;
    IF pg.referrer_reward_type = 'wallet' THEN
      PERFORM app.wallet_credit_at(v_seller, r.referrer_id, pg.referrer_reward, 'پاداش معرفی دوست', 'referral', r.id,
                                   NULL, 'referral:referrer:' || r.id, now());
    ELSE
      PERFORM app.loyalty_program(v_seller);
      DECLARE a public.loyalty_accounts%ROWTYPE;  v_bal integer;
      BEGIN
        a := app.loyalty_account_for_update(v_seller, r.referrer_id);
        UPDATE public.loyalty_accounts SET points_balance = points_balance + pg.referrer_reward::integer,
               lifetime_points = lifetime_points + pg.referrer_reward::integer WHERE id = a.id RETURNING points_balance INTO v_bal;
        INSERT INTO public.loyalty_transactions (seller_id, loyalty_account_id, transaction_type, direction, points, balance_after,
          remaining_points, expires_at, source_entity_type, source_entity_id, earned_at, reason, idempotency_key)
        VALUES (v_seller, a.id, 'earn', 1, pg.referrer_reward::integer, v_bal, pg.referrer_reward::integer,
                now() + interval '365 days', 'system', r.id, now(), 'پاداش معرفی دوست', 'referral:referrer:' || r.id);
      END;
    END IF;
    UPDATE public.referral_logs SET status = 'rewarded', rewarded_at = now(), reward_for_referrer = pg.referrer_reward WHERE id = r.id;
    v_rw := v_rw + 1;
  END LOOP;

  -- refund after release: take back what is left of the referrer's credit
  FOR r IN
    SELECT rl.id, t.id AS tx, t.remaining_amount FROM public.referral_logs rl
    LEFT JOIN public.wallet_transactions t ON t.seller_id = rl.seller_id AND t.idempotency_key = 'referral:referrer:' || rl.id
    WHERE rl.seller_id = v_seller AND rl.status = 'rewarded'
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.id = rl.first_order_id AND i.status = 'completed')
  LOOP
    IF r.tx IS NOT NULL AND r.remaining_amount > 0 THEN
      UPDATE public.wallet_accounts SET balance = balance - r.remaining_amount
       WHERE id = (SELECT wallet_account_id FROM public.wallet_transactions WHERE id = r.tx);
      INSERT INTO public.wallet_transactions (seller_id, wallet_account_id, transaction_type, direction, amount, balance_after,
        reason, source_entity_type, source_entity_id, reversal_of_transaction_id, idempotency_key)
      SELECT v_seller, t.wallet_account_id, 'reversal', -1, r.remaining_amount, a.balance, 'برگشت پاداش معرفی (مرجوعی خرید اول)',
             'referral', r.id, t.id, 'referral:reverse:' || r.id
        FROM public.wallet_transactions t JOIN public.wallet_accounts a ON a.id = t.wallet_account_id WHERE t.id = r.tx;
      INSERT INTO public.wallet_allocations (seller_id, transaction_id, credit_transaction_id, amount)
      SELECT v_seller, x.id, r.tx, r.remaining_amount FROM public.wallet_transactions x WHERE x.seller_id = v_seller AND x.idempotency_key = 'referral:reverse:' || r.id;
      UPDATE public.wallet_transactions SET remaining_amount = 0, consumed_at = now() WHERE id = r.tx;
    END IF;
    UPDATE public.referral_logs SET status = 'reversed', review_note = 'first order refunded or cancelled' WHERE id = r.id;
    v_rv := v_rv + 1;
  END LOOP;

  UPDATE public.referral_logs SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('registered', 'review') AND expires_at <= v_day;
  GET DIAGNOSTICS v_ex = ROW_COUNT;

  RETURN jsonb_build_object('as_of', p_as_of, 'qualified', v_q, 'rewarded', v_rw, 'reversed', v_rv, 'expired', v_ex, 'capped', v_cap);
END
$function$;

CREATE OR REPLACE FUNCTION app.suggestion_message(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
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
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده تا یک سال برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید هدیه کیف پول می‌گیرد و پس از خرید او شما هم پاداش می‌گیرید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

DROP INDEX IF EXISTS public.idx_loyalty_accounts_tier;
DROP INDEX IF EXISTS public.idx_ml_predictions_model;
DROP INDEX IF EXISTS public.idx_bundle_offers_consequent;
DROP INDEX IF EXISTS public.idx_referral_logs_first_order;
DROP INDEX IF EXISTS public.idx_invoices_referral;
ALTER TABLE public.referral_programs DROP CONSTRAINT IF EXISTS referral_programs_points_whole;
