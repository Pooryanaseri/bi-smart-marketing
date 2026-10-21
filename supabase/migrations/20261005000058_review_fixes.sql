-- =============================================================================
-- 20261005000058_review_fixes
-- Fixes from the independent reviews (database, security, statistics) of 0042-0057.
-- Delivery:
--  - send-time optimization never schedules a message on a later local day: the
--    daily cap counts by the local day of queued_at, so a next-day send escaped it.
--  - message fatigue judges a message only after its 7-day answer window (a message
--    sent an hour ago no longer rests the customer for 30 days); purchases < p_at.
--  - note_sms_footer: the outbox records the real opt-out link length, so profit
--    gates can never price fewer SMS parts than are sent (0057 had a manual value).
-- Statistics (safer decisions on small or mixed samples):
--  - campaign power plans with the lower 95% bound of a measured uplift.
--  - occasion lead: Welch t quantile, Bonferroni over 3 lead weeks, and only with
--    sales before the window (a new seller's empty baseline looked "significant").
--  - category discount response: t quantile (n-2 df), only complete weeks with a
--    discount share.
--  - global holdout: no verdict below 200 customers and 10 buyers per side.
--  - personal recommendations: "validated" needs a McNemar win over best sellers,
--    not a tie; the evaluation read is bounded by as_of.
--  - budget: greedy that skips what does not fit and continues; free first; only
--    suggestions with positive expected profit.
--  - suggestion message cost uses the longest active product name.
-- Shop orders:
--  - nothing is claimed from a connection that is off; turning it off skips what is
--    queued (and drops its personal data); rotate keeps the on/off state;
--  - receive_shop_event refuses a rotated key version at once;
--  - events stuck in processing after a crash on the last attempt are failed and
--    their payload removed; claimed_at NULL counts from received_at.
-- Reversible: Down restores the previous definitions exactly.
-- =============================================================================

-- +migrate Up

-- Two-sided t critical value from the normal quantile z (Cornish-Fisher, 3 terms; within 1% for df >= 3).
CREATE FUNCTION app.t_crit(p_z numeric, p_df numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = '' AS $$
  SELECT CASE WHEN p_df IS NULL OR p_df <= 0 THEN p_z
              ELSE p_z + (p_z ^ 3 + p_z) / (4 * p_df) + (5 * p_z ^ 5 + 16 * p_z ^ 3 + 3 * p_z) / (96 * p_df ^ 2)
                   + (3 * p_z ^ 7 + 19 * p_z ^ 5 + 17 * p_z ^ 3 - 15 * p_z) / (384 * p_df ^ 3) END
$$;
REVOKE ALL ON FUNCTION app.t_crit(numeric, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.t_crit(numeric, numeric) TO authenticated, app_worker, app_definer;

-- The outbox knows the real opt-out link (APP_BASE_URL): it only ever raises the setting.
CREATE FUNCTION public.note_sms_footer(p_chars integer)
RETURNS integer LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  UPDATE public.messaging_settings SET sms_footer_chars = greatest(sms_footer_chars, least(greatest(p_chars, 78), 300))
   WHERE seller_id = (SELECT app.require_seller())
  RETURNING sms_footer_chars
$$;

CREATE OR REPLACE FUNCTION app.preferred_send_at(p_seller uuid, p_customer uuid, p_now timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT m.timezone AS tz, m.quiet_hours_start AS qs, m.quiet_hours_end AS qe FROM public.messaging_settings m WHERE m.seller_id = p_seller
  ), h AS (
    SELECT extract(hour FROM i.purchased_at AT TIME ZONE s.tz)::integer AS hr, count(*) AS n
    FROM public.v_valid_invoices i CROSS JOIN s
    WHERE i.seller_id = p_seller AND i.customer_id = p_customer AND i.status = 'completed'
      AND i.purchased_at < p_now AND i.purchased_at >= p_now - interval '365 days'
    GROUP BY 1
  ), best AS (
    SELECT hr FROM h WHERE (SELECT sum(n) FROM h) >= 3 ORDER BY n DESC, hr LIMIT 1
  ), cand AS (
    SELECT s.*, best.hr, (p_now AT TIME ZONE s.tz) AS loc FROM s CROSS JOIN best
  ), at AS (
    SELECT cand.*, CASE WHEN date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer) >= loc
                        THEN date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer)
                        ELSE NULL::timestamp END AS t   -- the hour has passed today: send now, never on a later day (daily cap, 0058)
    FROM cand
  )
  SELECT CASE
           WHEN (CASE WHEN qs > qe THEN t::time >= qs OR t::time < qe ELSE t::time >= qs AND t::time < qe END) THEN NULL
           WHEN t <= loc THEN NULL
           ELSE t AT TIME ZONE tz END
  FROM at
$function$;

CREATE OR REPLACE FUNCTION app.message_fatigue(p_seller uuid, p_customer uuid, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT coalesce(m.fatigue_max_unanswered, 3) AS mx, coalesce(m.fatigue_cooldown_days, 30) AS cd
    FROM (SELECT 1) one LEFT JOIN public.messaging_settings m ON m.seller_id = p_seller
  ), msg AS (
    SELECT l.sent_at AS t,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i
                    WHERE i.seller_id = p_seller AND i.customer_id = p_customer AND i.status = 'completed'
                      AND i.purchased_at >= l.sent_at AND i.purchased_at < least(l.sent_at + interval '7 days', p_at)) AS answered
    FROM public.campaign_logs l
    WHERE l.seller_id = p_seller AND l.customer_id = p_customer AND l.sent_at IS NOT NULL
      AND l.sent_at < p_at AND l.sent_at >= p_at - interval '180 days'
      -- judged only after its 7-day answer window (0058); a purchase still counts as an answer below
      AND (l.sent_at <= p_at - interval '7 days' OR EXISTS (SELECT 1 FROM public.v_valid_invoices i2
             WHERE i2.seller_id = p_seller AND i2.customer_id = p_customer AND i2.status = 'completed'
               AND i2.purchased_at >= l.sent_at AND i2.purchased_at < p_at))
  ), run AS (
    SELECT t, answered, sum(answered::integer) OVER (ORDER BY t DESC) AS answered_since FROM msg
  ), agg AS (
    SELECT count(*) FILTER (WHERE answered_since = 0) AS streak, max(t) AS last_message FROM run
  )
  SELECT jsonb_build_object(
    'unanswered_in_a_row', agg.streak, 'last_message_at', agg.last_message, 'max_unanswered', s.mx,
    'resting_until', CASE WHEN s.mx > 0 AND agg.streak >= s.mx THEN agg.last_message + make_interval(days => s.cd) END,
    'fatigued', s.mx > 0 AND agg.streak >= s.mx AND agg.last_message + make_interval(days => s.cd) > p_at,
    'rule', 'N sent messages in a row with no valid completed purchase within 7 days of any -> no marketing for the cooldown after the last')
  FROM agg CROSS JOIN s
$function$;

