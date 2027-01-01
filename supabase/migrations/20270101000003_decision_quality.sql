-- +migrate Up
CREATE TABLE app.customer_matches(
 seller_id uuid NOT NULL,other_id uuid NOT NULL,primary_id uuid NOT NULL,decision text NOT NULL CHECK(decision IN ('same','different','undo')),
 reviewer uuid NOT NULL,reviewed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(seller_id,other_id,primary_id),CHECK(other_id<>primary_id),
 FOREIGN KEY(seller_id,other_id) REFERENCES public.customers(seller_id,id) ON DELETE CASCADE,
 FOREIGN KEY(seller_id,primary_id) REFERENCES public.customers(seller_id,id) ON DELETE CASCADE);
CREATE UNIQUE INDEX one_parent ON app.customer_matches(seller_id,other_id) WHERE decision='same';
ALTER TABLE app.customer_matches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.customer_matches FROM PUBLIC,anon,authenticated,app_worker;
GRANT SELECT(seller_id,other_id,primary_id,decision,reviewed_at) ON app.customer_matches TO authenticated,app_worker;
GRANT SELECT,INSERT,UPDATE ON app.customer_matches TO app_definer;
CREATE POLICY match_read ON app.customer_matches FOR SELECT TO authenticated,app_definer,app_worker USING(seller_id=app.current_seller_id());
CREATE POLICY match_write ON app.customer_matches FOR ALL TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
CREATE FUNCTION app.review_customer_pair(main uuid,other uuid,choice text,version text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); prior text;
BEGIN
 IF app.claimed_membership_role() IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'owner required' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text,937));
 SELECT decision INTO prior FROM app.customer_matches WHERE seller_id=sid AND primary_id=main AND other_id=other;
 IF main=other OR choice NOT IN ('same','different','undo') OR (choice='undo' AND coalesce(prior,'undo')='undo')
 OR (choice<>'undo' AND coalesce(prior,'undo')<>'undo')
 OR NOT EXISTS(SELECT FROM public.customers a JOIN public.customers b ON b.seller_id=a.seller_id
 WHERE a.id=main AND b.id=other AND a.seller_id=sid AND (choice='undo' OR
 (a.erased_at IS NULL AND b.erased_at IS NULL AND
 version=md5(a.updated_at::text||'/'||b.updated_at::text) AND
 (nullif(a.phone_norm,'')=b.phone_norm OR nullif(lower(trim(a.email)),'')=lower(trim(b.email))))))
 OR (choice<>'undo' AND EXISTS(SELECT FROM app.customer_matches m WHERE m.seller_id=sid AND
 ((m.decision='same' AND (m.other_id IN (main,other) OR m.primary_id=other))
 OR (m.decision<>'undo' AND m.primary_id=other AND m.other_id=main))))
 THEN RAISE EXCEPTION 'stale or invalid pair' USING ERRCODE='22023'; END IF;
 INSERT INTO app.customer_matches VALUES(sid,other,main,choice,app.current_user_id(),clock_timestamp())
 ON CONFLICT(seller_id,other_id,primary_id) DO UPDATE SET decision=excluded.decision,reviewer=excluded.reviewer,reviewed_at=excluded.reviewed_at;
