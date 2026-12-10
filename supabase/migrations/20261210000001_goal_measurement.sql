-- +migrate Up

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
  v_se       numeric;
  v_outcome  text;
  v_ev       jsonb;
  v_goods numeric; v_goods_se numeric;
  v_ab       jsonb;   -- 0082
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
           coalesce(sum(i.subtotal - i.discount_amount), 0) AS goods,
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
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c,
    sum(goods) FILTER (WHERE group_name = 'treatment') AS goods_t,
    sum(goods) FILTER (WHERE group_name = 'control') AS goods_c,
    var_samp(goods) FILTER (WHERE group_name = 'treatment') AS goods_var_t,
    var_samp(goods) FILTER (WHERE group_name = 'control') AS goods_var_c,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'treatment'), 0)               AS var_t,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'control'), 0)                 AS var_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars) WHEN 'email' THEN s.cost_per_message_email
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
    -- standard error of n_t·(mean_t − mean_c); costs are known, not estimated
    v_se := round(g.n_t * sqrt(g.var_t / g.n_t + g.var_c / g.n_c), 0);
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  -- 0082: A/B of the text, inside the treatment group (intent-to-treat by assigned text). B - A in conversion (pooled
  -- two-proportion z) and in mean net profit (Welch 95% interval); a winner only when both agree it is better at 95%.
  IF c.message_b IS NOT NULL THEN
    WITH pc AS (
      SELECT a.variant, a.customer_id, count(i.id) AS orders, coalesce(sum(i.net_profit), 0) AS profit
      FROM public.campaign_assignments a
      LEFT JOIN public.v_valid_invoices i
        ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.starts_at AND i.purchased_at < least(v_end, v_cutoff)
      WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment' AND a.variant IS NOT NULL
      GROUP BY a.variant, a.customer_id
    ), st AS (
      SELECT count(*) FILTER (WHERE variant = 'a') AS na, count(*) FILTER (WHERE variant = 'b') AS nb,
             count(*) FILTER (WHERE variant = 'a' AND orders > 0) AS ca, count(*) FILTER (WHERE variant = 'b' AND orders > 0) AS cb,
             coalesce(avg(profit) FILTER (WHERE variant = 'a'), 0) AS ma, coalesce(avg(profit) FILTER (WHERE variant = 'b'), 0) AS mb,
             coalesce(var_samp(profit) FILTER (WHERE variant = 'a'), 0) AS va, coalesce(var_samp(profit) FILTER (WHERE variant = 'b'), 0) AS vb
      FROM pc
    ), z AS (
      SELECT st.*,
             CASE WHEN st.na = 0 OR st.nb = 0 OR (st.ca + st.cb) IN (0, st.na + st.nb) THEN 0
                  ELSE ((st.cb::numeric / st.nb) - (st.ca::numeric / st.na))
                       / sqrt(((st.ca + st.cb)::numeric / (st.na + st.nb)) * (1 - (st.ca + st.cb)::numeric / (st.na + st.nb)) * (1.0 / st.na + 1.0 / st.nb)) END AS zc,
             CASE WHEN st.na > 0 AND st.nb > 0 THEN sqrt(st.va / st.na + st.vb / st.nb) END AS sed
      FROM st
    )
    SELECT jsonb_build_object(
      'a', jsonb_build_object('text', c.message, 'customers', z.na, 'converters', z.ca,
             'conversion_rate', CASE WHEN z.na > 0 THEN round(z.ca::numeric / z.na, 4) END, 'mean_net_profit', round(z.ma, 0)),
      'b', jsonb_build_object('text', c.message_b, 'customers', z.nb, 'converters', z.cb,
             'conversion_rate', CASE WHEN z.nb > 0 THEN round(z.cb::numeric / z.nb, 4) END, 'mean_net_profit', round(z.mb, 0)),
      'conversion_z_b_minus_a', round(z.zc, 2),
      'mean_net_profit_b_minus_a', round(z.mb - z.ma, 0),
      'mean_net_profit_b_minus_a_95', CASE WHEN z.sed IS NOT NULL THEN jsonb_build_array(round(z.mb - z.ma - 1.96 * z.sed, 0), round(z.mb - z.ma + 1.96 * z.sed, 0)) END,
      'winner', CASE
        WHEN z.na < s.min_group_size OR z.nb < s.min_group_size THEN 'insufficient_sample'
        WHEN NOT v_complete THEN 'pending'
        WHEN z.zc >= 1.96 AND z.mb - z.ma - 1.96 * z.sed > 0 THEN 'b'
        WHEN z.zc <= -1.96 AND z.mb - z.ma + 1.96 * z.sed < 0 THEN 'a'
        ELSE 'no_difference' END,
      'rule', 'a winner only when conversion (|z| >= 1.96) and mean net profit (95% interval excluding 0) both favour it; same SMS parts, same cost')
    INTO v_ab FROM z;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    -- a positive point estimate alone is not an effect (migration 0040): as in uplift_analysis, ΔNetProfit's lower 95% bound > 0 AND significant conversion uplift (profit is skewed)
    WHEN v_delta - 1.96 * v_se > 0 AND v_z >= 1.96 THEN 'positive'
    ELSE 'not_positive' END;

  IF v_outcome IN ('positive','not_positive') AND g.n_t > 1 AND g.n_c > 1 THEN
    v_goods := g.goods_t - g.n_t * g.goods_c / g.n_c;
    v_goods_se := g.n_t * sqrt(g.goods_var_t / g.n_t + g.goods_var_c / g.n_c);
  END IF;
  v_ev := jsonb_build_object(
    'incremental_goods_revenue', round(v_goods),
    'goods_revenue_95', CASE WHEN v_goods IS NOT NULL THEN jsonb_build_array(round(v_goods-1.96*v_goods_se),round(v_goods+1.96*v_goods_se)) END,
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
    'delta_net_profit_95', CASE WHEN v_se IS NOT NULL THEN jsonb_build_array(round(v_delta - 1.96 * v_se, 0), round(v_delta + 1.96 * v_se, 0)) END,
    'outcome_rule', 'positive = lower 95% bound of ΔNetProfit > 0 and conversion z >= 1.96; a positive but uncertain estimate is not_positive',
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent outside the window''s invoices (inside them it is already in net profit)')
    || CASE WHEN v_ab IS NOT NULL THEN jsonb_build_object('variants', v_ab) ELSE '{}'::jsonb END;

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

CREATE OR REPLACE FUNCTION public.sales_forecast_accuracy(p_as_of date)
 RETURNS TABLE(scope text, metric text, horizon_weeks integer, weeks integer, wape numeric, bias numeric, inside_band numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH f AS (
    SELECT DISTINCT ON (sf.scope, sf.scope_id, sf.metric, sf.week_start, sf.horizon_weeks) sf.*
    FROM public.sales_forecasts sf
    WHERE sf.week_start + 7 <= p_as_of AND sf.as_of < sf.week_start + 7          -- made before the week was over
    ORDER BY sf.scope, sf.scope_id, sf.metric, sf.week_start, sf.horizon_weeks, sf.as_of DESC
  ), j AS (
    SELECT f.scope, f.metric, f.horizon_weeks, f.yhat, f.lo, f.hi, a.value AS y
    -- nothing to check -> do not build five years of weekly series (the zero padding of sales_weekly depends on its
    -- window, so the window itself stays 260 weeks whenever there is something to check: identical results)
    FROM f JOIN public.sales_weekly(p_as_of, CASE WHEN EXISTS (SELECT 1 FROM f) THEN 260 ELSE 1 END) a
      ON a.scope = f.scope AND a.scope_id IS NOT DISTINCT FROM f.scope_id AND a.metric = f.metric AND a.week_start = f.week_start
  )
  SELECT scope, metric, horizon_weeks, count(*)::integer,
         round(sum(abs(yhat - y)) / nullif(sum(abs(y)), 0), 4),
         round(sum(yhat - y) / nullif(sum(abs(y)), 0), 4),
         round(avg(CASE WHEN y BETWEEN lo AND hi THEN 1 ELSE 0 END), 4)
  FROM j GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
$function$;

-- +migrate Down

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
  v_se       numeric;
  v_outcome  text;
  v_ev       jsonb;
  v_ab       jsonb;   -- 0082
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
    coalesce(sum(revenue) FILTER (WHERE group_name = 'control'), 0)                     AS revenue_c,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'treatment'), 0)               AS var_t,
    coalesce(var_samp(profit) FILTER (WHERE group_name = 'control'), 0)                 AS var_c
  INTO g
  FROM per_customer;

  SELECT count(*) FILTER (WHERE status <> 'suppressed') *
         CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars) WHEN 'email' THEN s.cost_per_message_email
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
    -- standard error of n_t·(mean_t − mean_c); costs are known, not estimated
    v_se := round(g.n_t * sqrt(g.var_t / g.n_t + g.var_c / g.n_c), 0);
    -- two-proportion z-score on conversion (pooled)
    v_z := CASE WHEN (g.conv_t + g.conv_c) IN (0, g.n_t + g.n_c) THEN 0 ELSE
      round(((g.conv_t::numeric / g.n_t) - (g.conv_c::numeric / g.n_c)) /
        sqrt(((g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1 - (g.conv_t + g.conv_c)::numeric / (g.n_t + g.n_c)) *
             (1.0 / g.n_t + 1.0 / g.n_c)), 2) END;
  END IF;

  -- 0082: A/B of the text, inside the treatment group (intent-to-treat by assigned text). B - A in conversion (pooled
  -- two-proportion z) and in mean net profit (Welch 95% interval); a winner only when both agree it is better at 95%.
  IF c.message_b IS NOT NULL THEN
    WITH pc AS (
      SELECT a.variant, a.customer_id, count(i.id) AS orders, coalesce(sum(i.net_profit), 0) AS profit
      FROM public.campaign_assignments a
      LEFT JOIN public.v_valid_invoices i
        ON i.seller_id = a.seller_id AND i.customer_id = a.customer_id AND i.status = 'completed'
       AND i.purchased_at >= c.starts_at AND i.purchased_at < least(v_end, v_cutoff)
      WHERE a.seller_id = v_seller AND a.campaign_id = c.id AND a.group_name = 'treatment' AND a.variant IS NOT NULL
      GROUP BY a.variant, a.customer_id
    ), st AS (
      SELECT count(*) FILTER (WHERE variant = 'a') AS na, count(*) FILTER (WHERE variant = 'b') AS nb,
             count(*) FILTER (WHERE variant = 'a' AND orders > 0) AS ca, count(*) FILTER (WHERE variant = 'b' AND orders > 0) AS cb,
             coalesce(avg(profit) FILTER (WHERE variant = 'a'), 0) AS ma, coalesce(avg(profit) FILTER (WHERE variant = 'b'), 0) AS mb,
             coalesce(var_samp(profit) FILTER (WHERE variant = 'a'), 0) AS va, coalesce(var_samp(profit) FILTER (WHERE variant = 'b'), 0) AS vb
      FROM pc
    ), z AS (
      SELECT st.*,
             CASE WHEN st.na = 0 OR st.nb = 0 OR (st.ca + st.cb) IN (0, st.na + st.nb) THEN 0
                  ELSE ((st.cb::numeric / st.nb) - (st.ca::numeric / st.na))
                       / sqrt(((st.ca + st.cb)::numeric / (st.na + st.nb)) * (1 - (st.ca + st.cb)::numeric / (st.na + st.nb)) * (1.0 / st.na + 1.0 / st.nb)) END AS zc,
             CASE WHEN st.na > 0 AND st.nb > 0 THEN sqrt(st.va / st.na + st.vb / st.nb) END AS sed
      FROM st
    )
    SELECT jsonb_build_object(
      'a', jsonb_build_object('text', c.message, 'customers', z.na, 'converters', z.ca,
             'conversion_rate', CASE WHEN z.na > 0 THEN round(z.ca::numeric / z.na, 4) END, 'mean_net_profit', round(z.ma, 0)),
      'b', jsonb_build_object('text', c.message_b, 'customers', z.nb, 'converters', z.cb,
             'conversion_rate', CASE WHEN z.nb > 0 THEN round(z.cb::numeric / z.nb, 4) END, 'mean_net_profit', round(z.mb, 0)),
      'conversion_z_b_minus_a', round(z.zc, 2),
      'mean_net_profit_b_minus_a', round(z.mb - z.ma, 0),
      'mean_net_profit_b_minus_a_95', CASE WHEN z.sed IS NOT NULL THEN jsonb_build_array(round(z.mb - z.ma - 1.96 * z.sed, 0), round(z.mb - z.ma + 1.96 * z.sed, 0)) END,
      'winner', CASE
        WHEN z.na < s.min_group_size OR z.nb < s.min_group_size THEN 'insufficient_sample'
        WHEN NOT v_complete THEN 'pending'
        WHEN z.zc >= 1.96 AND z.mb - z.ma - 1.96 * z.sed > 0 THEN 'b'
        WHEN z.zc <= -1.96 AND z.mb - z.ma + 1.96 * z.sed < 0 THEN 'a'
        ELSE 'no_difference' END,
      'rule', 'a winner only when conversion (|z| >= 1.96) and mean net profit (95% interval excluding 0) both favour it; same SMS parts, same cost')
    INTO v_ab FROM z;
  END IF;

  v_outcome := CASE
    WHEN g.n_t < s.min_group_size OR g.n_c < s.min_group_size THEN 'insufficient_sample'
    WHEN NOT v_complete THEN 'pending'
    -- a positive point estimate alone is not an effect (migration 0040): as in uplift_analysis, ΔNetProfit's lower 95% bound > 0 AND significant conversion uplift (profit is skewed)
    WHEN v_delta - 1.96 * v_se > 0 AND v_z >= 1.96 THEN 'positive'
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
    'delta_net_profit_95', CASE WHEN v_se IS NOT NULL THEN jsonb_build_array(round(v_delta - 1.96 * v_se, 0), round(v_delta + 1.96 * v_se, 0)) END,
    'outcome_rule', 'positive = lower 95% bound of ΔNetProfit > 0 and conversion z >= 1.96; a positive but uncertain estimate is not_positive',
    'conversion_z_score', v_z,
    'significant_95', abs(coalesce(v_z, 0)) >= 1.96,
    'min_group_size', s.min_group_size,
    'formula', 'ΔNetProfit = n_t·(mean_t − mean_c) − message_cost − wallet credit spent outside the window''s invoices (inside them it is already in net profit)')
    || CASE WHEN v_ab IS NOT NULL THEN jsonb_build_object('variants', v_ab) ELSE '{}'::jsonb END;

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