CREATE OR REPLACE FUNCTION app.campaign_power(p_seller uuid, p_campaign_id uuid, p_as_of date, p_window integer, p_control_pct numeric, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH aud AS (
    SELECT a.group_name, op.p0
    FROM public.campaign_assignments a
    JOIN public.customer_rfm(p_as_of) r ON r.seller_id = a.seller_id AND r.customer_id = a.customer_id
    CROSS JOIN LATERAL app.organic_p0(p_seller, a.customer_id, p_as_of, p_window, r.ipi_days) op
    WHERE a.seller_id = p_seller AND a.campaign_id = p_campaign_id AND a.group_name IN ('treatment', 'control')
  ), g AS (
    SELECT count(*) FILTER (WHERE group_name = 'treatment')::numeric AS nt,
           count(*) FILTER (WHERE group_name = 'control')::numeric AS nc,
           coalesce(avg(p0), 0) AS p0
    FROM aud
  ), eff AS (
    SELECT CASE
             WHEN p_evidence ->> 'source' = 'measured' THEN
               greatest(0, (p_evidence ->> 'measured_uplift_pp')::numeric - 196 * sqrt(
                 coalesce((p_evidence -> 'treatment' ->> 'conversion_rate')::numeric * (1 - (p_evidence -> 'treatment' ->> 'conversion_rate')::numeric)
                          / nullif((p_evidence -> 'treatment' ->> 'customers')::numeric, 0), 0)
               + coalesce((p_evidence -> 'control' ->> 'conversion_rate')::numeric * (1 - (p_evidence -> 'control' ->> 'conversion_rate')::numeric)
                          / nullif((p_evidence -> 'control' ->> 'customers')::numeric, 0), 0)))
               * least(1, p_window / nullif((p_evidence ->> 'measured_window_days')::numeric, 0))
             ELSE greatest(0, coalesce((p_evidence ->> 'used_uplift_pp')::numeric, 0))
           END / 100 AS d,
           CASE WHEN p_evidence ->> 'source' = 'measured' THEN 'measured_lower_95' ELSE 'assumed' END AS d_source
  ), calc AS (
    SELECT g.*, eff.d, eff.d_source, 2.801585::numeric AS z,
           greatest(least(g.p0, 0.995), 0.005) AS pc,
           greatest(least(g.p0 + eff.d / 2, 0.995), 0.005) AS pbar,
           greatest(least(p_control_pct / 100, 0.95), 0.05) AS cs
    FROM g CROSS JOIN eff
  )
  SELECT jsonb_build_object(
    'treatment', nt::integer, 'control', nc::integer,
    'organic_rate', round(p0, 4),
    'window_days', p_window,
    'mde_pp', CASE WHEN nt > 0 AND nc > 0 THEN round(100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)), 2) END,
    'planning_uplift_pp', round(100 * d, 2),
    'planning_uplift_source', d_source,
    'needed_audience', CASE WHEN d > 0 THEN ceil(z * z * pbar * (1 - pbar) * (1 / (1 - cs) + 1 / cs) / (d * d))::integer END,
    'verdict', CASE WHEN nt = 0 OR nc = 0 THEN 'no_experiment'
                    WHEN d <= 0 THEN 'no_expected_effect'
                    WHEN 100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)) <= 100 * d THEN 'adequate'
                    ELSE 'underpowered' END,
    'rule', 'MDE = 2.8016 * sqrt(p0(1-p0)(1/n_t+1/n_c)) (two-sided 95%, power 80%); needed N for the planning uplift d at this control share')
  FROM calc
$function$;

CREATE OR REPLACE FUNCTION public.occasion_lead_effect(p_last_date date, p_last_end date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH days AS (
    SELECT d::date AS day FROM generate_series(p_last_date - 49, coalesce(p_last_end, p_last_date), interval '1 day') d
  ), sales AS (
    SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(i.total_amount) AS r
    FROM public.v_valid_invoices i
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_last_date - 49) AND i.purchased_at < app.day_start(coalesce(p_last_end, p_last_date) + 1)
    GROUP BY 1
  ), rev AS (
    SELECT days.day, coalesce(sales.r, 0)::numeric AS r FROM days LEFT JOIN sales ON sales.day = days.day
  ), w AS (
    SELECT CASE WHEN day < p_last_date - 21 THEN 'baseline'
                WHEN day < p_last_date - 14 THEN 'week_3'
                WHEN day < p_last_date - 7 THEN 'week_2'
                WHEN day < p_last_date THEN 'week_1'
                ELSE 'event' END AS win, r
    FROM rev
  ), st AS (
    SELECT win, count(*) AS n, avg(r) AS m, coalesce(var_samp(r), 0) AS v FROM w GROUP BY win
  ), cmp AS (
    SELECT s.win, s.n, s.m, b.m AS bm, s.m - b.m AS d, sqrt(s.v / s.n + b.v / b.n) AS se,
           -- Welch-Satterthwaite df; two-sided 95%, Bonferroni over the three lead weeks (z 2.394) or 1.96 for the event itself
           app.t_crit(CASE WHEN s.win LIKE 'week_%' THEN 2.393980 ELSE 1.959964 END,
                      CASE WHEN s.v / s.n + b.v / b.n > 0
                           THEN (s.v / s.n + b.v / b.n) ^ 2 / ((s.v / s.n) ^ 2 / greatest(s.n - 1, 1) + (b.v / b.n) ^ 2 / greatest(b.n - 1, 1)) END) AS t
    FROM st s CROSS JOIN st b WHERE b.win = 'baseline' AND s.win <> 'baseline'
  ), hist AS (
    -- a seller who only started selling inside the window has an empty baseline, not a quiet one
    SELECT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
                    AND i.purchased_at < app.day_start(p_last_date - 49)) AS ok
  ), lead AS (
    SELECT win FROM cmp, hist WHERE hist.ok AND win LIKE 'week_%' AND d - t * se > 0 ORDER BY win DESC LIMIT 1
  )
  SELECT jsonb_build_object(
    'last_occasion', p_last_date,
    'baseline_daily_revenue', round((SELECT m FROM st WHERE win = 'baseline'), 0),
    'windows', (SELECT jsonb_object_agg(win, jsonb_build_object('daily_revenue', round(m, 0), 'change_pct', CASE WHEN bm > 0 THEN round(100 * d / bm, 1) END,
                                        'significant', (SELECT ok FROM hist) AND d - t * se > 0)) FROM cmp),
    'history_before_window', (SELECT ok FROM hist),
    'suggested_start_days_before', CASE (SELECT win FROM lead) WHEN 'week_3' THEN 21 WHEN 'week_2' THEN 14 WHEN 'week_1' THEN 7 END,
    'had_sales', (SELECT sum(r) FROM rev) > 0,
    'rule', 'earliest week before last year''s occasion whose daily revenue was above the 4-week baseline (Welch t, 95%, Bonferroni over 3 weeks); needs sales before the window')
$function$;

CREATE OR REPLACE FUNCTION public.category_discount_response(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(category_id uuid, category_name text, weeks integer, discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, units_change_per_10pp numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH lines AS (
    SELECT p.category_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed' AND p.category_id IS NOT NULL
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT * FROM (
      SELECT category_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
      FROM lines GROUP BY 1, 2) w0
    -- only complete weeks inside the window, and only weeks with a discount share (0058)
    WHERE x IS NOT NULL AND wk::date - 2 >= p_as_of - p_days AND wk::date + 5 <= p_as_of
  ), st AS (
    SELECT category_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - cmx) ^ 2) AS sxx
    FROM (SELECT wk.*, avg(x) OVER (PARTITION BY category_id) AS cmx FROM wk) wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (category_id) GROUP BY st.category_id, st.n, st.nd, st.mx, st.my, st.sxx
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (category_id) GROUP BY f.category_id, f.n, f.nd, f.mx, f.my, f.sxx, f.b
  )
  SELECT se.category_id, c.name, se.n, se.nd, round(se.mx::numeric, 2),
         round(se.b::numeric, 5), round((se.b - app.t_crit(1.959964, se.n - 2) * se.sb)::numeric, 5), round((se.b + app.t_crit(1.959964, se.n - 2) * se.sb)::numeric, 5),
         round((exp(10 * se.b) - 1)::numeric, 4),
         CASE WHEN se.n < 12 OR se.nd < 4 OR se.sb IS NULL THEN 'unknown'
              WHEN se.b - app.t_crit(1.959964, se.n - 2) * se.sb > 0 THEN 'responsive'
              WHEN se.b + app.t_crit(1.959964, se.n - 2) * se.sb <= 0.005 THEN 'unresponsive'
              ELSE 'unknown' END,
         jsonb_build_object('model', 'OLS ln(1 + weekly units) = a + b · weekly discount %', 'weeks', se.n, 'weeks_with_discount', se.nd,
                            'observational', 'discounts were not randomised: used only to withhold a discount, never to raise one',
                            'rule', 'unresponsive = upper 95% of b <= 0.005; responsive = lower 95% > 0; needs 12 weeks, 4 with discount')
  FROM se JOIN public.product_categories c ON c.id = se.category_id
  ORDER BY c.name
$function$;