END $$;
REVOKE ALL ON FUNCTION app.review_customer_pair(uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.review_customer_pair(uuid,uuid,text,text) TO authenticated;
GRANT CREATE ON SCHEMA app TO app_definer;
ALTER FUNCTION app.review_customer_pair(uuid,uuid,text,text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA app FROM app_definer;
CREATE FUNCTION app.confirmed_customers() RETURNS TABLE(sid uuid,alias_id uuid,canonical uuid)
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT m.seller_id,m.other_id,m.primary_id FROM app.customer_matches m
 JOIN public.customers a ON a.seller_id=m.seller_id AND a.id=m.other_id AND a.erased_at IS NULL
 JOIN public.customers b ON b.seller_id=m.seller_id AND b.id=m.primary_id AND b.erased_at IS NULL
 WHERE m.decision='same'
$$;
REVOKE ALL ON FUNCTION app.confirmed_customers() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.confirmed_customers() TO authenticated,app_definer,app_worker;
CREATE FUNCTION app.order_limit(n bigint,q double precision[]) RETURNS numeric
 LANGUAGE sql IMMUTABLE SET search_path='' AS $$
 SELECT CASE WHEN n>=20 AND q[2]>0 THEN greatest(5*q[2],q[3]+3*(q[3]-q[1]))::numeric END
$$;
REVOKE ALL ON FUNCTION app.order_limit(bigint,double precision[]) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.order_limit(bigint,double precision[]) TO authenticated,app_definer,app_worker;
CREATE OR REPLACE FUNCTION public.customer_rfm(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS TABLE(seller_id uuid, customer_id uuid, customer_code text, full_name text, marketing_consent boolean, first_purchase_at timestamp with time zone, last_purchase_at timestamp with time zone, lifetime_orders integer, recency_days integer, frequency integer, monetary numeric, net_profit numeric, aov numeric, ipi_days numeric, return_rate numeric, discount_ratio numeric, expected_next_purchase date, churn_probability numeric, clv numeric, satisfaction_score integer, monetary_threshold numeric, r_score integer, f_score integer, m_score integer, m_value numeric, segment text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.rfm_window_days, 365)     AS window_days,
         coalesce(s.r_recent_days, 45)        AS r_recent,
         coalesce(s.r_at_risk_days, 90)       AS r_at_risk,
         coalesce(s.r_churned_days, 180)      AS r_churned,
         coalesce(s.f_high, 4)                AS f_high,
         coalesce(s.m_high_percentile, 0.75)  AS m_pct,
         coalesce(s.new_max_orders, 2)        AS new_max,
         coalesce(s.churn_k, 2)               AS k,
         coalesce(s.clv_lifetime_years, 3)    AS life_years,
         coalesce(s.f_score_breaks, '{2,3,5,8}'::integer[]) AS fb,
         coalesce(s.m_basis, 'revenue')       AS m_basis,
         coalesce(s.m_scope, 'lifetime')      AS m_scope,
         s.ship_cost_per_order AS ship_cost, s.payment_fee_pct AS fee_pct, s.cod_fee_per_order AS cod_fee,   -- 0078
         s.return_cost_per_order AS ret_cost
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
dfl AS (
  -- 0097: with inflation_adjust, amounts in today's toman (the store's own price index); otherwise factor 1
  SELECT x.seller_id, x.period, x.to_today
  FROM app.price_index_rows(p_as_of-1, 36) x
  JOIN public.analytics_settings s ON s.seller_id = x.seller_id AND s.inflation_adjust
),
links AS MATERIALIZED (SELECT * FROM app.confirmed_customers()),
orders AS (
  SELECT inv.seller_id, coalesce(lk.canonical,inv.customer_id) customer_id, inv.id receipt, inv.status, inv.purchased_at,
         inv.total_amount * coalesce(d.to_today, 1) AS total_amount, inv.net_profit * coalesce(d.to_today, 1) AS net_profit,
         inv.discount_amount * coalesce(d.to_today,1) AS discount_amount,
         inv.shipping_cost * coalesce(d.to_today, 1) AS shipping_cost,
         (inv.total_amount - inv.wallet_amount) * coalesce(d.to_today, 1) AS paid, inv.payment_method   -- 0078: cost to serve
  FROM public.v_valid_invoices inv LEFT JOIN links lk ON lk.sid=inv.seller_id AND lk.alias_id=inv.customer_id
  CROSS JOIN params
  LEFT JOIN dfl d ON d.seller_id = inv.seller_id
   AND d.period = (p_as_of-1 - (inv.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30
  WHERE inv.customer_id IS NOT NULL
    AND inv.status IN ('completed', 'returned')
    AND inv.purchased_at < params.cutoff
),
agg AS (
  SELECT o.seller_id, o.customer_id, c.window_days, params.cutoff,
         count(*) FILTER (WHERE o.status = 'completed')::integer AS lifetime_orders,
         count(*) FILTER (WHERE o.status = 'returned')::integer  AS returned_orders,
         count(*) FILTER (WHERE o.status = 'completed' AND o.discount_amount > 0)::integer AS discounted_orders,
         min(o.purchased_at) FILTER (WHERE o.status = 'completed') AS first_at,
         max(o.purchased_at) FILTER (WHERE o.status = 'completed') AS last_at,
         count(*) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days))::integer AS freq,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS monetary,
         coalesce(sum(o.net_profit) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS net_profit,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'), 0) AS lifetime_revenue,
         coalesce(sum(o.net_profit)   FILTER (WHERE o.status = 'completed'), 0) AS lifetime_profit,
         -- 0078: shipping charged on kept orders; paid online on any order (a gateway fee is not refunded); COD orders kept
         coalesce(sum(o.shipping_cost) FILTER (WHERE o.status = 'completed'), 0) AS ship_charged,
         coalesce(sum(o.paid) FILTER (WHERE o.payment_method = 'online'), 0) AS online_paid,
         count(*) FILTER (WHERE o.status = 'completed' AND o.payment_method = 'cod')::integer AS cod_orders,
         count(*) FILTER (WHERE o.payment_method IS NULL)::integer AS unknown_pm_orders   -- no fee is guessed for these
  FROM orders o
  JOIN cfg c ON c.seller_id = o.seller_id
  CROSS JOIN params
  GROUP BY o.seller_id, o.customer_id, c.window_days, params.cutoff
),
mkt AS (
  -- 0078: messages queued to the customer before the cutoff, at the cost the campaign measurement charges (suppressed: none)
  SELECT l.seller_id, coalesce(lk.canonical,l.customer_id) customer_id, count(*)::integer AS messages, sum(u.unit_cost) AS cost
  FROM public.campaign_logs l LEFT JOIN links lk ON lk.sid=l.seller_id AND lk.alias_id=l.customer_id
  JOIN (SELECT c.seller_id, c.id,
               CASE c.channel WHEN 'sms' THEN coalesce(s.cost_per_message_sms, 100) * app.sms_parts(c.message, coalesce(s.sms_footer_chars, 96))
                              WHEN 'email' THEN coalesce(s.cost_per_message_email, 20) ELSE coalesce(s.cost_per_message_push, 0) END AS unit_cost
          FROM public.campaigns c LEFT JOIN public.messaging_settings s ON s.seller_id = c.seller_id) u
    ON u.seller_id = l.seller_id AND u.id = l.campaign_id
  CROSS JOIN params
  WHERE l.status <> 'suppressed' AND l.queued_at < params.cutoff
  GROUP BY 1,2
),
base AS (
  SELECT a.*, coalesce(mk.messages, 0) AS messages, round(coalesce(mk.cost, 0), 0) AS mkt_cost,   -- 0078
         floor(extract(epoch FROM a.cutoff - a.last_at) / 86400)::integer AS recency,
         CASE WHEN a.lifetime_orders >= 2
              THEN round((extract(epoch FROM a.last_at - a.first_at) / 86400 / (a.lifetime_orders - 1))::numeric, 1)
         END AS ipi
  FROM agg a
  LEFT JOIN mkt mk ON mk.seller_id = a.seller_id AND mk.customer_id = a.customer_id
  WHERE a.lifetime_orders > 0
),
seller_stats AS (
  SELECT b.seller_id,
         percentile_cont(0.5) WITHIN GROUP (ORDER BY b.ipi) AS median_ipi,
         percentile_cont(c.m_pct) WITHIN GROUP (ORDER BY b.monetary)
           FILTER (WHERE b.freq > 0) AS m_threshold
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  GROUP BY b.seller_id, c.m_pct
),
visits AS (
 SELECT DISTINCT seller_id,customer_id,(purchased_at AT TIME ZONE app.business_tz())::date d
 FROM orders WHERE status='completed' AND purchased_at>=app.day_start(p_as_of-730)
), gaps AS (
 SELECT *,d-lag(d) OVER(PARTITION BY seller_id,customer_id ORDER BY d) gap FROM visits
), personal AS (
 SELECT seller_id,customer_id,round(percentile_cont(.5) WITHIN GROUP(ORDER BY gap))::int days
 FROM gaps WHERE gap>0 GROUP BY 1,2 HAVING count(*)>=3 AND stddev_samp(gap)<=avg(gap)*.5
), products_cycle AS MATERIALIZED (
 SELECT c.seller_id,r.product_id,r.cycle_days FROM cfg c CROSS JOIN LATERAL app.replenishment_cycles(c.seller_id,p_as_of) r WHERE r.cycle_days>0
), last_item AS MATERIALIZED (
 SELECT DISTINCT ON(o.seller_id,o.customer_id) o.seller_id,o.customer_id,p.category_id,pc.cycle_days cycle
 FROM orders o JOIN agg a ON a.seller_id=o.seller_id AND a.customer_id=o.customer_id AND o.purchased_at=a.last_at
 JOIN public.invoice_items it ON it.invoice_id=o.receipt AND it.seller_id=o.seller_id
 JOIN public.products p ON p.id=it.product_id AND p.seller_id=it.seller_id
 LEFT JOIN products_cycle pc ON pc.seller_id=o.seller_id AND pc.product_id=p.id
 WHERE o.status='completed'
 ORDER BY o.seller_id,o.customer_id,it.quantity*it.unit_price-it.discount_amount DESC,p.id
), peers AS (
 SELECT l.seller_id,l.category_id,round(percentile_cont(.5) WITHIN GROUP(ORDER BY p.days))::int days
 FROM last_item l JOIN personal p USING(seller_id,customer_id) WHERE l.category_id IS NOT NULL
 GROUP BY 1,2 HAVING count(*)>=10 AND stddev_samp(p.days)<=avg(p.days)*.5
), cycles AS MATERIALIZED (
 SELECT a.seller_id,a.customer_id,coalesce(p.days,nullif(l.cycle,0),g.days) days,
 CASE WHEN p.days IS NOT NULL THEN 'personal' WHEN l.cycle>0 THEN 'product' WHEN g.days IS NOT NULL THEN 'peers' ELSE 'store' END basis
 FROM agg a LEFT JOIN personal p USING(seller_id,customer_id) LEFT JOIN last_item l USING(seller_id,customer_id)
 LEFT JOIN peers g ON g.seller_id=l.seller_id AND g.category_id=l.category_id
),
metrics AS (
  SELECT b.*, c.r_recent,cy.basis,
         CASE WHEN cy.days IS NULL THEN c.r_at_risk ELSE greatest(CASE WHEN cy.basis='peers' THEN c.r_at_risk ELSE 7 END,cy.days*2) END AS r_at_risk,
         CASE WHEN cy.days IS NULL THEN c.r_churned ELSE greatest(CASE WHEN cy.basis='peers' THEN c.r_churned ELSE 14 END,cy.days*5) END AS r_churned, c.f_high, c.m_pct, c.new_max, c.k, c.life_years,
         c.fb, c.m_basis, c.m_scope,
         CASE WHEN c.m_scope = 'lifetime'
              THEN CASE WHEN c.m_basis = 'net_profit' THEN b.lifetime_profit ELSE b.lifetime_revenue END
              ELSE CASE WHEN c.m_basis = 'net_profit' THEN b.net_profit ELSE b.monetary END END AS m_val,
         round(ss.m_threshold::numeric, 2) AS m_threshold,
         (b.ipi IS NULL) AS ipi_is_fallback,
         coalesce(cy.days,nullif(b.ipi,0),nullif(round(ss.median_ipi::numeric,1),0),
          CASE (SELECT bp.purchase_cycle FROM public.business_profiles bp WHERE bp.seller_id=b.seller_id)
          WHEN 'weekly' THEN 7 WHEN 'monthly' THEN 30 WHEN 'quarterly' THEN 90 WHEN 'half_yearly' THEN 180 WHEN 'yearly' THEN 365 END) AS ipi_eff,
         CASE WHEN b.freq > 0 THEN round(b.monetary / b.freq, 2) END AS aov_val,
         CASE WHEN b.lifetime_revenue > 0 THEN b.lifetime_profit / b.lifetime_revenue END AS margin,
         co.ship_paid, co.fees, co.ret_costs, co.ship_on, co.fee_on, co.cod_on, co.ret_on,
         -- 0078: contribution = net profit + shipping charged - shipping paid (when entered) - fees - returns - messages
         b.lifetime_profit + CASE WHEN co.ship_on THEN b.ship_charged - co.ship_paid ELSE 0 END - co.fees - co.ret_costs - b.mkt_cost AS contribution,
         round(b.returned_orders::numeric / (b.lifetime_orders + b.returned_orders), 3) AS ret_rate,
         round(b.discounted_orders::numeric / b.lifetime_orders, 3) AS disc_ratio
  FROM base b JOIN cycles cy ON cy.seller_id=b.seller_id AND cy.customer_id=b.customer_id
  JOIN cfg c ON c.seller_id = b.seller_id
  JOIN seller_stats ss ON ss.seller_id = b.seller_id
  -- 0078: cost to serve over the customer's lifetime; a cost the owner has not entered counts as 0 and is reported as such
  CROSS JOIN LATERAL (
    SELECT CASE WHEN c.ship_cost IS NOT NULL THEN c.ship_cost * (b.lifetime_orders + b.returned_orders) END AS ship_paid,
           round(coalesce(c.fee_pct, 0) / 100 * b.online_paid + coalesce(c.cod_fee, 0) * b.cod_orders, 0) AS fees,
           coalesce(c.ret_cost, 0) * b.returned_orders AS ret_costs,
           c.ship_cost IS NOT NULL AS ship_on, c.fee_pct IS NOT NULL AS fee_on, c.cod_fee IS NOT NULL AS cod_on, c.ret_cost IS NOT NULL AS ret_on
  ) co
),
ranked AS (
  -- PDF §5: scores 1..5 per seller. R and M by quantile (percent_rank, so equal
  -- values get equal scores and the lowest value always scores 1); F by
  -- configurable thresholds, because purchase counts tie heavily (most
  -- customers buy once) and a quantile would give one-time buyers F=3.
  SELECT m.*,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.recency DESC)))::integer AS r_sc,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.m_val)))::integer AS m_sc,
         (1 + (m.freq >= m.fb[1])::integer + (m.freq >= m.fb[2])::integer
            + (m.freq >= m.fb[3])::integer + (m.freq >= m.fb[4])::integer) AS f_sc
  FROM metrics m
),
scored AS (
  SELECT r.*,
         min(r.m_val) FILTER (WHERE r.m_sc >= 4) OVER (PARTITION BY r.seller_id) AS m4_min,
         -- 0166: every customer in one of the five groups, on the store's own boundaries (set from its kind of store,
         -- 0093, and re-proposed from its own sales, 0094): first match wins
         CASE
           WHEN r.recency >= r.r_churned THEN 'Churned'
           WHEN r.recency >= r.r_at_risk THEN 'At Risk'
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold THEN 'VIP'
           WHEN r.lifetime_orders <= r.new_max THEN 'New'
           ELSE 'Opportunity'
         END AS seg,
         format('R=%s F=%s M=%s → %s', r.r_sc, r.f_sc, r.m_sc, CASE
           WHEN r.recency >= r.r_churned THEN format('Churned: %s days since the last purchase >= %s (applicable churn boundary)', r.recency, r.r_churned)
           WHEN r.recency >= r.r_at_risk THEN format('At Risk: %s days since the last purchase >= %s (applicable risk boundary)', r.recency, r.r_at_risk)
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold
             THEN format('VIP: %s purchases in the window >= %s and %s >= %s (the store''s top %s%% by spend)', r.freq, r.f_high, round(r.monetary), round(r.m_threshold), round((1 - r.m_pct) * 100))
           WHEN r.lifetime_orders <= r.new_max THEN format('New: %s purchase(s) <= %s, still active', r.lifetime_orders, r.new_max)
           ELSE format('Opportunity: active, %s purchases in the window and %s spent: not yet frequent and big', r.freq, round(r.monetary)) END) AS seg_reason,
         CASE WHEN r.ipi_eff > 0
              THEN round(greatest(0, least(1, r.recency / (r.k * r.ipi_eff) - 1)), 3)
         END AS churn_p
  FROM ranked r
)
SELECT
  s.seller_id, s.customer_id, cu.code,
  nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
  cu.marketing_consent AND NOT cu.archived_for_marketing,
  s.first_at, s.last_at, s.lifetime_orders, s.recency, s.freq,
  s.monetary, s.net_profit, s.aov_val, s.ipi_eff, s.ret_rate, s.disc_ratio,
  CASE WHEN s.ipi_eff IS NOT NULL THEN (s.last_at AT TIME ZONE app.business_tz())::date + ceil(s.ipi_eff)::integer END,
  s.churn_p,
  -- 0078: CLV on the contribution margin (after the cost to serve), not the gross margin
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.lifetime_revenue > 0
       THEN round(s.aov_val * 365 / s.ipi_eff * (s.contribution / s.lifetime_revenue) * s.life_years, 0) END,
  round(100 * (1 - s.ret_rate))::integer,
  round(s.m4_min, 2),
  s.r_sc, s.f_sc, s.m_sc, s.m_val,
  s.seg,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed; returned only for return_rate)',
    'segment', jsonb_build_object('name', s.seg, 'rule', s.seg_reason),
    'values', jsonb_build_object(
      'recency_days', s.recency, 'frequency', s.freq, 'monetary', s.monetary,
      'lifetime_orders', s.lifetime_orders, 'returned_orders', s.returned_orders,
      'cycle_basis',s.basis,'ipi_days', s.ipi_eff, 'ipi_is_seller_median_fallback', s.ipi_is_fallback,
      'avg_margin', round(s.margin, 4),
      'contribution_margin', CASE WHEN s.lifetime_revenue > 0 THEN round(s.contribution / s.lifetime_revenue, 4) END,
      'cost_to_serve', jsonb_build_object(
        'lifetime_revenue', s.lifetime_revenue, 'lifetime_net_profit', s.lifetime_profit,
        'shipping_charged', CASE WHEN s.ship_on THEN s.ship_charged END, 'shipping_paid', s.ship_paid,
        'payment_fees', s.fees, 'orders_without_payment_method', s.unknown_pm_orders, 'return_costs', s.ret_costs, 'marketing_cost', s.mkt_cost, 'messages', s.messages,
        'contribution', round(s.contribution, 0),
        'entered', jsonb_build_object('shipping', s.ship_on, 'payment_fee', s.fee_on, 'cod_fee', s.cod_on, 'return_cost', s.ret_on)),
      'r_score', s.r_sc, 'f_score', s.f_sc, 'm_score', s.m_sc, 'm_value', s.m_val),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'inflation_adjusted', coalesce((SELECT a.inflation_adjust FROM public.analytics_settings a WHERE a.seller_id = s.seller_id), false), 'f_score_breaks', to_jsonb(s.fb), 'm_basis', s.m_basis, 'm_scope', s.m_scope,
      'm_score4_min', round(s.m4_min, 2), 'r_score_method', 'percent_rank of recency per seller (5 = most recent)', 'r_at_risk_days', s.r_at_risk, 'r_churned_days', s.r_churned, 'f_high', s.f_high, 'new_max_orders', s.new_max, 'm_high_threshold', s.m_threshold,
      'm_score_method', 'percent_rank of m_value per seller (1 = lowest)',
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'segments (0166): churned / at risk past the store''s day boundaries, VIP = frequent and top spend, new = first purchases, else opportunity; every customer is in one',
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model',
      'CLV uses the contribution margin: net profit after shipping, payment fees, returns and messages (costs the owner has not entered count as 0)'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$function$;