CREATE OR REPLACE FUNCTION public.sales_forecast_accuracy(p_as_of date)
 RETURNS TABLE(scope text, metric text, horizon_weeks integer, weeks integer, wape numeric, bias numeric, inside_band numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH f AS (
    SELECT DISTINCT ON (sf.scope, sf.scope_id, sf.metric, sf.week_start) sf.*
    FROM public.sales_forecasts sf
    WHERE sf.week_start + 7 <= p_as_of AND sf.as_of < sf.week_start + 7          -- made before the week was over
    ORDER BY sf.scope, sf.scope_id, sf.metric, sf.week_start, sf.as_of DESC
  ), j AS (
    SELECT f.scope, f.metric, f.horizon_weeks, f.yhat, f.lo, f.hi, a.value AS y
    -- nothing to check -> do not build five years of weekly series (the zero padding of sales_weekly depends on its
    -- window, so the window itself stays 260 weeks whenever there is something to check: identical results)
    FROM f JOIN public.sales_weekly(p_as_of, CASE WHEN EXISTS (SELECT 1 FROM f) THEN 260 ELSE 1 END) a
      ON a.scope = f.scope AND a.scope_id IS NOT DISTINCT FROM f.scope_id AND a.metric = f.metric AND a.week_start = f.week_start
  )
  SELECT scope, metric, horizon_weeks, count(*)::integer,
         round(sum(abs(yhat - y)) / nullif(sum(abs(y)), 0), 4),
         round(sum(yhat - y) / nullif(sum(abs(y)), 0), 4),
         round(avg(CASE WHEN y BETWEEN lo AND hi THEN 1 ELSE 0 END), 4)
  FROM j GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
$function$;