CREATE OR REPLACE FUNCTION public.global_holdout_effect(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_from   timestamptz;
  v_to     timestamptz := app.day_start(p_as_of);
  g        record;
  v_cost   numeric;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'days must be 1..365' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR coalesce(s.global_holdout_pct, 0) = 0 OR s.global_holdout_since IS NULL THEN
    RETURN jsonb_build_object('status', 'off', 'holdout_pct', coalesce(s.global_holdout_pct, 0));
  END IF;
  v_from := greatest(s.global_holdout_since, app.day_start(p_as_of - p_days));
  IF v_to - v_from < interval '7 days' THEN
    RETURN jsonb_build_object('status', 'too_early', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
                              'days_observed', greatest(0, round(extract(epoch FROM v_to - v_from) / 86400, 1)), 'min_days', 7);
  END IF;
  WITH per AS (
    SELECT app.in_global_holdout(v_seller, cu.id) AS hold,
           (count(i.id) > 0)::integer AS conv, coalesce(sum(i.net_profit), 0) AS profit
    FROM public.customers cu
    LEFT JOIN public.v_valid_invoices i ON i.seller_id = cu.seller_id AND i.customer_id = cu.id AND i.status = 'completed'
         AND i.purchased_at >= v_from AND i.purchased_at < v_to
    WHERE cu.seller_id = v_seller AND cu.created_at < v_from
    GROUP BY cu.id
  )
  SELECT count(*) FILTER (WHERE hold)::numeric AS nh, count(*) FILTER (WHERE NOT hold)::numeric AS nm,
         avg(conv) FILTER (WHERE hold) AS ch, avg(conv) FILTER (WHERE NOT hold) AS cm,
         avg(profit) FILTER (WHERE hold) AS ph, avg(profit) FILTER (WHERE NOT hold) AS pm,
         coalesce(var_samp(profit) FILTER (WHERE hold), 0) AS vh, coalesce(var_samp(profit) FILTER (WHERE NOT hold), 0) AS vm
    INTO g FROM per;
  SELECT coalesce(sum(CASE k.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(k.message, s.sms_footer_chars) WHEN 'email' THEN s.cost_per_message_email
                                     ELSE s.cost_per_message_push END), 0)
    INTO v_cost
  FROM public.campaign_logs l JOIN public.campaigns k ON k.seller_id = l.seller_id AND k.id = l.campaign_id
  WHERE l.seller_id = v_seller AND l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= v_from AND l.queued_at < v_to;
  -- a verdict needs at least 200 customers and 10 buyers on each side (0058); two customers gave "profitable"
  IF g.nh < 200 OR g.nm < 200 OR coalesce(g.ch * g.nh, 0) < 10 OR coalesce(g.cm * g.nm, 0) < 10 THEN
    RETURN jsonb_build_object('status', 'insufficient', 'holdout_pct', s.global_holdout_pct, 'holdout', g.nh, 'marketed', g.nm,
                              'needs', 'at least 200 customers and 10 buyers in the holdout and in the marketed group');
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'status', 'measured', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
      'from', v_from, 'to', v_to, 'holdout', g.nh, 'marketed', g.nm,
      'conv_holdout', round(g.ch, 4), 'conv_marketed', round(g.cm, 4),
      'uplift_pp', round(100 * d.dc, 2), 'uplift_pp_lo', round(100 * (d.dc - 1.96 * d.sc), 2), 'uplift_pp_hi', round(100 * (d.dc + 1.96 * d.sc), 2),
      'profit_holdout', round(g.ph, 0), 'profit_marketed', round(g.pm, 0),
      'message_cost_per_marketed', round(v_cost / g.nm, 0),
      'net_per_marketed', round(d.dp - v_cost / g.nm, 0),
      'net_lo', round(d.dp - v_cost / g.nm - 1.96 * d.sp, 0), 'net_hi', round(d.dp - v_cost / g.nm + 1.96 * d.sp, 0),
      'total_incremental_net', round((d.dp - v_cost / g.nm) * g.nm, 0),
      'verdict', CASE WHEN d.dp - v_cost / g.nm - 1.96 * d.sp > 0 THEN 'profitable'
                      WHEN d.dp - v_cost / g.nm + 1.96 * d.sp < 0 THEN 'unprofitable' ELSE 'uncertain' END,
      'method', 'intent to treat: every customer by stable random membership; marketed − holdout, 95% CI; message cost of the period per marketed customer')
    FROM (SELECT g.cm - g.ch AS dc, sqrt(g.cm * (1 - g.cm) / g.nm + g.ch * (1 - g.ch) / g.nh) AS sc,
                 g.pm - g.ph AS dp, sqrt(g.vm / g.nm + g.vh / g.nh) AS sp) d);
END
$function$;

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;  v_left numeric;  bc record;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    -- best profit per toman first (free ones first); one that does not fit is skipped and the next ones still
    -- get their chance (a cumulative cut stopped at the first expensive one); never one without positive profit (0058)
    v_allowed := ARRAY[]::uuid[];  v_left := (v_budget ->> 'remaining')::numeric;
    FOR bc IN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    )
      SELECT cand.id, cand.np, greatest(cand.cost, 0) AS cost FROM cand
      ORDER BY (cand.cost <= 0) DESC, cand.np / nullif(cand.cost, 0) DESC NULLS LAST, cand.id
    LOOP
      IF coalesce(bc.np, 0) > 0 AND bc.cost <= v_left THEN
        v_allowed := v_allowed || bc.id;  v_left := v_left - bc.cost;
      ELSE
        v_over := v_over + 1;
      END IF;
    END LOOP;
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;

CREATE OR REPLACE FUNCTION public.refresh_product_similarity(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of - 60);
  v_end    timestamptz := app.day_start(p_as_of);
  v_pairs  integer;
  v_m      jsonb;
BEGIN
  DELETE FROM public.product_similarity WHERE seller_id = v_seller;
  INSERT INTO public.product_similarity (seller_id, product_a, product_b, co_customers, customers_a, customers_b, similarity, as_of)
  SELECT v_seller, s.product_a, s.product_b, s.co_customers, s.customers_a, s.customers_b, s.similarity, p_as_of
  FROM app.product_similarity_at(v_seller, v_end) s;
  GET DIAGNOSTICS v_pairs = ROW_COUNT;

  -- offline test: learn before the cutoff, check the new products bought in the 60 days after it
  WITH past AS (SELECT * FROM app.customer_products(v_seller, v_cut)),
  sim AS (SELECT * FROM app.product_similarity_at(v_seller, v_cut)),
  fut AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= v_cut AND i.purchased_at < v_end
  ),
  newbuy AS (   -- returning customers and the products new to them
    SELECT f.customer_id, f.product_id FROM fut f
    WHERE EXISTS (SELECT 1 FROM past p WHERE p.customer_id = f.customer_id)
      AND NOT EXISTS (SELECT 1 FROM past p WHERE p.customer_id = f.customer_id AND p.product_id = f.product_id)
  ),
  testc AS (SELECT DISTINCT customer_id FROM newbuy),
  pers AS (
    SELECT customer_id, product_id FROM (
      SELECT t.customer_id, s.product_b AS product_id, sum(s.similarity) AS score,
             row_number() OVER (PARTITION BY t.customer_id ORDER BY sum(s.similarity) DESC, s.product_b) AS rk
      FROM testc t JOIN past p ON p.customer_id = t.customer_id JOIN sim s ON s.product_a = p.product_id
      WHERE NOT EXISTS (SELECT 1 FROM past q WHERE q.customer_id = t.customer_id AND q.product_id = s.product_b)
      GROUP BY t.customer_id, s.product_b) z WHERE rk <= 5
  ),
  pop AS (SELECT product_id, count(*) AS n FROM past GROUP BY 1),
  popk AS (
    SELECT customer_id, product_id FROM (
      SELECT t.customer_id, pp.product_id, row_number() OVER (PARTITION BY t.customer_id ORDER BY pp.n DESC, pp.product_id) AS rk
      FROM testc t CROSS JOIN pop pp
      WHERE NOT EXISTS (SELECT 1 FROM past q WHERE q.customer_id = t.customer_id AND q.product_id = pp.product_id)) z WHERE rk <= 5
  ),
  hits AS (
    SELECT t.customer_id,
           EXISTS (SELECT 1 FROM pers x JOIN newbuy nb ON nb.customer_id = x.customer_id AND nb.product_id = x.product_id WHERE x.customer_id = t.customer_id) AS hp,
           EXISTS (SELECT 1 FROM popk x JOIN newbuy nb ON nb.customer_id = x.customer_id AND nb.product_id = x.product_id WHERE x.customer_id = t.customer_id) AS hq,
           EXISTS (SELECT 1 FROM pers x WHERE x.customer_id = t.customer_id) AS covered
    FROM testc t
  )
  SELECT jsonb_build_object(
    'test_customers', count(*), 'covered', count(*) FILTER (WHERE covered),
    'hit_rate_personal', round(avg(hp::integer), 4), 'hit_rate_popularity', round(avg(hq::integer), 4),
    'only_personal_hit', count(*) FILTER (WHERE hp AND NOT hq), 'only_popularity_hit', count(*) FILTER (WHERE hq AND NOT hp),
    'k', 5, 'learn_before', v_cut, 'test_until', v_end,
    'method', 'top 5 by Σ cosine similarity to the customer''s products vs top 5 best sellers the customer does not own; hit = bought one of them in the next 60 days')
  INTO v_m FROM hits;

  INSERT INTO public.recommendation_evaluations (seller_id, as_of, metrics, validated)
  VALUES (v_seller, p_as_of, v_m || jsonb_build_object('pairs', v_pairs),
          coalesce((v_m ->> 'test_customers')::integer >= 20
                   AND (v_m ->> 'only_personal_hit')::numeric > (v_m ->> 'only_popularity_hit')::numeric
                   -- McNemar on the customers where only one method hit: chi2 > 3.84 (95%)
                   AND ((v_m ->> 'only_personal_hit')::numeric - (v_m ->> 'only_popularity_hit')::numeric) ^ 2
                       / nullif((v_m ->> 'only_personal_hit')::numeric + (v_m ->> 'only_popularity_hit')::numeric, 0) > 3.84, false))
  ON CONFLICT (seller_id, as_of) DO UPDATE SET metrics = EXCLUDED.metrics, validated = EXCLUDED.validated, created_at = now();
  RETURN v_m || jsonb_build_object('pairs', v_pairs);