CREATE OR REPLACE FUNCTION app.rfm_snapshot_current(p_seller uuid, p_as_of date)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH t AS (SELECT min(m.computed_at) - interval '15 minutes' AS t, app.day_start(p_as_of) AS d0
               FROM public.customer_metrics_daily m WHERE m.seller_id = p_seller AND m.as_of = p_as_of)
  SELECT t.t IS NOT NULL AND NOT EXISTS(SELECT FROM app.customer_matches m WHERE m.seller_id=p_seller AND m.reviewed_at>t.t)
     AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.seller_id = p_seller AND i.updated_at > t.t
                        AND NOT (i.created_at > t.t AND i.purchased_at >= t.d0))
     AND NOT EXISTS (SELECT 1 FROM public.analytics_settings s WHERE s.seller_id = p_seller AND s.updated_at > t.t)
     -- 0078: message costs are part of the cost to serve
     AND NOT EXISTS (SELECT 1 FROM public.messaging_settings s WHERE s.seller_id = p_seller AND s.updated_at > t.t)
  FROM t
$function$;

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30, p_compare boolean DEFAULT false)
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
    SELECT coalesce(lk.canonical,iv.customer_id) customer_id, iv.purchased_at FROM public.v_valid_invoices iv LEFT JOIN app.confirmed_customers() lk ON lk.sid=iv.seller_id AND lk.alias_id=iv.customer_id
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
    SELECT iv.*,coalesce(lk.canonical,iv.customer_id) person FROM public.v_valid_invoices iv LEFT JOIN app.confirmed_customers() lk ON lk.sid=iv.seller_id AND lk.alias_id=iv.customer_id WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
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
         (SELECT count(DISTINCT person) FROM cur) AS buyers,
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
      -- 0154: the basket model is not recomputed for a comparison period (a live year of basket rules at a past date
      -- took over a minute on a 150k-invoice store); it is a measure of today's model, shown for the current period
      'rule_quality', CASE WHEN p_compare THEN app.kpi_na('mean lift of active basket rules', 'a measure of the current model, not compared between periods')
                      ELSE (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_active_rules(p_as_of) r) END),   -- 0077: the stored rules while current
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

