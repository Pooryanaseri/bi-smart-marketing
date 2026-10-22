-- =============================================================================
-- 20261005000079_acquisition
-- What it costs to win a customer, per channel (CAC), against what that
-- customer is worth (CLV on the contribution margin, 0078).
-- - customers.acquisition_channel / _source / _campaign: first touch, set once
--   by an import (CSV columns, WooCommerce order attribution) or by the owner;
--   app.acquisition_channel_of maps a channel name (key or Persian) or utm
--   source / medium to the fixed list; an unknown name is 'other' + a warning.
-- - acquisition_spend: owner-entered spend per channel and period (a Jalali
--   month in the app; at most 31 days), audited.
-- - app.acquisition_by_channel / public.acquisition_report(as_of, days): new
--   customers (first valid completed purchase) per channel, spend prorated by
--   overlapping days plus referral rewards, CAC, mean CLV and contribution,
--   LTV/CAC and payback. kpi_summary's CAC is computed from the same.
-- - analytics_settings_audit now covers the 0078 cost columns (left out).
-- Down: refused while acquisition data exists (--allow-data-loss); previous
-- definitions; table, columns and functions dropped; previous audit trigger.
-- =============================================================================

-- +migrate Up
-- 1. the 0078 cost settings join the audited columns of analytics_settings (they were left out)
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope,ship_cost_per_order,payment_fee_pct,cod_fee_per_order,return_cost_per_order');

-- 2. where a customer came from: first touch, set once (an import never overwrites it; the owner may correct it)
ALTER TABLE public.customers
  ADD COLUMN acquisition_channel text CONSTRAINT customers_acquisition_channel_check CHECK (acquisition_channel IN ('instagram', 'telegram', 'paid_search', 'organic_search', 'marketplace', 'referral', 'direct', 'offline', 'other')),
  ADD COLUMN acquisition_source text CONSTRAINT customers_acquisition_source_check CHECK (length(acquisition_source) <= 100),
  ADD COLUMN acquisition_campaign text CONSTRAINT customers_acquisition_campaign_check CHECK (length(acquisition_campaign) <= 100);
COMMENT ON COLUMN public.customers.acquisition_channel IS 'channel of the first touch (fixed list); NULL = unknown (a referred customer counts as referral)';
COMMENT ON COLUMN public.customers.acquisition_source IS 'raw source as received (utm_source, referrer host, CSV text)';
COMMENT ON COLUMN public.customers.acquisition_campaign IS 'raw campaign as received (utm_campaign)';
GRANT SELECT (acquisition_channel, acquisition_source, acquisition_campaign),
      INSERT (acquisition_channel, acquisition_source, acquisition_campaign),
      UPDATE (acquisition_channel, acquisition_source, acquisition_campaign) ON public.customers TO app_definer;