END
$function$;

CREATE OR REPLACE FUNCTION public.personal_recommendations(p_customer uuid, p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(product_id uuid, sku text, product_name text, score numeric, because_product text, co_customers integer, similarity numeric, on_hand integer, validated boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT * FROM app.customer_products(app.require_seller(), app.day_start(p_as_of)) WHERE customer_id = p_customer),
  cand AS (
    SELECT s.product_b, sum(s.similarity) AS score,
           (array_agg(s.product_a ORDER BY s.similarity DESC))[1] AS because,
           (array_agg(s.co_customers ORDER BY s.similarity DESC))[1] AS co,
           max(s.similarity) AS top_sim
    FROM me JOIN public.product_similarity s ON s.product_a = me.product_id
    WHERE NOT EXISTS (SELECT 1 FROM me m2 WHERE m2.product_id = s.product_b)
    GROUP BY s.product_b
  ),
  stock AS (SELECT ii.product_id, ii.on_hand FROM public.inventory_intelligence(p_as_of) ii)
  SELECT c.product_b, p.sku, p.name, round(c.score, 4), pa.name, c.co, c.top_sim, st.on_hand,
         coalesce((SELECT e.validated FROM public.recommendation_evaluations e WHERE e.as_of <= p_as_of ORDER BY e.as_of DESC LIMIT 1), false)
  FROM cand c
  JOIN public.products p ON p.id = c.product_b AND p.is_active
  JOIN public.products pa ON pa.id = c.because
  JOIN stock st ON st.product_id = c.product_b AND st.on_hand > 0
  ORDER BY c.score DESC, p.sku
  LIMIT greatest(1, least(p_limit, 20))
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_shop_events(p_limit integer DEFAULT 50)
 RETURNS TABLE(event_id uuid, integration_id uuid, kind text, payload jsonb, delivery_id text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v_seller uuid := app.require_seller();
BEGIN
  -- a worker that crashed on the last attempt: give up and drop the personal data (0058)
  UPDATE public.shop_events e SET status = 'failed', error = 'worker stopped during the last attempt', processed_at = now(),
         payload = '{"removed_after_processing": true}'::jsonb
   WHERE e.seller_id = v_seller AND e.status = 'processing' AND e.attempts >= 3
     AND coalesce(e.claimed_at, e.received_at) < now() - interval '30 minutes';
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.shop_events e
    WHERE e.seller_id = v_seller
      AND EXISTS (SELECT 1 FROM public.shop_integrations si WHERE si.seller_id = v_seller AND si.id = e.integration_id AND si.enabled)
      AND (e.status = 'queued' OR (e.status = 'failed' AND e.attempts < 3)
           OR (e.status = 'processing' AND e.attempts < 3 AND coalesce(e.claimed_at, e.received_at) < now() - interval '30 minutes'))
    ORDER BY e.received_at, e.id LIMIT greatest(1, least(p_limit, 200))
    FOR UPDATE SKIP LOCKED
  ), upd AS (
    UPDATE public.shop_events e SET status = 'processing', attempts = e.attempts + 1, claimed_at = now() FROM due WHERE e.id = due.id
    RETURNING e.id, e.integration_id, e.payload, e.delivery_id
  )
  SELECT upd.id, upd.integration_id, i.kind, upd.payload, upd.delivery_id
    FROM upd JOIN public.shop_integrations i ON i.seller_id = v_seller AND i.id = upd.integration_id;
END $function$;

CREATE OR REPLACE FUNCTION public.set_shop_integration(p_id uuid, p_enabled boolean, p_rotate boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); r public.shop_integrations%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner changes a shop connection' USING ERRCODE = '42501'; END IF;
  UPDATE public.shop_integrations SET enabled = coalesce(p_enabled, enabled), secret_version = secret_version + CASE WHEN p_rotate THEN 1 ELSE 0 END
   WHERE seller_id = v_seller AND id = p_id RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'shop connection not found' USING ERRCODE = 'P0002'; END IF;
  -- turned off (e.g. a leaked key): what is still queued is never imported, and its personal data is dropped (0058)
  IF NOT r.enabled THEN
    UPDATE public.shop_events SET status = 'skipped', result = '{"reason": "connection_turned_off"}'::jsonb, processed_at = now(),
           payload = '{"removed_after_processing": true}'::jsonb
     WHERE seller_id = v_seller AND integration_id = p_id AND status IN ('queued', 'failed');
  END IF;
  RETURN jsonb_build_object('id', r.id, 'enabled', r.enabled, 'secret_version', r.secret_version);
END $function$;

CREATE FUNCTION public.receive_shop_event(p_id uuid, p_delivery_id text, p_payload jsonb, p_secret_version integer)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE i public.shop_integrations%ROWTYPE; v_new uuid;
BEGIN
  SELECT * INTO i FROM public.shop_integrations WHERE id = p_id AND enabled FOR UPDATE;
  IF NOT FOUND THEN RETURN 'disabled'; END IF;
  -- signed with a key that has since been rotated (the route caches the version): refused at once (0058)
  IF i.secret_version IS DISTINCT FROM p_secret_version THEN RETURN 'stale_key'; END IF;
  IF octet_length(p_payload::text) > 1048576 THEN RETURN 'too_large'; END IF;
  INSERT INTO public.shop_events (seller_id, integration_id, delivery_id, payload)
  VALUES (i.seller_id, i.id, left(p_delivery_id, 200), p_payload)
  ON CONFLICT (seller_id, integration_id, delivery_id) DO NOTHING RETURNING id INTO v_new;
  IF v_new IS NULL THEN RETURN 'duplicate'; END IF;
  UPDATE public.shop_integrations SET events_received = events_received + 1, last_event_at = now() WHERE id = i.id;
  RETURN 'queued';
END $$;
REVOKE ALL ON FUNCTION public.receive_shop_event(uuid, text, jsonb, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.receive_shop_event(uuid, text, jsonb, integer) TO app_public_actions;
DROP FUNCTION public.receive_shop_event(uuid, text, jsonb);

GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.note_sms_footer(integer) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.note_sms_footer(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.note_sms_footer(integer) TO app_worker;
GRANT UPDATE (sms_footer_chars) ON public.messaging_settings TO app_definer;

UPDATE public.shop_events SET claimed_at = received_at WHERE status = 'processing' AND claimed_at IS NULL;

-- +migrate Down

REVOKE UPDATE (sms_footer_chars) ON public.messaging_settings FROM app_definer;
DROP FUNCTION IF EXISTS public.receive_shop_event(uuid, text, jsonb, integer);
CREATE OR REPLACE FUNCTION public.receive_shop_event(p_id uuid, p_delivery_id text, p_payload jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE i public.shop_integrations%ROWTYPE; v_new uuid;
BEGIN
  SELECT * INTO i FROM public.shop_integrations WHERE id = p_id AND enabled FOR UPDATE;
  IF NOT FOUND THEN RETURN 'disabled'; END IF;
  IF octet_length(p_payload::text) > 1048576 THEN RETURN 'too_large'; END IF;
  INSERT INTO public.shop_events (seller_id, integration_id, delivery_id, payload)
  VALUES (i.seller_id, i.id, left(p_delivery_id, 200), p_payload)
  ON CONFLICT (seller_id, integration_id, delivery_id) DO NOTHING RETURNING id INTO v_new;
  IF v_new IS NULL THEN RETURN 'duplicate'; END IF;
  UPDATE public.shop_integrations SET events_received = events_received + 1, last_event_at = now() WHERE id = i.id;
  RETURN 'queued';
END $function$;
REVOKE ALL ON FUNCTION public.receive_shop_event(uuid, text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.receive_shop_event(uuid, text, jsonb) TO app_public_actions;
CREATE OR REPLACE FUNCTION app.preferred_send_at(p_seller uuid, p_customer uuid, p_now timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT m.timezone AS tz, m.quiet_hours_start AS qs, m.quiet_hours_end AS qe FROM public.messaging_settings m WHERE m.seller_id = p_seller
  ), h AS (
    SELECT extract(hour FROM i.purchased_at AT TIME ZONE s.tz)::integer AS hr, count(*) AS n
    FROM public.v_valid_invoices i CROSS JOIN s
    WHERE i.seller_id = p_seller AND i.customer_id = p_customer AND i.status = 'completed'
      AND i.purchased_at < p_now AND i.purchased_at >= p_now - interval '365 days'
    GROUP BY 1
  ), best AS (
    SELECT hr FROM h WHERE (SELECT sum(n) FROM h) >= 3 ORDER BY n DESC, hr LIMIT 1
  ), cand AS (
    SELECT s.*, best.hr, (p_now AT TIME ZONE s.tz) AS loc FROM s CROSS JOIN best
  ), at AS (
    SELECT cand.*, CASE WHEN date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer) >= loc
                        THEN date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer)
                        ELSE date_trunc('hour', loc) + make_interval(hours => hr - extract(hour FROM loc)::integer + 24) END AS t
    FROM cand
  )
  SELECT CASE
           WHEN (CASE WHEN qs > qe THEN t::time >= qs OR t::time < qe ELSE t::time >= qs AND t::time < qe END) THEN NULL
           WHEN t <= loc THEN NULL
           ELSE t AT TIME ZONE tz END
  FROM at
$function$;

CREATE OR REPLACE FUNCTION app.message_fatigue(p_seller uuid, p_customer uuid, p_at timestamp with time zone)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH s AS (
    SELECT coalesce(m.fatigue_max_unanswered, 3) AS mx, coalesce(m.fatigue_cooldown_days, 30) AS cd
    FROM (SELECT 1) one LEFT JOIN public.messaging_settings m ON m.seller_id = p_seller
  ), msg AS (
    SELECT l.sent_at AS t,
           EXISTS (SELECT 1 FROM public.v_valid_invoices i
                    WHERE i.seller_id = p_seller AND i.customer_id = p_customer AND i.status = 'completed'
                      AND i.purchased_at >= l.sent_at AND i.purchased_at < l.sent_at + interval '7 days') AS answered
    FROM public.campaign_logs l
    WHERE l.seller_id = p_seller AND l.customer_id = p_customer AND l.sent_at IS NOT NULL
      AND l.sent_at < p_at AND l.sent_at >= p_at - interval '180 days'
  ), run AS (
    SELECT t, answered, sum(answered::integer) OVER (ORDER BY t DESC) AS answered_since FROM msg
  ), agg AS (
    SELECT count(*) FILTER (WHERE answered_since = 0) AS streak, max(t) AS last_message FROM run
  )
  SELECT jsonb_build_object(
    'unanswered_in_a_row', agg.streak, 'last_message_at', agg.last_message, 'max_unanswered', s.mx,
    'resting_until', CASE WHEN s.mx > 0 AND agg.streak >= s.mx THEN agg.last_message + make_interval(days => s.cd) END,
    'fatigued', s.mx > 0 AND agg.streak >= s.mx AND agg.last_message + make_interval(days => s.cd) > p_at,
    'rule', 'N sent messages in a row with no valid completed purchase within 7 days of any -> no marketing for the cooldown after the last')
  FROM agg CROSS JOIN s
$function$;

CREATE OR REPLACE FUNCTION app.campaign_power(p_seller uuid, p_campaign_id uuid, p_as_of date, p_window integer, p_control_pct numeric, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH aud AS (
    SELECT a.group_name, op.p0
    FROM public.campaign_assignments a
    JOIN public.customer_rfm(p_as_of) r ON r.seller_id = a.seller_id AND r.customer_id = a.customer_id
    CROSS JOIN LATERAL app.organic_p0(p_seller, a.customer_id, p_as_of, p_window, r.ipi_days) op
    WHERE a.seller_id = p_seller AND a.campaign_id = p_campaign_id AND a.group_name IN ('treatment', 'control')
  ), g AS (
    SELECT count(*) FILTER (WHERE group_name = 'treatment')::numeric AS nt,
           count(*) FILTER (WHERE group_name = 'control')::numeric AS nc,
           coalesce(avg(p0), 0) AS p0
    FROM aud
  ), eff AS (
    SELECT CASE
             WHEN p_evidence ->> 'source' = 'measured' THEN
               greatest(0, (p_evidence ->> 'measured_uplift_pp')::numeric)
               * least(1, p_window / nullif((p_evidence ->> 'measured_window_days')::numeric, 0))
             ELSE greatest(0, coalesce((p_evidence ->> 'used_uplift_pp')::numeric, 0))
           END / 100 AS d,
           CASE WHEN p_evidence ->> 'source' = 'measured' THEN 'measured_point_estimate' ELSE 'assumed' END AS d_source
  ), calc AS (
    SELECT g.*, eff.d, eff.d_source, 2.801585::numeric AS z,
           greatest(least(g.p0, 0.995), 0.005) AS pc,
           greatest(least(g.p0 + eff.d / 2, 0.995), 0.005) AS pbar,
           greatest(least(p_control_pct / 100, 0.95), 0.05) AS cs
    FROM g CROSS JOIN eff
  )
  SELECT jsonb_build_object(
    'treatment', nt::integer, 'control', nc::integer,
    'organic_rate', round(p0, 4),
    'window_days', p_window,
    'mde_pp', CASE WHEN nt > 0 AND nc > 0 THEN round(100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)), 2) END,
    'planning_uplift_pp', round(100 * d, 2),
    'planning_uplift_source', d_source,
    'needed_audience', CASE WHEN d > 0 THEN ceil(z * z * pbar * (1 - pbar) * (1 / (1 - cs) + 1 / cs) / (d * d))::integer END,
    'verdict', CASE WHEN nt = 0 OR nc = 0 THEN 'no_experiment'
                    WHEN d <= 0 THEN 'no_expected_effect'
                    WHEN 100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)) <= 100 * d THEN 'adequate'
                    ELSE 'underpowered' END,
    'rule', 'MDE = 2.8016 * sqrt(p0(1-p0)(1/n_t+1/n_c)) (two-sided 95%, power 80%); needed N for the planning uplift d at this control share')
  FROM calc