CREATE OR REPLACE FUNCTION public.sales_history_for_forecast(p_as_of date, p_weeks integer DEFAULT 104)
RETURNS TABLE (scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  WITH bounds AS (
    SELECT x.last_week, x.first_week, app.day_start(x.first_week) AS t0, app.day_start(x.last_week + 7) AS t1, app.business_tz() AS tz
    FROM (SELECT app.week_start_sat(p_as_of) - 7 AS last_week,                       -- the last complete week
                 app.week_start_sat(p_as_of) - 7 * greatest(1, least(p_weeks, 260)) AS first_week) x
  ), periods AS (
    SELECT d::date first_day,app.day_start(d::date) lo,app.day_start(d::date-91) prior
    FROM bounds b CROSS JOIN LATERAL generate_series(b.first_week,b.last_week,interval '7 days') d
  ), limits AS MATERIALIZED (
    SELECT w.first_day,app.order_limit(count(*),percentile_cont(ARRAY[.25,.5,.75]) WITHIN GROUP(ORDER BY i.subtotal-i.discount_amount)) ceiling
    FROM periods w JOIN public.v_valid_invoices i ON i.purchased_at>=w.prior AND i.purchased_at<w.lo
    WHERE i.seller_id=app.require_seller() AND i.status='completed' AND i.subtotal>i.discount_amount GROUP BY 1
  ), raw AS MATERIALIZED (

    SELECT i.seller_id, (i.purchased_at AT TIME ZONE b.tz)::date AS day, i.id AS invoice_id,
           i.subtotal-i.discount_amount amount, i.total_amount, i.net_profit AS invoice_profit, it.product_id, p.category_id,
           it.quantity, it.quantity * it.unit_price - it.discount_amount AS line_revenue, it.net_profit AS line_profit,
           -- 0074: wk inline, once per line (it was called for every line in each of the four groupings)
           (i.purchased_at AT TIME ZONE b.tz)::date - ((extract(dow FROM (i.purchased_at AT TIME ZONE b.tz)::date)::integer + 1) % 7) AS wk
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN bounds b
    WHERE i.seller_id=app.require_seller() AND i.status = 'completed'
      AND i.purchased_at >= b.t0 AND i.purchased_at < b.t1
  ), lines AS (
    SELECT r.seller_id,r.invoice_id,r.wk,r.product_id,r.category_id,r.total_amount*z.f total_amount,
     r.invoice_profit*z.f invoice_profit,r.quantity*z.f quantity,r.line_profit*z.f line_profit,r.line_revenue*z.f line_revenue
    FROM raw r LEFT JOIN limits l ON l.first_day=r.wk
    CROSS JOIN LATERAL (SELECT CASE WHEN r.amount>l.ceiling THEN l.ceiling/r.amount ELSE 1 END f) z
  ), facts AS (
    -- seller: invoice totals (after wallet) once per invoice; units from the items
    SELECT 'seller' AS scope, NULL::uuid AS scope_id, wk AS wk,
           sum(total_amount) AS revenue, sum(invoice_profit) AS profit, 0::numeric AS units
      FROM (SELECT DISTINCT seller_id, invoice_id, wk, total_amount, invoice_profit FROM lines) inv GROUP BY 3
    UNION ALL SELECT 'seller', NULL, wk, 0, 0, sum(quantity) FROM lines GROUP BY 3
    UNION ALL SELECT 'category', category_id, wk, sum(line_revenue), sum(line_profit), sum(quantity) FROM lines WHERE category_id IS NOT NULL GROUP BY 2, 3
    UNION ALL SELECT 'product', product_id, wk, sum(line_revenue), sum(line_profit), sum(quantity) FROM lines GROUP BY 2, 3
  ), agg AS (
    -- 0127: the scope key as a plain column, so the final join is on (scope, sid, wk) and not a merge on scope alone
    SELECT scope, coalesce(scope_id, '00000000-0000-0000-0000-000000000000'::uuid) AS sid, wk, sum(revenue) AS revenue, sum(profit) AS profit, sum(units) AS units FROM facts GROUP BY 1, 2, 3
  ), scopes AS (
    -- each scope from its first week with a sale, so a new product is not padded with zeros
    SELECT scope, sid, min(wk) AS first_wk FROM agg GROUP BY 1, 2
  ), grid AS (
    SELECT s.scope, s.sid, nullif(s.sid, '00000000-0000-0000-0000-000000000000'::uuid) AS scope_id, g::date AS wk
    FROM scopes s CROSS JOIN bounds b CROSS JOIN LATERAL generate_series(s.first_wk, b.last_week, interval '7 days') g
  )
  SELECT g.scope, g.scope_id,
         CASE g.scope WHEN 'seller' THEN NULL
                      WHEN 'category' THEN (SELECT c.name FROM public.product_categories c WHERE c.id = g.scope_id)
                      ELSE (SELECT p.name FROM public.products p WHERE p.id = g.scope_id) END,
         m.metric, g.wk,
         coalesce(CASE m.metric WHEN 'revenue' THEN a.revenue WHEN 'net_profit' THEN a.profit ELSE a.units END, 0)
  FROM grid g
  LEFT JOIN agg a ON a.scope = g.scope AND a.sid = g.sid AND a.wk = g.wk
  CROSS JOIN (VALUES ('revenue'), ('net_profit'), ('units')) m(metric)
  ORDER BY 1, 2, 4, 5
$$;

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
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
  v_model jsonb;
BEGIN
  v_model := app.growth_model(p_as_of);
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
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
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, a.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  WITH mapped AS MATERIALIZED (
    SELECT * FROM app.inquiry_matches(app.day_start(p_as_of-401),app.day_start(p_as_of))
  )
  UPDATE public.inquiries iq SET status='converted', converted_invoice_id=b.sale,bought_asked_product=b.exact_item
  FROM mapped b WHERE iq.seller_id=v_seller AND iq.id=b.request_id AND iq.status='open' AND b.sale IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND (requested_on IS NULL OR requested_on+14<p_as_of) AND created_at < app.day_start(p_as_of) - interval '30 days'
   AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=inquiries.id AND h.stage<>'lost'
    AND greatest(h.due,h.decision_on)+14>=p_as_of AND inquiries.created_at>=app.day_start(p_as_of-400));
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL, contact_label=NULL,intake=NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL OR iq.contact_label IS NOT NULL OR iq.intake IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=iq.id
        AND (h.stage='lost' OR h.due>p_as_of OR h.barrier IN ('time','budget','payment','trust','consult')))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1,
             coalesce(psb.band, 'unknown') AS ps_band
      FROM public.inquiries iq
      -- 0143 margin guardrail: a price-insensitive customer gets no discount offer
      LEFT JOIN public.price_sensitivity(p_as_of) psb ON psb.customer_id = iq.customer_id
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             WHEN b.ps_band = 'low' THEN 'این مشتری به قیمت حساس نیست؛ تخفیف سود را کم می‌کند و پیشنهاد تخفیف فرستاده نمی‌شود. پیگیری بدون تخفیف و معرفی کالای مکمل کافی است.'
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.ps_band = 'low' THEN 'price_sensitivity_low' WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object('price_sensitivity', jsonb_build_object('band', b.ps_band,
            'rule', 'no automated discount for a price-insensitive customer (0143, GR-06); the follow-up without discount still goes'),
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN NULL WHEN b.ps_band = 'low' THEN 'no action: price_sensitivity_low' ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH eligible AS MATERIALIZED (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id=v_seller AND (x.segment IN ('At Risk','Churned','VIP','New') OR x.lifetime_orders=1)
    AND NOT app.in_global_holdout(v_seller,x.customer_id) AND NOT app.is_fatigued(v_seller,x.customer_id,app.day_start(p_as_of))
    AND NOT app.sms_undeliverable(v_seller,x.customer_id)
  ), r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM eligible x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
       AND (r.segment IN ('At Risk','Churned') OR (r.lifetime_orders=1 AND r.segment NOT IN ('New','VIP'))) THEN NULL
      WHEN NOT (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
        AND r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND (coalesce(r.evidence#>>'{values,cycle_basis}','store')='store' OR r.recency_days>=r.ipi_days)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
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
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1 OR (p.ps_band = 'low' AND p.step <= 3)) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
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
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE CASE WHEN sh.step >= 2 AND sh.ps_band = 'low'
                      THEN 'پیام ارزش‌افزوده بدون تخفیف (مشتری به قیمت حساس نیست): خدمت ویژه، خبر کالای تازه یا کالای مکمل خرید قبلی.'
                      ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable,
          'margin_guardrail', CASE WHEN sh.ps_band = 'low' THEN 'price-insensitive: no discount or credit; a value-add message instead (0143)' END) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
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

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, lb.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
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
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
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
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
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
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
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
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

-- +migrate Down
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
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
  v_model jsonb;
BEGIN
  v_model := app.growth_model(p_as_of);
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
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
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, a.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  WITH mapped AS MATERIALIZED (
    SELECT * FROM app.inquiry_matches(app.day_start(p_as_of-401),app.day_start(p_as_of))
  )
  UPDATE public.inquiries iq SET status='converted', converted_invoice_id=b.sale,bought_asked_product=b.exact_item
  FROM mapped b WHERE iq.seller_id=v_seller AND iq.id=b.request_id AND iq.status='open' AND b.sale IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND (requested_on IS NULL OR requested_on+14<p_as_of) AND created_at < app.day_start(p_as_of) - interval '30 days'
   AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=inquiries.id AND h.stage<>'lost'
    AND greatest(h.due,h.decision_on)+14>=p_as_of AND inquiries.created_at>=app.day_start(p_as_of-400));
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL, contact_label=NULL,intake=NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL OR iq.contact_label IS NOT NULL OR iq.intake IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=iq.id
        AND (h.stage='lost' OR h.due>p_as_of OR h.barrier IN ('time','budget','payment','trust','consult')))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1,
             coalesce(psb.band, 'unknown') AS ps_band
      FROM public.inquiries iq
      -- 0143 margin guardrail: a price-insensitive customer gets no discount offer
      LEFT JOIN public.price_sensitivity(p_as_of) psb ON psb.customer_id = iq.customer_id
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             WHEN b.ps_band = 'low' THEN 'این مشتری به قیمت حساس نیست؛ تخفیف سود را کم می‌کند و پیشنهاد تخفیف فرستاده نمی‌شود. پیگیری بدون تخفیف و معرفی کالای مکمل کافی است.'
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.ps_band = 'low' THEN 'price_sensitivity_low' WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object('price_sensitivity', jsonb_build_object('band', b.ps_band,
            'rule', 'no automated discount for a price-insensitive customer (0143, GR-06); the follow-up without discount still goes'),
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN NULL WHEN b.ps_band = 'low' THEN 'no action: price_sensitivity_low' ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id)
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
       AND (r.segment IN ('At Risk','Churned') OR (r.lifetime_orders=1 AND r.segment NOT IN ('New','VIP'))) THEN NULL
      WHEN NOT (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
        AND r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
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
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1 OR (p.ps_band = 'low' AND p.step <= 3)) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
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
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE CASE WHEN sh.step >= 2 AND sh.ps_band = 'low'
                      THEN 'پیام ارزش‌افزوده بدون تخفیف (مشتری به قیمت حساس نیست): خدمت ویژه، خبر کالای تازه یا کالای مکمل خرید قبلی.'
                      ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable,
          'margin_guardrail', CASE WHEN sh.ps_band = 'low' THEN 'price-insensitive: no discount or credit; a value-add message instead (0143)' END) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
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

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, lb.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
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
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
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
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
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
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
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
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.sales_history_for_forecast(p_as_of date, p_weeks integer DEFAULT 104)
RETURNS TABLE (scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$ SELECT w.* FROM public.sales_weekly(p_as_of, p_weeks) w WHERE app.require_seller() IS NOT NULL $$;

DROP FUNCTION app.order_limit(bigint,double precision[]);
DO $$ BEGIN IF EXISTS(SELECT FROM app.customer_matches) THEN RAISE EXCEPTION 'Preserve identity reviews before downgrade'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.customer_rfm(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS TABLE(seller_id uuid, customer_id uuid, customer_code text, full_name text, marketing_consent boolean, first_purchase_at timestamp with time zone, last_purchase_at timestamp with time zone, lifetime_orders integer, recency_days integer, frequency integer, monetary numeric, net_profit numeric, aov numeric, ipi_days numeric, return_rate numeric, discount_ratio numeric, expected_next_purchase date, churn_probability numeric, clv numeric, satisfaction_score integer, monetary_threshold numeric, r_score integer, f_score integer, m_score integer, m_value numeric, segment text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH params AS (
  SELECT app.day_start(p_as_of) AS cutoff
),
cfg AS (
  SELECT sel.id AS seller_id,
         coalesce(s.rfm_window_days, 365)     AS window_days,
         coalesce(s.r_recent_days, 45)        AS r_recent,
         coalesce(s.r_at_risk_days, 90)       AS r_at_risk,
         coalesce(s.r_churned_days, 180)      AS r_churned,
         coalesce(s.f_high, 4)                AS f_high,
         coalesce(s.m_high_percentile, 0.75)  AS m_pct,
         coalesce(s.new_max_orders, 2)        AS new_max,
         coalesce(s.churn_k, 2)               AS k,
         coalesce(s.clv_lifetime_years, 3)    AS life_years,
         coalesce(s.f_score_breaks, '{2,3,5,8}'::integer[]) AS fb,
         coalesce(s.m_basis, 'revenue')       AS m_basis,
         coalesce(s.m_scope, 'lifetime')      AS m_scope,
         s.ship_cost_per_order AS ship_cost, s.payment_fee_pct AS fee_pct, s.cod_fee_per_order AS cod_fee,   -- 0078
         s.return_cost_per_order AS ret_cost
  FROM public.sellers sel
  LEFT JOIN public.analytics_settings s ON s.seller_id = sel.id
),
dfl AS (
  -- 0097: with inflation_adjust, amounts in today's toman (the store's own price index); otherwise factor 1
  SELECT x.seller_id, x.period, x.to_today
  FROM app.price_index_rows(p_as_of-1, 36) x
  JOIN public.analytics_settings s ON s.seller_id = x.seller_id AND s.inflation_adjust
),
orders AS (
  SELECT inv.seller_id, inv.customer_id, inv.status, inv.purchased_at,
         inv.total_amount * coalesce(d.to_today, 1) AS total_amount, inv.net_profit * coalesce(d.to_today, 1) AS net_profit,
         inv.discount_amount * coalesce(d.to_today,1) AS discount_amount,
         inv.shipping_cost * coalesce(d.to_today, 1) AS shipping_cost,
         (inv.total_amount - inv.wallet_amount) * coalesce(d.to_today, 1) AS paid, inv.payment_method   -- 0078: cost to serve
  FROM public.v_valid_invoices inv
  CROSS JOIN params
  LEFT JOIN dfl d ON d.seller_id = inv.seller_id
   AND d.period = (p_as_of-1 - (inv.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30
  WHERE inv.customer_id IS NOT NULL
    AND inv.status IN ('completed', 'returned')
    AND inv.purchased_at < params.cutoff
),
agg AS (
  SELECT o.seller_id, o.customer_id, c.window_days, params.cutoff,
         count(*) FILTER (WHERE o.status = 'completed')::integer AS lifetime_orders,
         count(*) FILTER (WHERE o.status = 'returned')::integer  AS returned_orders,
         count(*) FILTER (WHERE o.status = 'completed' AND o.discount_amount > 0)::integer AS discounted_orders,
         min(o.purchased_at) FILTER (WHERE o.status = 'completed') AS first_at,
         max(o.purchased_at) FILTER (WHERE o.status = 'completed') AS last_at,
         count(*) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days))::integer AS freq,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS monetary,
         coalesce(sum(o.net_profit) FILTER (WHERE o.status = 'completed'
           AND o.purchased_at >= params.cutoff - make_interval(days => c.window_days)), 0) AS net_profit,
         coalesce(sum(o.total_amount) FILTER (WHERE o.status = 'completed'), 0) AS lifetime_revenue,
         coalesce(sum(o.net_profit)   FILTER (WHERE o.status = 'completed'), 0) AS lifetime_profit,
         -- 0078: shipping charged on kept orders; paid online on any order (a gateway fee is not refunded); COD orders kept
         coalesce(sum(o.shipping_cost) FILTER (WHERE o.status = 'completed'), 0) AS ship_charged,
         coalesce(sum(o.paid) FILTER (WHERE o.payment_method = 'online'), 0) AS online_paid,
         count(*) FILTER (WHERE o.status = 'completed' AND o.payment_method = 'cod')::integer AS cod_orders,
         count(*) FILTER (WHERE o.payment_method IS NULL)::integer AS unknown_pm_orders   -- no fee is guessed for these
  FROM orders o
  JOIN cfg c ON c.seller_id = o.seller_id
  CROSS JOIN params
  GROUP BY o.seller_id, o.customer_id, c.window_days, params.cutoff
),
mkt AS (
  -- 0078: messages queued to the customer before the cutoff, at the cost the campaign measurement charges (suppressed: none)
  SELECT l.seller_id, l.customer_id, count(*)::integer AS messages, sum(u.unit_cost) AS cost
  FROM public.campaign_logs l
  JOIN (SELECT c.seller_id, c.id,
               CASE c.channel WHEN 'sms' THEN coalesce(s.cost_per_message_sms, 100) * app.sms_parts(c.message, coalesce(s.sms_footer_chars, 96))
                              WHEN 'email' THEN coalesce(s.cost_per_message_email, 20) ELSE coalesce(s.cost_per_message_push, 0) END AS unit_cost
          FROM public.campaigns c LEFT JOIN public.messaging_settings s ON s.seller_id = c.seller_id) u
    ON u.seller_id = l.seller_id AND u.id = l.campaign_id
  CROSS JOIN params
  WHERE l.status <> 'suppressed' AND l.queued_at < params.cutoff
  GROUP BY l.seller_id, l.customer_id
),
base AS (
  SELECT a.*, coalesce(mk.messages, 0) AS messages, round(coalesce(mk.cost, 0), 0) AS mkt_cost,   -- 0078
         floor(extract(epoch FROM a.cutoff - a.last_at) / 86400)::integer AS recency,
         CASE WHEN a.lifetime_orders >= 2
              THEN round((extract(epoch FROM a.last_at - a.first_at) / 86400 / (a.lifetime_orders - 1))::numeric, 1)
         END AS ipi
  FROM agg a
  LEFT JOIN mkt mk ON mk.seller_id = a.seller_id AND mk.customer_id = a.customer_id
  WHERE a.lifetime_orders > 0
),
seller_stats AS (
  SELECT b.seller_id,
         percentile_cont(0.5) WITHIN GROUP (ORDER BY b.ipi) AS median_ipi,
         percentile_cont(c.m_pct) WITHIN GROUP (ORDER BY b.monetary)
           FILTER (WHERE b.freq > 0) AS m_threshold
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  GROUP BY b.seller_id, c.m_pct
),
metrics AS (
  SELECT b.*, c.r_recent, c.r_at_risk, c.r_churned, c.f_high, c.m_pct, c.new_max, c.k, c.life_years,
         c.fb, c.m_basis, c.m_scope,
         CASE WHEN c.m_scope = 'lifetime'
              THEN CASE WHEN c.m_basis = 'net_profit' THEN b.lifetime_profit ELSE b.lifetime_revenue END
              ELSE CASE WHEN c.m_basis = 'net_profit' THEN b.net_profit ELSE b.monetary END END AS m_val,
         round(ss.m_threshold::numeric, 2) AS m_threshold,
         (b.ipi IS NULL) AS ipi_is_fallback,
         coalesce(b.ipi, round(ss.median_ipi::numeric, 1)) AS ipi_eff,
         CASE WHEN b.freq > 0 THEN round(b.monetary / b.freq, 2) END AS aov_val,
         CASE WHEN b.lifetime_revenue > 0 THEN b.lifetime_profit / b.lifetime_revenue END AS margin,
         co.ship_paid, co.fees, co.ret_costs, co.ship_on, co.fee_on, co.cod_on, co.ret_on,
         -- 0078: contribution = net profit + shipping charged - shipping paid (when entered) - fees - returns - messages
         b.lifetime_profit + CASE WHEN co.ship_on THEN b.ship_charged - co.ship_paid ELSE 0 END - co.fees - co.ret_costs - b.mkt_cost AS contribution,
         round(b.returned_orders::numeric / (b.lifetime_orders + b.returned_orders), 3) AS ret_rate,
         round(b.discounted_orders::numeric / b.lifetime_orders, 3) AS disc_ratio
  FROM base b
  JOIN cfg c ON c.seller_id = b.seller_id
  JOIN seller_stats ss ON ss.seller_id = b.seller_id
  -- 0078: cost to serve over the customer's lifetime; a cost the owner has not entered counts as 0 and is reported as such
  CROSS JOIN LATERAL (
    SELECT CASE WHEN c.ship_cost IS NOT NULL THEN c.ship_cost * (b.lifetime_orders + b.returned_orders) END AS ship_paid,
           round(coalesce(c.fee_pct, 0) / 100 * b.online_paid + coalesce(c.cod_fee, 0) * b.cod_orders, 0) AS fees,
           coalesce(c.ret_cost, 0) * b.returned_orders AS ret_costs,
           c.ship_cost IS NOT NULL AS ship_on, c.fee_pct IS NOT NULL AS fee_on, c.cod_fee IS NOT NULL AS cod_on, c.ret_cost IS NOT NULL AS ret_on
  ) co
),
ranked AS (
  -- PDF §5: scores 1..5 per seller. R and M by quantile (percent_rank, so equal
  -- values get equal scores and the lowest value always scores 1); F by
  -- configurable thresholds, because purchase counts tie heavily (most
  -- customers buy once) and a quantile would give one-time buyers F=3.
  SELECT m.*,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.recency DESC)))::integer AS r_sc,
         least(5, 1 + floor(5 * percent_rank() OVER (PARTITION BY m.seller_id ORDER BY m.m_val)))::integer AS m_sc,
         (1 + (m.freq >= m.fb[1])::integer + (m.freq >= m.fb[2])::integer
            + (m.freq >= m.fb[3])::integer + (m.freq >= m.fb[4])::integer) AS f_sc
  FROM metrics m
),
scored AS (
  SELECT r.*,
         min(r.m_val) FILTER (WHERE r.m_sc >= 4) OVER (PARTITION BY r.seller_id) AS m4_min,
         -- 0166: every customer in one of the five groups, on the store's own boundaries (set from its kind of store,
         -- 0093, and re-proposed from its own sales, 0094): first match wins
         CASE
           WHEN r.recency >= r.r_churned THEN 'Churned'
           WHEN r.recency >= r.r_at_risk THEN 'At Risk'
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold THEN 'VIP'
           WHEN r.lifetime_orders <= r.new_max THEN 'New'
           ELSE 'Opportunity'
         END AS seg,
         format('R=%s F=%s M=%s → %s', r.r_sc, r.f_sc, r.m_sc, CASE
           WHEN r.recency >= r.r_churned THEN format('Churned: %s days since the last purchase >= %s (the store''s churned boundary)', r.recency, r.r_churned)
           WHEN r.recency >= r.r_at_risk THEN format('At Risk: %s days since the last purchase >= %s (the store''s at-risk boundary)', r.recency, r.r_at_risk)
           WHEN r.freq >= r.f_high AND r.monetary >= r.m_threshold
             THEN format('VIP: %s purchases in the window >= %s and %s >= %s (the store''s top %s%% by spend)', r.freq, r.f_high, round(r.monetary), round(r.m_threshold), round((1 - r.m_pct) * 100))
           WHEN r.lifetime_orders <= r.new_max THEN format('New: %s purchase(s) <= %s, still active', r.lifetime_orders, r.new_max)
           ELSE format('Opportunity: active, %s purchases in the window and %s spent: not yet frequent and big', r.freq, round(r.monetary)) END) AS seg_reason,
         CASE WHEN r.ipi_eff > 0
              THEN round(greatest(0, least(1, r.recency / (r.k * r.ipi_eff) - 1)), 3)
         END AS churn_p
  FROM ranked r
)
SELECT
  s.seller_id, s.customer_id, cu.code,
  nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
  cu.marketing_consent AND NOT cu.archived_for_marketing,
  s.first_at, s.last_at, s.lifetime_orders, s.recency, s.freq,
  s.monetary, s.net_profit, s.aov_val, s.ipi_eff, s.ret_rate, s.disc_ratio,
  CASE WHEN s.ipi_eff IS NOT NULL THEN (s.last_at AT TIME ZONE app.business_tz())::date + ceil(s.ipi_eff)::integer END,
  s.churn_p,
  -- 0078: CLV on the contribution margin (after the cost to serve), not the gross margin
  CASE WHEN s.aov_val IS NOT NULL AND s.ipi_eff > 0 AND s.lifetime_revenue > 0
       THEN round(s.aov_val * 365 / s.ipi_eff * (s.contribution / s.lifetime_revenue) * s.life_years, 0) END,
  round(100 * (1 - s.ret_rate))::integer,
  round(s.m4_min, 2),
  s.r_sc, s.f_sc, s.m_sc, s.m_val,
  s.seg,
  jsonb_build_object(
    'as_of', p_as_of,
    'valid_invoice_source', 'v_valid_invoices (status = completed; returned only for return_rate)',
    'segment', jsonb_build_object('name', s.seg, 'rule', s.seg_reason),
    'values', jsonb_build_object(
      'recency_days', s.recency, 'frequency', s.freq, 'monetary', s.monetary,
      'lifetime_orders', s.lifetime_orders, 'returned_orders', s.returned_orders,
      'ipi_days', s.ipi_eff, 'ipi_is_seller_median_fallback', s.ipi_is_fallback,
      'avg_margin', round(s.margin, 4),
      'contribution_margin', CASE WHEN s.lifetime_revenue > 0 THEN round(s.contribution / s.lifetime_revenue, 4) END,
      'cost_to_serve', jsonb_build_object(
        'lifetime_revenue', s.lifetime_revenue, 'lifetime_net_profit', s.lifetime_profit,
        'shipping_charged', CASE WHEN s.ship_on THEN s.ship_charged END, 'shipping_paid', s.ship_paid,
        'payment_fees', s.fees, 'orders_without_payment_method', s.unknown_pm_orders, 'return_costs', s.ret_costs, 'marketing_cost', s.mkt_cost, 'messages', s.messages,
        'contribution', round(s.contribution, 0),
        'entered', jsonb_build_object('shipping', s.ship_on, 'payment_fee', s.fee_on, 'cod_fee', s.cod_on, 'return_cost', s.ret_on)),
      'r_score', s.r_sc, 'f_score', s.f_sc, 'm_score', s.m_sc, 'm_value', s.m_val),
    'thresholds', jsonb_build_object(
      'rfm_window_days', s.window_days, 'inflation_adjusted', coalesce((SELECT a.inflation_adjust FROM public.analytics_settings a WHERE a.seller_id = s.seller_id), false), 'f_score_breaks', to_jsonb(s.fb), 'm_basis', s.m_basis, 'm_scope', s.m_scope,
      'm_score4_min', round(s.m4_min, 2), 'r_score_method', 'percent_rank of recency per seller (5 = most recent)', 'r_at_risk_days', s.r_at_risk, 'r_churned_days', s.r_churned, 'f_high', s.f_high, 'new_max_orders', s.new_max, 'm_high_threshold', s.m_threshold,
      'm_score_method', 'percent_rank of m_value per seller (1 = lowest)',
      'churn_k', s.k, 'clv_lifetime_years', s.life_years),
    'notes', jsonb_build_array(
      'segments (0166): churned / at risk past the store''s day boundaries, VIP = frequent and top spend, new = first purchases, else opportunity; every customer is in one',
      'satisfaction_score uses return rate only; campaign response is not tracked yet',
      'CLV is a phase-1 explainable estimate, not a fitted model',
      'CLV uses the contribution margin: net profit after shipping, payment fees, returns and messages (costs the owner has not entered count as 0)'))