-- a channel from what a shop or a CSV gives: an explicit channel (key or Persian name), else utm source / medium
CREATE FUNCTION app.acquisition_channel_of(p_channel text, p_source text, p_medium text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  WITH v AS (SELECT lower(btrim(p_channel)) AS c, lower(btrim(p_source)) AS s, lower(btrim(p_medium)) AS m)
  SELECT CASE
    WHEN v.c IN ('instagram', 'telegram', 'paid_search', 'organic_search', 'marketplace', 'referral', 'direct', 'offline', 'other') THEN v.c
    WHEN v.c IN ('اینستاگرام') THEN 'instagram'
    WHEN v.c IN ('تلگرام') THEN 'telegram'
    WHEN v.c IN ('تبلیغات گوگل', 'جستجوی پولی', 'گوگل ادز') THEN 'paid_search'
    WHEN v.c IN ('جستجو', 'جستجوی گوگل', 'گوگل') THEN 'organic_search'
    WHEN v.c IN ('بازارگاه', 'دیجی‌کالا', 'دیجیکالا', 'باسلام', 'ترب') THEN 'marketplace'
    WHEN v.c IN ('معرفی', 'معرفی دوستان') THEN 'referral'
    WHEN v.c IN ('مستقیم', 'سایت') THEN 'direct'
    WHEN v.c IN ('حضوری', 'تلفنی', 'فروشگاه') THEN 'offline'
    WHEN v.c IN ('سایر', 'دیگر') THEN 'other'
    WHEN v.s ~ '(^|\.)(instagram|ig)(\.|$)' OR v.s = 'ig' THEN 'instagram'
    WHEN v.s ~ '(telegram|^t\.me$|^tg$)' THEN 'telegram'
    WHEN v.s ~ '(google|bing|yahoo|duckduckgo|yandex)' AND v.m ~ '(cpc|ppc|paid|^ads?$)' THEN 'paid_search'
    WHEN v.s ~ '(google|bing|yahoo|duckduckgo|yandex)' OR v.m = 'organic' THEN 'organic_search'
    WHEN v.s ~ '(digikala|basalam|torob|emalls|snappshop)' THEN 'marketplace'
    WHEN v.m IN ('typein', 'direct', 'mobile_app') OR v.s IN ('direct', '(direct)') THEN 'direct'
    WHEN v.m IN ('admin', 'offline', 'phone', 'store') THEN 'offline'
    WHEN v.s = 'referral' THEN 'referral'
    WHEN coalesce(v.c, v.s, v.m) IS NULL OR coalesce(v.c, v.s, v.m) = '' THEN NULL
    ELSE 'other' END
  FROM v
$$;
REVOKE ALL ON FUNCTION app.acquisition_channel_of(text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acquisition_channel_of(text, text, text) TO authenticated, app_definer;

-- 3. acquisition spend: what the store paid a channel over a period (a Jalali month in the app), owner-entered
CREATE TABLE public.acquisition_spend (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  seller_id    uuid NOT NULL REFERENCES public.sellers (id),
  channel      text NOT NULL CONSTRAINT acquisition_spend_channel_check CHECK (channel IN ('instagram', 'telegram', 'paid_search', 'organic_search', 'marketplace', 'referral', 'direct', 'offline', 'other')),
  period_start date NOT NULL,
  period_end   date NOT NULL,
  amount       numeric(14, 0) NOT NULL CONSTRAINT acquisition_spend_amount_check CHECK (amount >= 0),
  note         text CONSTRAINT acquisition_spend_note_check CHECK (length(note) <= 200),
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT acquisition_spend_period_check CHECK (period_end >= period_start AND period_end - period_start <= 31),
  CONSTRAINT acquisition_spend_unique UNIQUE (seller_id, channel, period_start)
);
CREATE INDEX idx_acquisition_spend_seller_period ON public.acquisition_spend (seller_id, period_start, period_end);
CREATE INDEX idx_acquisition_spend_seller_created ON public.acquisition_spend (seller_id, created_at);
ALTER TABLE public.acquisition_spend ENABLE ROW LEVEL SECURITY;
CREATE POLICY acquisition_spend_tenant_select ON public.acquisition_spend FOR SELECT TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()));
CREATE POLICY acquisition_spend_owner_insert ON public.acquisition_spend FOR INSERT TO authenticated
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acquisition_spend_owner_update ON public.acquisition_spend FOR UPDATE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner')
  WITH CHECK (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acquisition_spend_owner_delete ON public.acquisition_spend FOR DELETE TO authenticated
  USING (seller_id = (SELECT app.current_seller_id()) AND (SELECT app.current_seller_role()) = 'owner');
CREATE POLICY acquisition_spend_definer_select ON public.acquisition_spend FOR SELECT TO app_definer
  USING (seller_id = (SELECT app.current_seller_id()));
REVOKE ALL ON public.acquisition_spend FROM anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.acquisition_spend TO authenticated;
GRANT SELECT ON public.acquisition_spend TO app_definer;
CREATE TRIGGER acquisition_spend_enforce_seller_id BEFORE INSERT OR UPDATE ON public.acquisition_spend
  FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER acquisition_spend_touch_updated_at BEFORE UPDATE ON public.acquisition_spend
  FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at();
CREATE TRIGGER acquisition_spend_audit AFTER INSERT OR DELETE OR UPDATE ON public.acquisition_spend
  FOR EACH ROW EXECUTE FUNCTION app.audit_row('acquisition_spend', 'seller_id', 'channel,period_start,period_end,amount,note');

-- 4. new customers per channel in [p_from, p_to) and what acquiring them cost: spend prorated by overlapping days, plus
--    referral rewards (referee reward, and the referrer's once paid) of referrals registered in the period
CREATE FUNCTION app.acquisition_by_channel(p_from date, p_to date)
RETURNS TABLE(channel text, new_customers integer, spend numeric, spend_entered numeric, referral_rewards numeric, customer_ids uuid[])
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH firsts AS (
    SELECT v.customer_id, min(v.purchased_at) AS first_at
    FROM public.v_valid_invoices v
    WHERE v.status = 'completed' AND v.customer_id IS NOT NULL AND v.purchased_at < app.day_start(p_to)
    GROUP BY v.customer_id
  ), news AS (
    SELECT coalesce(cu.acquisition_channel, CASE WHEN cu.referred_by_customer_id IS NOT NULL THEN 'referral' END, 'unknown') AS channel,
           f.customer_id
    FROM firsts f JOIN public.customers cu ON cu.id = f.customer_id
    WHERE f.first_at >= app.day_start(p_from)
  ), entered AS (
    SELECT s.channel,
           sum(s.amount * ((least(s.period_end, p_to - 1) - greatest(s.period_start, p_from) + 1)::numeric
                           / (s.period_end - s.period_start + 1))) AS amount
    FROM public.acquisition_spend s
    WHERE s.period_end >= p_from AND s.period_start < p_to
    GROUP BY s.channel
  ), rewards AS (
    SELECT 'referral'::text AS channel,
           coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS amount
    FROM public.referral_logs rl
    WHERE rl.status <> 'rejected' AND rl.created_at >= app.day_start(p_from) AND rl.created_at < app.day_start(p_to)
  ), chans AS (
    SELECT n.channel FROM news n UNION SELECT e.channel FROM entered e UNION SELECT r.channel FROM rewards r WHERE r.amount > 0
  )
  SELECT c.channel,
         (SELECT count(*) FROM news n WHERE n.channel = c.channel)::integer,
         round(coalesce(e.amount, 0) + coalesce(r.amount, 0), 0), round(coalesce(e.amount, 0), 0), round(coalesce(r.amount, 0), 0),
         coalesce((SELECT array_agg(n.customer_id ORDER BY n.customer_id) FROM news n WHERE n.channel = c.channel), '{}')
  FROM chans c
  LEFT JOIN entered e ON e.channel = c.channel
  LEFT JOIN rewards r ON r.channel = c.channel
$$;
REVOKE ALL ON FUNCTION app.acquisition_by_channel(date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.acquisition_by_channel(date, date) TO authenticated, app_definer;

-- 5. the report: per channel, the last p_days days before as_of. CAC = cost / new customers; their mean CLV (on the
--    contribution margin, 0078) and mean contribution to date; LTV/CAC and how much of the CAC they already paid back
CREATE FUNCTION public.acquisition_report(p_as_of date, p_days integer DEFAULT 90)
RETURNS TABLE(channel text, new_customers integer, spend numeric, spend_entered numeric, referral_rewards numeric, cac numeric,
              avg_clv numeric, avg_contribution numeric, ltv_cac numeric, payback numeric, evidence jsonb)
LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH a AS (SELECT * FROM app.acquisition_by_channel(p_as_of - greatest(1, least(p_days, 730)), p_as_of)),
  r AS MATERIALIZED (SELECT x.customer_id, x.clv, (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric AS contribution
                     FROM public.customer_rfm_fast(p_as_of) x),
  v AS (
    SELECT a.*, (SELECT round(avg(r.clv), 0) FROM r WHERE r.customer_id = ANY (a.customer_ids)) AS clv,
           (SELECT round(avg(r.contribution), 0) FROM r WHERE r.customer_id = ANY (a.customer_ids)) AS contrib
    FROM a
  )
  SELECT v.channel, v.new_customers, v.spend, v.spend_entered, v.referral_rewards,
         CASE WHEN v.new_customers > 0 AND v.spend > 0 THEN round(v.spend / v.new_customers, 0) END,
         v.clv, v.contrib,
         CASE WHEN v.new_customers > 0 AND v.spend > 0 THEN round(v.clv / (v.spend / v.new_customers), 2) END,
         CASE WHEN v.new_customers > 0 AND v.spend > 0 THEN round(v.contrib / (v.spend / v.new_customers), 2) END,
         jsonb_build_object('from', p_as_of - greatest(1, least(p_days, 730)), 'to', p_as_of - 1,
           'new_customer', 'first valid completed purchase in the period',
           'channel_rule', 'customers.acquisition_channel; a referred customer without one counts as referral; else unknown',
           'spend', 'entered spend prorated by days of overlap + referral rewards (referee, and referrer once rewarded) of referrals registered in the period',
           'cac', 'spend / new customers', 'ltv_cac', 'mean CLV (contribution margin) of the new customers / CAC',
           'payback', 'mean contribution to date of the new customers / CAC (1 = paid back)')
  FROM v
  ORDER BY v.spend DESC, v.new_customers DESC, v.channel
$$;
REVOKE ALL ON FUNCTION public.acquisition_report(date, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.acquisition_report(date, integer) TO authenticated, app_definer;

CREATE OR REPLACE FUNCTION app.import_customer_row(p_seller uuid, r jsonb, p_seen text[], OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_phone text;  v_email text;  v_birth date;  v_consent boolean;  v_sms boolean;  v_mail boolean;
  cur public.customers%ROWTYPE;
  v_exists boolean;
  v_chan text;  v_src text;  v_camp text;   -- 0079: acquisition
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := app.normalize_code(r ->> 'code');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_code', 'code', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'code', key); fatal := true; outcome := 'error'; RETURN;
  END IF;

  IF nullif(btrim(r ->> 'phone'), '') IS NOT NULL THEN
    v_phone := app.normalize_phone(r ->> 'phone');
    IF v_phone IS NULL THEN issues := issues || app.issue('warning', 'invalid_phone', 'phone', app.mask_value(r ->> 'phone')); END IF;
  END IF;
  IF nullif(btrim(r ->> 'email'), '') IS NOT NULL THEN
    v_email := lower(btrim(r ->> 'email'));
    IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
      issues := issues || app.issue('warning', 'invalid_email', 'email', app.mask_value(v_email)); v_email := NULL;
    END IF;
  END IF;
  IF nullif(btrim(r ->> 'birth_date'), '') IS NOT NULL THEN
    BEGIN
      v_birth := app.normalize_digits(btrim(r ->> 'birth_date'))::date;
      IF v_birth > current_date OR v_birth < date '1900-01-01' THEN RAISE EXCEPTION 'out of range'; END IF;
    EXCEPTION WHEN OTHERS THEN
      v_birth := NULL; issues := issues || app.issue('warning', 'invalid_birth_date', 'birth_date', NULL);
    END;
  END IF;
  v_consent := app.parse_bool(r ->> 'marketing_consent');
  -- per-channel columns are optional; a general "no" always wins
  v_sms  := CASE WHEN v_consent IS FALSE THEN false ELSE coalesce(app.parse_bool(r ->> 'consent_sms'), v_consent) END;
  v_mail := CASE WHEN v_consent IS FALSE THEN false ELSE coalesce(app.parse_bool(r ->> 'consent_email'), v_consent) END;
  v_src  := left(nullif(btrim(r ->> 'acquisition_source'), ''), 100);
  v_camp := left(nullif(btrim(r ->> 'acquisition_campaign'), ''), 100);
  v_chan := app.acquisition_channel_of(r ->> 'acquisition_channel', v_src, r ->> 'acquisition_medium');
  IF nullif(btrim(r ->> 'acquisition_channel'), '') IS NOT NULL AND v_chan = 'other'
     AND lower(btrim(r ->> 'acquisition_channel')) NOT IN ('other', 'سایر', 'دیگر') THEN
    issues := issues || app.issue('warning', 'unknown_acquisition_channel', 'acquisition_channel', left(r ->> 'acquisition_channel', 40));
  END IF;


  SELECT * INTO cur FROM public.customers WHERE seller_id = p_seller AND code = key FOR UPDATE;
  v_exists := FOUND;                                  -- PERFORM below resets FOUND
  IF v_exists AND cur.erased_at IS NOT NULL THEN
    issues := issues || app.issue('warning', 'erased_customer_skipped', 'code', NULL); outcome := 'skipped'; RETURN;
  END IF;

  PERFORM set_config('app.consent_source', 'import', true);
  IF NOT v_exists THEN
    INSERT INTO public.customers (seller_id, code, first_name, last_name, phone, email, birth_date, city, region, marketing_consent, consent_sms, consent_email,
                                  acquisition_channel, acquisition_source, acquisition_campaign)
    VALUES (p_seller, key, nullif(btrim(r ->> 'first_name'), ''), nullif(btrim(r ->> 'last_name'), ''), v_phone, v_email,
            v_birth, nullif(btrim(r ->> 'city'), ''), nullif(btrim(r ->> 'region'), ''), coalesce(v_sms, false) OR coalesce(v_mail, false),
            coalesce(v_sms, false), coalesce(v_mail, false), v_chan, v_src, v_camp);
    outcome := 'inserted';
  ELSE
    -- an import never grants consent; it may record an opt-out
    IF (v_sms IS TRUE AND NOT cur.consent_sms) OR (v_mail IS TRUE AND NOT cur.consent_email) THEN
      issues := issues || app.issue('warning', 'consent_not_granted_by_import', 'marketing_consent', NULL);
    END IF;
    UPDATE public.customers SET
      first_name = coalesce(nullif(btrim(r ->> 'first_name'), ''), first_name),
      last_name  = coalesce(nullif(btrim(r ->> 'last_name'), ''), last_name),
      phone      = coalesce(v_phone, phone),
      email      = coalesce(v_email, email),
      birth_date = coalesce(v_birth, birth_date),
      city       = coalesce(nullif(btrim(r ->> 'city'), ''), city),
      region     = coalesce(nullif(btrim(r ->> 'region'), ''), region),
      -- 0079: the first touch stays; an import only fills it in when unknown
      acquisition_channel  = coalesce(acquisition_channel, v_chan),
      acquisition_source   = CASE WHEN acquisition_channel IS NULL THEN coalesce(v_src, acquisition_source) ELSE acquisition_source END,
      acquisition_campaign = CASE WHEN acquisition_channel IS NULL THEN coalesce(v_camp, acquisition_campaign) ELSE acquisition_campaign END,
      consent_sms   = CASE WHEN v_sms IS FALSE THEN false ELSE consent_sms END,
      consent_email = CASE WHEN v_mail IS FALSE THEN false ELSE consent_email END
    WHERE seller_id = p_seller AND id = cur.id;
    outcome := 'updated';
  END IF;
  PERFORM set_config('app.consent_source', '', true);
END
$function$;
CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;  ac record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  WITH x AS MATERIALIZED (SELECT * FROM public.customer_rfm_fast(p_as_of))   -- 0077: read once (it was read twice)
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM x GROUP BY segment) z) AS seg
    INTO s
    FROM x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms * app.sms_parts(cp.message, ms.sms_footer_chars) WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  -- 0079: acquisition cost of the period (entered spend prorated + referral rewards) and its new customers
  SELECT coalesce(sum(x.spend), 0) AS spend, coalesce(sum(x.spend_entered), 0) AS entered, coalesce(sum(x.new_customers), 0) AS news
    INTO ac FROM app.acquisition_by_channel(p_as_of - p_days, p_as_of) x;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', CASE WHEN ac.spend > 0 AND ac.news > 0
                  THEN app.kpi(round(ac.spend / ac.news, 0), 'toman', 'acquisition spend (entered, prorated by days, + referral rewards) / customers with a first purchase in the period',
                               jsonb_build_object('spend', ac.spend, 'spend_entered', ac.entered, 'new_customers', ac.news))
                  ELSE app.kpi_na('acquisition spend / new customers', CASE WHEN ac.spend = 0 THEN 'no acquisition spend is recorded for the period' ELSE 'no new customers in the period' END) END,
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_active_rules(p_as_of) r)),   -- 0077: the stored rules while current
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase from their own purchase history / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers, 'seller_median_fallback', s.predicted_fallback)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;

-- +migrate Down

DO $$
BEGIN
  IF (EXISTS (SELECT 1 FROM public.acquisition_spend)
      OR EXISTS (SELECT 1 FROM public.customers WHERE coalesce(acquisition_channel, acquisition_source, acquisition_campaign) IS NOT NULL))
     AND coalesce(current_setting('migrate.allow_data_loss', true), '') <> 'on' THEN
    RAISE EXCEPTION 'refusing to roll back 0079: acquisition data exists (use --allow-data-loss)';
  END IF;
END $$;
CREATE OR REPLACE FUNCTION app.import_customer_row(p_seller uuid, r jsonb, p_seen text[], OUT key text, OUT outcome text, OUT issues jsonb, OUT fatal boolean)
 RETURNS record
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_phone text;  v_email text;  v_birth date;  v_consent boolean;  v_sms boolean;  v_mail boolean;
  cur public.customers%ROWTYPE;
  v_exists boolean;
BEGIN
  issues := '[]'::jsonb; fatal := false;
  key := app.normalize_code(r ->> 'code');
  IF key IS NULL THEN
    issues := issues || app.issue('error', 'missing_code', 'code', NULL); fatal := true; outcome := 'error'; RETURN;
  END IF;
  IF key = ANY (p_seen) THEN
    issues := issues || app.issue('error', 'duplicate_in_batch', 'code', key); fatal := true; outcome := 'error'; RETURN;
  END IF;

  IF nullif(btrim(r ->> 'phone'), '') IS NOT NULL THEN
    v_phone := app.normalize_phone(r ->> 'phone');
    IF v_phone IS NULL THEN issues := issues || app.issue('warning', 'invalid_phone', 'phone', app.mask_value(r ->> 'phone')); END IF;
  END IF;
  IF nullif(btrim(r ->> 'email'), '') IS NOT NULL THEN
    v_email := lower(btrim(r ->> 'email'));
    IF v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' THEN
      issues := issues || app.issue('warning', 'invalid_email', 'email', app.mask_value(v_email)); v_email := NULL;
    END IF;
  END IF;
  IF nullif(btrim(r ->> 'birth_date'), '') IS NOT NULL THEN
    BEGIN
      v_birth := app.normalize_digits(btrim(r ->> 'birth_date'))::date;
      IF v_birth > current_date OR v_birth < date '1900-01-01' THEN RAISE EXCEPTION 'out of range'; END IF;
    EXCEPTION WHEN OTHERS THEN
      v_birth := NULL; issues := issues || app.issue('warning', 'invalid_birth_date', 'birth_date', NULL);
    END;
  END IF;
  v_consent := app.parse_bool(r ->> 'marketing_consent');
  -- per-channel columns are optional; a general "no" always wins
  v_sms  := CASE WHEN v_consent IS FALSE THEN false ELSE coalesce(app.parse_bool(r ->> 'consent_sms'), v_consent) END;
  v_mail := CASE WHEN v_consent IS FALSE THEN false ELSE coalesce(app.parse_bool(r ->> 'consent_email'), v_consent) END;


  SELECT * INTO cur FROM public.customers WHERE seller_id = p_seller AND code = key FOR UPDATE;
  v_exists := FOUND;                                  -- PERFORM below resets FOUND
  IF v_exists AND cur.erased_at IS NOT NULL THEN
    issues := issues || app.issue('warning', 'erased_customer_skipped', 'code', NULL); outcome := 'skipped'; RETURN;
  END IF;

  PERFORM set_config('app.consent_source', 'import', true);
  IF NOT v_exists THEN
    INSERT INTO public.customers (seller_id, code, first_name, last_name, phone, email, birth_date, city, region, marketing_consent, consent_sms, consent_email)
    VALUES (p_seller, key, nullif(btrim(r ->> 'first_name'), ''), nullif(btrim(r ->> 'last_name'), ''), v_phone, v_email,
            v_birth, nullif(btrim(r ->> 'city'), ''), nullif(btrim(r ->> 'region'), ''), coalesce(v_sms, false) OR coalesce(v_mail, false),
            coalesce(v_sms, false), coalesce(v_mail, false));
    outcome := 'inserted';
  ELSE
    -- an import never grants consent; it may record an opt-out
    IF (v_sms IS TRUE AND NOT cur.consent_sms) OR (v_mail IS TRUE AND NOT cur.consent_email) THEN
      issues := issues || app.issue('warning', 'consent_not_granted_by_import', 'marketing_consent', NULL);
    END IF;
    UPDATE public.customers SET
      first_name = coalesce(nullif(btrim(r ->> 'first_name'), ''), first_name),
      last_name  = coalesce(nullif(btrim(r ->> 'last_name'), ''), last_name),
      phone      = coalesce(v_phone, phone),
      email      = coalesce(v_email, email),
      birth_date = coalesce(v_birth, birth_date),
      city       = coalesce(nullif(btrim(r ->> 'city'), ''), city),
      region     = coalesce(nullif(btrim(r ->> 'region'), ''), region),
      consent_sms   = CASE WHEN v_sms IS FALSE THEN false ELSE consent_sms END,
      consent_email = CASE WHEN v_mail IS FALSE THEN false ELSE consent_email END
    WHERE seller_id = p_seller AND id = cur.id;
    outcome := 'updated';
  END IF;
  PERFORM set_config('app.consent_source', '', true);
END
$function$;
CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  WITH x AS MATERIALIZED (SELECT * FROM public.customer_rfm_fast(p_as_of))   -- 0077: read once (it was read twice)
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM x GROUP BY segment) z) AS seg
    INTO s
    FROM x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms * app.sms_parts(cp.message, ms.sms_footer_chars) WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_active_rules(p_as_of) r)),   -- 0077: the stored rules while current
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase from their own purchase history / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers, 'seller_median_fallback', s.predicted_fallback)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;
DROP FUNCTION IF EXISTS public.acquisition_report(date, integer);
DROP FUNCTION IF EXISTS app.acquisition_by_channel(date, date);
DROP TABLE IF EXISTS public.acquisition_spend;
DROP FUNCTION IF EXISTS app.acquisition_channel_of(text, text, text);
REVOKE SELECT (acquisition_channel, acquisition_source, acquisition_campaign),
       INSERT (acquisition_channel, acquisition_source, acquisition_campaign),
       UPDATE (acquisition_channel, acquisition_source, acquisition_campaign) ON public.customers FROM app_definer;
ALTER TABLE public.customers DROP COLUMN IF EXISTS acquisition_campaign, DROP COLUMN IF EXISTS acquisition_source, DROP COLUMN IF EXISTS acquisition_channel;
DROP TRIGGER analytics_settings_audit ON public.analytics_settings;
CREATE TRIGGER analytics_settings_audit AFTER INSERT OR DELETE OR UPDATE ON public.analytics_settings FOR EACH ROW EXECUTE FUNCTION app.audit_row('analytics_settings', 'seller_id', 'velocity_window_days,dead_stock_days,restock_cover_days,low_velocity_percentile,rfm_window_days,r_recent_days,r_at_risk_days,r_churned_days,f_high,m_high_percentile,new_max_orders,churn_k,clv_lifetime_years,mb_window_days,mb_min_pair_count,mb_w_profit,mb_w_confidence,mb_w_stock,f_score_breaks,m_basis,m_scope');