$function$;

CREATE OR REPLACE FUNCTION public.occasion_lead_effect(p_last_date date, p_last_end date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH days AS (
    SELECT d::date AS day FROM generate_series(p_last_date - 49, coalesce(p_last_end, p_last_date), interval '1 day') d
  ), sales AS (
    SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(i.total_amount) AS r
    FROM public.v_valid_invoices i
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_last_date - 49) AND i.purchased_at < app.day_start(coalesce(p_last_end, p_last_date) + 1)
    GROUP BY 1
  ), rev AS (
    SELECT days.day, coalesce(sales.r, 0)::numeric AS r FROM days LEFT JOIN sales ON sales.day = days.day
  ), w AS (
    SELECT CASE WHEN day < p_last_date - 21 THEN 'baseline'
                WHEN day < p_last_date - 14 THEN 'week_3'
                WHEN day < p_last_date - 7 THEN 'week_2'
                WHEN day < p_last_date THEN 'week_1'
                ELSE 'event' END AS win, r
    FROM rev
  ), st AS (
    SELECT win, count(*) AS n, avg(r) AS m, coalesce(var_samp(r), 0) AS v FROM w GROUP BY win
  ), cmp AS (
    SELECT s.win, s.n, s.m, b.m AS bm, s.m - b.m AS d, sqrt(s.v / s.n + b.v / b.n) AS se
    FROM st s CROSS JOIN st b WHERE b.win = 'baseline' AND s.win <> 'baseline'
  ), lead AS (
    SELECT win FROM cmp WHERE win LIKE 'week_%' AND d - 1.96 * se > 0 ORDER BY win DESC LIMIT 1
  )
  SELECT jsonb_build_object(
    'last_occasion', p_last_date,
    'baseline_daily_revenue', round((SELECT m FROM st WHERE win = 'baseline'), 0),
    'windows', (SELECT jsonb_object_agg(win, jsonb_build_object('daily_revenue', round(m, 0), 'change_pct', CASE WHEN bm > 0 THEN round(100 * d / bm, 1) END,
                                        'significant', d - 1.96 * se > 0)) FROM cmp),
    'suggested_start_days_before', CASE (SELECT win FROM lead) WHEN 'week_3' THEN 21 WHEN 'week_2' THEN 14 WHEN 'week_1' THEN 7 END,
    'had_sales', (SELECT sum(r) FROM rev) > 0,
    'rule', 'earliest week before last year''s occasion whose daily revenue was above the 4-week baseline with 95% confidence')