FROM scored s
JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
ORDER BY s.seller_id, s.monetary DESC, cu.code
$function$;

CREATE OR REPLACE FUNCTION app.rfm_snapshot_current(p_seller uuid, p_as_of date)
 RETURNS boolean
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH t AS (SELECT min(m.computed_at) - interval '15 minutes' AS t, app.day_start(p_as_of) AS d0
               FROM public.customer_metrics_daily m WHERE m.seller_id = p_seller AND m.as_of = p_as_of)
  SELECT t.t IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.seller_id = p_seller AND i.updated_at > t.t
                        AND NOT (i.created_at > t.t AND i.purchased_at >= t.d0))
     AND NOT EXISTS (SELECT 1 FROM public.analytics_settings s WHERE s.seller_id = p_seller AND s.updated_at > t.t)
     -- 0078: message costs are part of the cost to serve
     AND NOT EXISTS (SELECT 1 FROM public.messaging_settings s WHERE s.seller_id = p_seller AND s.updated_at > t.t)
  FROM t
$function$;

CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30, p_compare boolean DEFAULT false)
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
      -- 0154: the basket model is not recomputed for a comparison period (a live year of basket rules at a past date
      -- took over a minute on a 150k-invoice store); it is a measure of today's model, shown for the current period
      'rule_quality', CASE WHEN p_compare THEN app.kpi_na('mean lift of active basket rules', 'a measure of the current model, not compared between periods')
                      ELSE (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_active_rules(p_as_of) r) END),   -- 0077: the stored rules while current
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

DROP FUNCTION app.review_customer_pair(uuid,uuid,text,text),app.confirmed_customers();
DROP TABLE app.customer_matches;