$function$;

CREATE OR REPLACE FUNCTION public.category_discount_response(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(category_id uuid, category_name text, weeks integer, discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, units_change_per_10pp numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH lines AS (
    SELECT p.category_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed' AND p.category_id IS NOT NULL
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT category_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
    FROM lines GROUP BY 1, 2
  ), st AS (
    SELECT category_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - cmx) ^ 2) AS sxx
    FROM (SELECT wk.*, avg(x) OVER (PARTITION BY category_id) AS cmx FROM wk) wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (category_id) GROUP BY st.category_id, st.n, st.nd, st.mx, st.my, st.sxx
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (category_id) GROUP BY f.category_id, f.n, f.nd, f.mx, f.my, f.sxx, f.b
  )
  SELECT se.category_id, c.name, se.n, se.nd, round(se.mx::numeric, 2),
         round(se.b::numeric, 5), round((se.b - 1.96 * se.sb)::numeric, 5), round((se.b + 1.96 * se.sb)::numeric, 5),
         round((exp(10 * se.b) - 1)::numeric, 4),
         CASE WHEN se.n < 12 OR se.nd < 4 OR se.sb IS NULL THEN 'unknown'
              WHEN se.b - 1.96 * se.sb > 0 THEN 'responsive'
              WHEN se.b + 1.96 * se.sb <= 0.005 THEN 'unresponsive'
              ELSE 'unknown' END,
         jsonb_build_object('model', 'OLS ln(1 + weekly units) = a + b · weekly discount %', 'weeks', se.n, 'weeks_with_discount', se.nd,
                            'observational', 'discounts were not randomised: used only to withhold a discount, never to raise one',
                            'rule', 'unresponsive = upper 95% of b <= 0.005; responsive = lower 95% > 0; needs 12 weeks, 4 with discount')
  FROM se JOIN public.product_categories c ON c.id = se.category_id
  ORDER BY c.name
$function$;

CREATE OR REPLACE FUNCTION public.global_holdout_effect(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_from   timestamptz;
  v_to     timestamptz := app.day_start(p_as_of);
  g        record;
  v_cost   numeric;
BEGIN
  IF p_days IS NULL OR p_days < 1 OR p_days > 365 THEN
    RAISE EXCEPTION 'days must be 1..365' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR coalesce(s.global_holdout_pct, 0) = 0 OR s.global_holdout_since IS NULL THEN
    RETURN jsonb_build_object('status', 'off', 'holdout_pct', coalesce(s.global_holdout_pct, 0));
  END IF;
  v_from := greatest(s.global_holdout_since, app.day_start(p_as_of - p_days));
  IF v_to - v_from < interval '7 days' THEN
    RETURN jsonb_build_object('status', 'too_early', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
                              'days_observed', greatest(0, round(extract(epoch FROM v_to - v_from) / 86400, 1)), 'min_days', 7);
  END IF;
  WITH per AS (
    SELECT app.in_global_holdout(v_seller, cu.id) AS hold,
           (count(i.id) > 0)::integer AS conv, coalesce(sum(i.net_profit), 0) AS profit
    FROM public.customers cu
    LEFT JOIN public.v_valid_invoices i ON i.seller_id = cu.seller_id AND i.customer_id = cu.id AND i.status = 'completed'
         AND i.purchased_at >= v_from AND i.purchased_at < v_to
    WHERE cu.seller_id = v_seller AND cu.created_at < v_from
    GROUP BY cu.id
  )
  SELECT count(*) FILTER (WHERE hold)::numeric AS nh, count(*) FILTER (WHERE NOT hold)::numeric AS nm,
         avg(conv) FILTER (WHERE hold) AS ch, avg(conv) FILTER (WHERE NOT hold) AS cm,
         avg(profit) FILTER (WHERE hold) AS ph, avg(profit) FILTER (WHERE NOT hold) AS pm,
         coalesce(var_samp(profit) FILTER (WHERE hold), 0) AS vh, coalesce(var_samp(profit) FILTER (WHERE NOT hold), 0) AS vm
    INTO g FROM per;
  SELECT coalesce(sum(CASE k.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(k.message, s.sms_footer_chars) WHEN 'email' THEN s.cost_per_message_email
                                     ELSE s.cost_per_message_push END), 0)
    INTO v_cost
  FROM public.campaign_logs l JOIN public.campaigns k ON k.seller_id = l.seller_id AND k.id = l.campaign_id
  WHERE l.seller_id = v_seller AND l.status NOT IN ('suppressed', 'failed') AND l.queued_at >= v_from AND l.queued_at < v_to;
  IF g.nh < 2 OR g.nm < 2 THEN
    RETURN jsonb_build_object('status', 'insufficient', 'holdout_pct', s.global_holdout_pct, 'holdout', g.nh, 'marketed', g.nm);
  END IF;
  RETURN (
    SELECT jsonb_build_object(
      'status', 'measured', 'holdout_pct', s.global_holdout_pct, 'since', s.global_holdout_since,
      'from', v_from, 'to', v_to, 'holdout', g.nh, 'marketed', g.nm,
      'conv_holdout', round(g.ch, 4), 'conv_marketed', round(g.cm, 4),
      'uplift_pp', round(100 * d.dc, 2), 'uplift_pp_lo', round(100 * (d.dc - 1.96 * d.sc), 2), 'uplift_pp_hi', round(100 * (d.dc + 1.96 * d.sc), 2),
      'profit_holdout', round(g.ph, 0), 'profit_marketed', round(g.pm, 0),
      'message_cost_per_marketed', round(v_cost / g.nm, 0),
      'net_per_marketed', round(d.dp - v_cost / g.nm, 0),
      'net_lo', round(d.dp - v_cost / g.nm - 1.96 * d.sp, 0), 'net_hi', round(d.dp - v_cost / g.nm + 1.96 * d.sp, 0),
      'total_incremental_net', round((d.dp - v_cost / g.nm) * g.nm, 0),
      'verdict', CASE WHEN d.dp - v_cost / g.nm - 1.96 * d.sp > 0 THEN 'profitable'
                      WHEN d.dp - v_cost / g.nm + 1.96 * d.sp < 0 THEN 'unprofitable' ELSE 'uncertain' END,
      'method', 'intent to treat: every customer by stable random membership; marketed − holdout, 95% CI; message cost of the period per marketed customer')
    FROM (SELECT g.cm - g.ch AS dc, sqrt(g.cm * (1 - g.cm) / g.nm + g.ch * (1 - g.ch) / g.nh) AS sc,
                 g.pm - g.ph AS dp, sqrt(g.vm / g.nm + g.vh / g.nh) AS sp) d);
END
$function$;

CREATE OR REPLACE FUNCTION public.execute_suggestions(p_as_of date, p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_store  text;
  g        record;
  c        record;
  v_cid    uuid;
  r        jsonb;
  v_created integer := 0;  v_rejected integer := 0;  v_dispatched integer := 0;
  v_executed integer := 0;  v_not_sent integer := 0;  v_waiting_incentive integer;
  v_budget  jsonb;  v_allowed uuid[];  v_over integer := 0;
BEGIN
  SELECT name INTO v_store FROM public.sellers WHERE id = v_seller;

  -- Budget (migration 0050): with a monthly budget, the approved suggestions with the most expected incremental
  -- net profit per toman of cost go first; what does not fit waits (still approved) for the next run or month.
  v_budget := public.marketing_budget_status(p_now);
  IF (v_budget ->> 'budget') IS NOT NULL THEN
    WITH cand AS (   -- not 'c': that name is the dispatch loop record below
      SELECT s.id, s.expected_net_profit AS np, app.suggestion_cost(s.recommended_incentive, s.reason_metadata_json,
                                 coalesce((s.reason_metadata_json ->> 'message_cost')::numeric, ms.cost_per_message_sms)) AS cost
      FROM public.smart_suggestions s
      CROSS JOIN (SELECT coalesce((SELECT m.cost_per_message_sms FROM public.messaging_settings m WHERE m.seller_id = v_seller), 100) AS cost_per_message_sms) ms
      WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL AND s.expires_at > p_now
    ), ranked AS (
      SELECT cand.*, sum(cost) OVER (ORDER BY np / nullif(cost, 0) DESC NULLS LAST, id) AS cum FROM cand
    )
    SELECT array_agg(id) FILTER (WHERE cum <= (v_budget ->> 'remaining')::numeric), count(*) FILTER (WHERE cum > (v_budget ->> 'remaining')::numeric)
      INTO v_allowed, v_over FROM ranked;
    v_allowed := coalesce(v_allowed, ARRAY[]::uuid[]);
  END IF;

  FOR g IN
    SELECT s.suggestion_type AS t,
           CASE WHEN s.suggestion_type = 'cross_sell' THEN s.product_id END AS pid,
           CASE WHEN s.suggestion_type = 'loyalty_upgrade' THEN s.reason_metadata_json ->> 'tier_name' END AS tier_name,
           coalesce(s.ladder_step, 0) AS step,
           s.recommended_incentive AS inc,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'credit_amount')::numeric END AS credit,
           CASE WHEN s.recommended_incentive = 'wallet_credit' THEN (s.reason_metadata_json -> 'wallet' ->> 'valid_days')::smallint END AS days,
           CASE WHEN s.recommended_incentive = 'discount' THEN (s.reason_metadata_json -> 'discount' ->> 'discount_pct')::numeric END AS dpct,
           max(coalesce((s.reason_metadata_json -> 'wallet' -> 'uplift' ->> 'used_uplift_pp')::numeric,
                        (s.reason_metadata_json -> 'discount' -> 'uplift' ->> 'used_uplift_pp')::numeric)) AS upl,
           array_agg(s.id) AS ids, jsonb_agg(s.customer_id) AS custs
    FROM public.smart_suggestions s
    WHERE s.seller_id = v_seller AND s.status = 'approved' AND s.campaign_id IS NULL AND s.customer_id IS NOT NULL
      AND s.recommended_channel = 'sms' AND s.expires_at > p_now
      AND (s.recommended_incentive = 'none'
           OR (s.recommended_incentive = 'wallet_credit' AND s.reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NOT NULL)
           OR (s.recommended_incentive = 'discount' AND s.reason_metadata_json -> 'discount' ->> 'discount_pct' IS NOT NULL))
      AND s.suggestion_type IN ('winback', 'reactivation', 'vip_care', 'welcome', 'cross_sell', 'loyalty_upgrade', 'referral_invite')
      AND (v_allowed IS NULL OR s.id = ANY (v_allowed))
    GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  LOOP
    INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, tone,
                                  incentive_type, incentive_wallet_amount, incentive_valid_days, incentive_discount_pct, expected_uplift_pct,
                                  channel, control_group_pct, attribution_window_days, success_kpi)
    VALUES (v_seller,
      format('پیشنهاد هوشمند: %s · %s', CASE g.t WHEN 'winback' THEN 'بازگشت' WHEN 'reactivation' THEN 'فعال‌سازی دوباره'
        WHEN 'vip_care' THEN 'خدمت ویژه VIP' WHEN 'welcome' THEN 'خوشامد'
        WHEN 'loyalty_upgrade' THEN 'ارتقای رده ' || g.tier_name WHEN 'referral_invite' THEN 'دعوت به معرفی دوستان' ELSE 'فروش مکمل' END, p_as_of)
        || CASE WHEN g.inc = 'wallet_credit' THEN format(' · شارژ کیف پول %s تومان', app.fa_number(g.credit))
                WHEN g.inc = 'discount' THEN format(' · تخفیف هدفمند %s٪', app.fa_number(g.dpct)) ELSE '' END,
      CASE g.t WHEN 'winback' THEN 'winback' WHEN 'reactivation' THEN 'winback' WHEN 'vip_care' THEN 'retention' WHEN 'loyalty_upgrade' THEN 'retention' WHEN 'referral_invite' THEN 'retention'
               WHEN 'welcome' THEN 'onboarding' ELSE 'cross_sell' END,
      '{"segments": []}'::jsonb,
      jsonb_build_object('customer_ids', g.custs, 'source', 'smart_suggestions'),
      '{"recently_messaged_days": 7}'::jsonb,
      CASE WHEN g.inc = 'wallet_credit' THEN app.wallet_credit_message(v_store, g.credit, g.days)
           WHEN g.inc = 'discount' THEN app.targeted_discount_message(v_store, g.dpct, 7)
           WHEN g.t = 'loyalty_upgrade' THEN app.suggestion_message(g.t, 0, v_store, g.tier_name)
           ELSE app.suggestion_message(g.t, g.step, v_store, (SELECT p.name FROM public.products p WHERE p.seller_id = v_seller AND p.id = g.pid)) END,
      CASE g.t WHEN 'vip_care' THEN 'exclusive' WHEN 'loyalty_upgrade' THEN 'exclusive' WHEN 'referral_invite' THEN 'friendly' WHEN 'welcome' THEN 'welcoming' WHEN 'cross_sell' THEN 'encouraging' ELSE 'empathetic' END,
      g.inc, g.credit, g.days, coalesce(g.dpct, 0), CASE WHEN g.inc IN ('wallet_credit', 'discount') THEN coalesce(g.upl, 0) ELSE 0 END,
      'sms', 20, 7, 'net_profit')
    RETURNING id INTO v_cid;
    UPDATE public.smart_suggestions SET campaign_id = v_cid, status = 'scheduled' WHERE seller_id = v_seller AND id = ANY (g.ids);
    r := app.submit_campaign_at(v_cid, p_as_of);
    v_created := v_created + 1;
    IF NOT (r ->> 'accepted')::boolean THEN
      -- the campaign gates said no (budget, validator ...): nothing is sent, the reason is kept
      UPDATE public.smart_suggestions SET status = 'cancelled', decision_note = 'campaign rejected: ' || (r ->> 'reason')
       WHERE seller_id = v_seller AND id = ANY (g.ids);
      v_rejected := v_rejected + 1;
    END IF;
  END LOOP;

  -- dispatch suggestion campaigns that are approved (automatically or by the owner)
  FOR c IN SELECT id FROM public.campaigns
            WHERE seller_id = v_seller AND status = 'approved' AND inclusion_rules ->> 'source' = 'smart_suggestions' LOOP
    r := app.dispatch_campaign_at(c.id, p_now);
    IF (r ->> 'dispatched')::boolean THEN v_dispatched := v_dispatched + 1; END IF;
  END LOOP;

  -- started campaigns: their suggestions are executed (both arms of the experiment);
  -- customers the gates excluded were never messaged
  UPDATE public.smart_suggestions s
     SET status = CASE WHEN st.grp IN ('treatment', 'control') THEN 'executed' ELSE 'cancelled' END,
         executed_at = CASE WHEN st.grp IN ('treatment', 'control') THEN st.starts_at END,
         decision_note = CASE WHEN st.grp = 'excluded' THEN 'not sent: ' || st.exclusion_reason
                              WHEN st.grp IS NULL THEN 'not sent: not in audience' ELSE s.decision_note END,
         result_metadata_json = jsonb_build_object('group', coalesce(st.grp, 'not_in_audience'), 'campaign_id', st.cid)
    FROM (
      SELECT s2.id, cp.id AS cid, cp.starts_at, a.group_name AS grp, a.exclusion_reason
      FROM public.smart_suggestions s2
      JOIN public.campaigns cp ON cp.seller_id = s2.seller_id AND cp.id = s2.campaign_id
      LEFT JOIN public.campaign_assignments a
        ON a.seller_id = cp.seller_id AND a.campaign_id = cp.id AND a.customer_id = s2.customer_id
      WHERE s2.seller_id = v_seller AND s2.status = 'scheduled' AND cp.status IN ('running', 'completed', 'measured')
    ) st   -- not 'g': that name is the loop record above
   WHERE s.seller_id = v_seller AND s.id = st.id;
  GET DIAGNOSTICS v_executed = ROW_COUNT;

  SELECT count(*) INTO v_waiting_incentive FROM public.smart_suggestions
   WHERE seller_id = v_seller AND status = 'approved'
     AND ((recommended_incentive = 'discount' AND reason_metadata_json -> 'discount' ->> 'discount_pct' IS NULL)
          OR (recommended_incentive = 'wallet_credit' AND reason_metadata_json -> 'wallet' ->> 'credit_amount' IS NULL));

  RETURN jsonb_build_object('as_of', p_as_of, 'campaigns_created', v_created, 'campaigns_rejected', v_rejected,
    'campaigns_dispatched', v_dispatched, 'suggestions_settled', v_executed,
    'waiting_for_wallet_or_discount_support', v_waiting_incentive,
    'waiting_for_budget', v_over, 'budget', v_budget);
END
$function$;

CREATE OR REPLACE FUNCTION public.refresh_product_similarity(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_cut    timestamptz := app.day_start(p_as_of - 60);
  v_end    timestamptz := app.day_start(p_as_of);
  v_pairs  integer;
  v_m      jsonb;
BEGIN
  DELETE FROM public.product_similarity WHERE seller_id = v_seller;
  INSERT INTO public.product_similarity (seller_id, product_a, product_b, co_customers, customers_a, customers_b, similarity, as_of)
  SELECT v_seller, s.product_a, s.product_b, s.co_customers, s.customers_a, s.customers_b, s.similarity, p_as_of
  FROM app.product_similarity_at(v_seller, v_end) s;
  GET DIAGNOSTICS v_pairs = ROW_COUNT;

  -- offline test: learn before the cutoff, check the new products bought in the 60 days after it
  WITH past AS (SELECT * FROM app.customer_products(v_seller, v_cut)),
  sim AS (SELECT * FROM app.product_similarity_at(v_seller, v_cut)),
  fut AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at >= v_cut AND i.purchased_at < v_end
  ),
  newbuy AS (   -- returning customers and the products new to them
    SELECT f.customer_id, f.product_id FROM fut f
    WHERE EXISTS (SELECT 1 FROM past p WHERE p.customer_id = f.customer_id)
      AND NOT EXISTS (SELECT 1 FROM past p WHERE p.customer_id = f.customer_id AND p.product_id = f.product_id)
  ),
  testc AS (SELECT DISTINCT customer_id FROM newbuy),
  pers AS (
    SELECT customer_id, product_id FROM (
      SELECT t.customer_id, s.product_b AS product_id, sum(s.similarity) AS score,
             row_number() OVER (PARTITION BY t.customer_id ORDER BY sum(s.similarity) DESC, s.product_b) AS rk
      FROM testc t JOIN past p ON p.customer_id = t.customer_id JOIN sim s ON s.product_a = p.product_id
      WHERE NOT EXISTS (SELECT 1 FROM past q WHERE q.customer_id = t.customer_id AND q.product_id = s.product_b)
      GROUP BY t.customer_id, s.product_b) z WHERE rk <= 5
  ),
  pop AS (SELECT product_id, count(*) AS n FROM past GROUP BY 1),
  popk AS (
    SELECT customer_id, product_id FROM (
      SELECT t.customer_id, pp.product_id, row_number() OVER (PARTITION BY t.customer_id ORDER BY pp.n DESC, pp.product_id) AS rk
      FROM testc t CROSS JOIN pop pp
      WHERE NOT EXISTS (SELECT 1 FROM past q WHERE q.customer_id = t.customer_id AND q.product_id = pp.product_id)) z WHERE rk <= 5
  ),
  hits AS (
    SELECT t.customer_id,
           EXISTS (SELECT 1 FROM pers x JOIN newbuy nb ON nb.customer_id = x.customer_id AND nb.product_id = x.product_id WHERE x.customer_id = t.customer_id) AS hp,
           EXISTS (SELECT 1 FROM popk x JOIN newbuy nb ON nb.customer_id = x.customer_id AND nb.product_id = x.product_id WHERE x.customer_id = t.customer_id) AS hq,
           EXISTS (SELECT 1 FROM pers x WHERE x.customer_id = t.customer_id) AS covered
    FROM testc t
  )
  SELECT jsonb_build_object(
    'test_customers', count(*), 'covered', count(*) FILTER (WHERE covered),
    'hit_rate_personal', round(avg(hp::integer), 4), 'hit_rate_popularity', round(avg(hq::integer), 4),
    'k', 5, 'learn_before', v_cut, 'test_until', v_end,
    'method', 'top 5 by Σ cosine similarity to the customer''s products vs top 5 best sellers the customer does not own; hit = bought one of them in the next 60 days')
  INTO v_m FROM hits;

  INSERT INTO public.recommendation_evaluations (seller_id, as_of, metrics, validated)
  VALUES (v_seller, p_as_of, v_m || jsonb_build_object('pairs', v_pairs),
          coalesce((v_m ->> 'test_customers')::integer >= 20
                   AND (v_m ->> 'hit_rate_personal')::numeric >= (v_m ->> 'hit_rate_popularity')::numeric, false))
  ON CONFLICT (seller_id, as_of) DO UPDATE SET metrics = EXCLUDED.metrics, validated = EXCLUDED.validated, created_at = now();
  RETURN v_m || jsonb_build_object('pairs', v_pairs);
END
$function$;

CREATE OR REPLACE FUNCTION public.personal_recommendations(p_customer uuid, p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(product_id uuid, sku text, product_name text, score numeric, because_product text, co_customers integer, similarity numeric, on_hand integer, validated boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH me AS (SELECT * FROM app.customer_products(app.require_seller(), app.day_start(p_as_of)) WHERE customer_id = p_customer),
  cand AS (
    SELECT s.product_b, sum(s.similarity) AS score,
           (array_agg(s.product_a ORDER BY s.similarity DESC))[1] AS because,
           (array_agg(s.co_customers ORDER BY s.similarity DESC))[1] AS co,
           max(s.similarity) AS top_sim
    FROM me JOIN public.product_similarity s ON s.product_a = me.product_id
    WHERE NOT EXISTS (SELECT 1 FROM me m2 WHERE m2.product_id = s.product_b)
    GROUP BY s.product_b
  ),
  stock AS (SELECT ii.product_id, ii.on_hand FROM public.inventory_intelligence(p_as_of) ii)
  SELECT c.product_b, p.sku, p.name, round(c.score, 4), pa.name, c.co, c.top_sim, st.on_hand,
         coalesce((SELECT e.validated FROM public.recommendation_evaluations e ORDER BY e.as_of DESC LIMIT 1), false)
  FROM cand c
  JOIN public.products p ON p.id = c.product_b AND p.is_active
  JOIN public.products pa ON pa.id = c.because
  JOIN stock st ON st.product_id = c.product_b AND st.on_hand > 0
  ORDER BY c.score DESC, p.sku
  LIMIT greatest(1, least(p_limit, 20))
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', 40))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;

CREATE OR REPLACE FUNCTION public.claim_shop_events(p_limit integer DEFAULT 50)
 RETURNS TABLE(event_id uuid, integration_id uuid, kind text, payload jsonb, delivery_id text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE v_seller uuid := app.require_seller();
BEGIN
  RETURN QUERY
  WITH due AS (
    SELECT e.id FROM public.shop_events e
    WHERE e.seller_id = v_seller
      AND (e.status = 'queued' OR (e.status = 'failed' AND e.attempts < 3)
           OR (e.status = 'processing' AND e.attempts < 3 AND e.claimed_at < now() - interval '30 minutes'))
    ORDER BY e.received_at, e.id LIMIT greatest(1, least(p_limit, 200))
    FOR UPDATE SKIP LOCKED
  ), upd AS (
    UPDATE public.shop_events e SET status = 'processing', attempts = e.attempts + 1, claimed_at = now() FROM due WHERE e.id = due.id
    RETURNING e.id, e.integration_id, e.payload, e.delivery_id
  )
  SELECT upd.id, upd.integration_id, i.kind, upd.payload, upd.delivery_id
    FROM upd JOIN public.shop_integrations i ON i.seller_id = v_seller AND i.id = upd.integration_id;
END $function$;

CREATE OR REPLACE FUNCTION public.set_shop_integration(p_id uuid, p_enabled boolean, p_rotate boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); r public.shop_integrations%ROWTYPE;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'only the owner changes a shop connection' USING ERRCODE = '42501'; END IF;
  UPDATE public.shop_integrations SET enabled = p_enabled, secret_version = secret_version + CASE WHEN p_rotate THEN 1 ELSE 0 END
   WHERE seller_id = v_seller AND id = p_id RETURNING * INTO r;
  IF NOT FOUND THEN RAISE EXCEPTION 'shop connection not found' USING ERRCODE = 'P0002'; END IF;
  RETURN jsonb_build_object('id', r.id, 'enabled', r.enabled, 'secret_version', r.secret_version);
END $function$;

DROP FUNCTION IF EXISTS public.note_sms_footer(integer);
DROP FUNCTION IF EXISTS app.t_crit(numeric, numeric);
