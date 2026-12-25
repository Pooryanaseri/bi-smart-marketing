-- +migrate Up
-- Resolve schedule against the live active goal in the UI, never cached clock fractions.
CREATE OR REPLACE FUNCTION app.growth_signals(s uuid,u uuid,d date,a jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path='' AS $$
WITH sales AS (
 SELECT (purchased_at AT TIME ZONE app.business_tz())::date AS dt,id,customer_id,
 subtotal-discount_amount AS revenue, net_profit AS profit
 FROM public.v_valid_invoices WHERE seller_id=s AND status='completed'
 AND purchased_at>=app.day_start(d-14) AND purchased_at<app.day_start(d)
), weeks AS (
 SELECT dt>=d-7 AS recent,count(customer_id) AS identified,count(*) AS n,count(DISTINCT dt) AS days,
 sum(revenue) AS sales, CASE WHEN count(profit)=count(*) THEN sum(profit) END AS profit
 FROM sales GROUP BY 1
), items AS (
 SELECT it.product_id,dt>=d-7 AS recent,sum(it.quantity) qty,sum(it.unit_price*it.quantity) amount
 FROM sales JOIN public.invoice_items it ON it.invoice_id=sales.id AND it.seller_id=s
 WHERE it.quantity>0 AND it.unit_price>0
 GROUP BY 1,2
), volume AS (
 SELECT sum(x.qty*y.amount/nullif(y.qty,0))/nullif(sum(y.amount),0) AS ratio,
 sum(x.amount)/nullif((SELECT sum(amount) FROM items WHERE recent),0) AS current_share,
 sum(y.amount)/nullif((SELECT sum(amount) FROM items WHERE NOT recent),0) AS prior_share
 FROM items x JOIN items y USING(product_id) WHERE x.recent AND NOT y.recent
), quotes AS (
 SELECT DISTINCT ON (o.tracking_id,o.observed_at>=app.day_start(d-7))
 t.product_id,o.tracking_id,o.price,o.availability,o.observed_at>=app.day_start(d-7) AS recent
 FROM public.competitor_price_observations o JOIN public.competitor_tracking t
 ON t.id=o.tracking_id AND t.seller_id=o.seller_id
 WHERE o.seller_id=s AND t.status='active' AND o.observed_at>=app.day_start(d-14)
 AND o.observed_at<app.day_start(d)
 ORDER BY o.tracking_id,o.observed_at>=app.day_start(d-7),o.observed_at DESC,o.id
), matched AS (
 SELECT x.product_id,percentile_cont(0.5) WITHIN GROUP (ORDER BY (x.price/y.price-1)::float8) AS change
 FROM quotes x JOIN quotes y USING(tracking_id)
 WHERE x.recent AND NOT y.recent AND x.availability='in_stock' AND y.availability='in_stock'
 GROUP BY x.product_id
), history AS (
 SELECT entry AS e,revision FROM app.growth_history
 WHERE seller=s AND author=u AND entry->>'closed' BETWEEN (d-364)::text AND d::text
 ORDER BY revision DESC LIMIT 180
), anchor AS (
 SELECT coalesce(a,(SELECT e FROM history ORDER BY revision DESC LIMIT 1)) AS v
), records AS (
 SELECT revision, jsonb_build_object(
 'started',e->'started','due',e->'due','closed',e->'closed',
 'same',e->>'metric'=v->>'metric' AND e->>'unit'=v->>'unit'
  AND e->>'period'=v->>'period' AND e->'target'=v->'target'
  AND e->'threshold'=v->'threshold'
  AND coalesce(e->>'counter','')=coalesce(v->>'counter','')
  AND CASE WHEN coalesce(v->>'counter','')='' THEN btrim(e->>'action')=btrim(v->>'action')
      ELSE nullif(btrim(e->>'tactic'),'')=btrim(v->>'tactic') END,
 'simple',NOT (e ?| ARRAY['bundle','portfolio','experiment','groups','assignment']),
 'done',e->'done','target',e->'target','threshold',e->'threshold',
 'profitMetric',e->>'metric'='weeklyProfit',
 'startDay',e#>'{initial,asOf}','endDay',e#>'{review,observation,asOf}',
 'base',e#>'{initial,amount}','end',e#>'{review,observation,amount}',
 'baseProfit',e#>'{initial,profit}','endProfit',e#>'{review,observation,profit}',
 'clean',e#>>'{initial,reliable}'='true' AND e#>>'{review,observation,reliable}'='true'
 AND e#>'{review,observation,revisedStart}' IS NULL AND nullif(btrim(e#>>'{review,disrupted}'),'') IS NULL
 AND e#>'{review,campaign}' IS NULL AND e#>'{review,impact}' IS NULL,
 'cost',e#>'{review,extraCost}','minutes',e#>'{review,actualMinutes}','rate',e->'minuteValue',
 'decision',e#>'{review,decision}','outcome',e#>'{review,outcome}',
 'checks',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'day',c->'day','barrier',c->'barrier','strategy',c#>'{session,strategy}',
    'confidence',c#>'{session,confidence}','result',c#>'{session,previous}','session',c ? 'session') ORDER BY i)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(e->'checks')='array' THEN e->'checks' ELSE '[]' END)
    WITH ORDINALITY AS checks(c,i) WHERE c->>'automatic' IS DISTINCT FROM 'true'),'[]')
 ) AS item
 FROM history CROSS JOIN anchor WHERE e->>'focus'=v->>'focus'
)
SELECT jsonb_build_object('volumeRatio',(SELECT ratio FROM volume WHERE least(current_share,prior_share)>=0.7),
 'nowWeek',(SELECT to_jsonb(w) FROM weeks w WHERE recent),
 'priorWeek',(SELECT to_jsonb(w) FROM weeks w WHERE NOT recent),
 'products',(SELECT count(*) FROM matched),
 'priceMove',(SELECT percentile_cont(0.5) WITHIN GROUP(ORDER BY change) FROM matched),
 'records',coalesce((SELECT jsonb_agg(item ORDER BY revision DESC) FROM records),'[]'))
$$;
REVOKE ALL ON FUNCTION app.growth_signals(uuid,uuid,date,jsonb) FROM PUBLIC,anon,authenticated,app_worker,app_definer,app_public_actions;

CREATE OR REPLACE FUNCTION app.growth_scan(s uuid,u uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE
 d date:=(now() AT TIME ZONE app.business_tz())::date;
 a jsonb; last_check jsonb; appt jsonb; item jsonb; goal record;
 n int:=0; wanted int; until_day date; first_day date; elapsed int; span int;
 previous numeric; recent numeric; actual numeric; sold int; days_sold int;
 cue text:='start'; misses int; repeated int; last_choice text; recent_n int; completed int;
BEGIN
 SELECT active INTO a FROM app.growth_journal WHERE seller=s AND author=u;
 SELECT count(*) FILTER(WHERE x->>'decision' IN ('adapt','stop') OR x->>'short'='true'),
   (array_agg(x->>'decision' ORDER BY revision DESC))[1],
   count(*), count(*) FILTER(WHERE x->>'short'='false')
 INTO misses,last_choice,recent_n,completed
 FROM (SELECT revision,jsonb_build_object('decision',entry#>>'{review,decision}',
  'short',(entry->>'done')::numeric < (entry->>'target')::numeric) x
  FROM app.growth_history WHERE seller=s AND author=u AND entry->>'closed'>=(d-90)::text
  AND (a IS NULL OR entry->>'focus'=a->>'focus') ORDER BY revision DESC LIMIT 6) h;
 WITH periods AS (
 SELECT horizon_months h,month_start b,month_end z,target amount,true revenue,updated_at ts FROM public.revenue_goals WHERE seller_id=s
 UNION ALL SELECT horizon_months,month_start,month_end,target_profit,false,updated_at FROM public.profit_goals WHERE seller_id=s
 ), choice AS (SELECT * FROM app.goal_choices WHERE seller=s ORDER BY version DESC LIMIT 1)
 SELECT h,b,z,max(amount) FILTER(WHERE revenue) sales,max(amount) FILTER(WHERE NOT revenue) profit
 INTO goal FROM periods LEFT JOIN choice ON true
 WHERE h IN (3,6,12) AND d BETWEEN b AND z GROUP BY h,b,z
 ORDER BY bool_or(h=choice.horizon AND b=choice.starts) DESC NULLS LAST,max(ts) DESC,h LIMIT 1;
 SELECT coalesce(sum(subtotal-discount_amount) FILTER(WHERE purchased_at<app.day_start(d) AND purchased_at>=app.day_start(d-28)),0),
 coalesce(sum(subtotal-discount_amount) FILTER(WHERE purchased_at<app.day_start(d-28) AND purchased_at>=app.day_start(d-56)),0),
 count(DISTINCT (purchased_at AT TIME ZONE app.business_tz())::date) FILTER(WHERE purchased_at<app.day_start(d) AND purchased_at>=app.day_start(d-56)),
 count(*) FILTER(WHERE purchased_at>=app.day_start(goal.b)),
 coalesce(sum(CASE WHEN goal.sales IS NULL THEN net_profit ELSE subtotal-discount_amount END) FILTER(WHERE purchased_at>=app.day_start(goal.b)),0)
 INTO recent,previous,days_sold,sold,actual FROM public.v_valid_invoices
 WHERE seller_id=s AND status='completed' AND purchased_at>=app.day_start(least(d-56,goal.b)) AND purchased_at<now();
 IF a IS NOT NULL THEN
  first_day:=(a->>'started')::date; until_day:=(a->>'due')::date;
  wanted:=(a->>'target')::int; elapsed:=d-first_day; span:=until_day-first_day+1;
  SELECT v INTO last_check FROM jsonb_array_elements(a->'checks') v WHERE NOT coalesce((v->>'automatic')::boolean,false) LIMIT 1;
  SELECT v INTO appt FROM jsonb_array_elements(a->'checks') v WHERE v ? 'session' AND NOT coalesce((v->>'automatic')::boolean,false) LIMIT 1;
  SELECT count(*) INTO repeated FROM (SELECT v FROM jsonb_array_elements(a->'checks') v WHERE NOT coalesce((v->>'automatic')::boolean,false) LIMIT 3) x
   WHERE v->>'barrier'=last_check->>'barrier' AND v->>'barrier'<>'none';
  IF a->>'since' IS NOT NULL AND a->>'counter' IN ('contacts','addons','decisions','close','expenses','stocktake','prices','inquiries','followup','reasons') THEN
   IF jsonb_array_length(a->'bundle')=2 THEN
    FOR item IN SELECT value FROM jsonb_array_elements(a->'bundle') LOOP
     n:=n+least((item->>'count')::int,app.growth_count(s,u,item->>'key',(a->>'since')::timestamptz,least(now(),app.day_start(until_day+1))));
    END LOOP;
   ELSE n:=app.growth_count(s,u,a->>'counter',(a->>'since')::timestamptz,least(now(),app.day_start(until_day+1))); END IF;
  ELSE n:=coalesce((a->>'done')::int,0); END IF;
  n:=least(n,wanted);
  cue:=CASE WHEN d>until_day THEN 'review'
   WHEN d=until_day THEN 'final'
   WHEN appt#>>'{session,due}'<=d::text THEN 'appointment'
   WHEN elapsed>=30 AND coalesce(appt->>'day','')<(first_day+elapsed/30*30)::text THEN 'monthly'
   WHEN elapsed>=7 AND coalesce(appt->>'day','')<(first_day+elapsed/7*7)::text THEN 'weekly'
   WHEN n>=wanted THEN 'complete'
   WHEN repeated>=2 OR misses>=2 THEN 'help'
   WHEN n*span<elapsed*wanted THEN 'adjust'
   ELSE 'daily' END;
 ELSE
  cue:=CASE WHEN goal.b IS NULL THEN 'goal'
   WHEN goal.z-d<=7 THEN 'renew'
   WHEN sold=0 THEN 'verify'
   WHEN misses>=2 THEN 'help'
   WHEN last_choice IN ('adapt','stop') THEN 'alternative'
   WHEN last_choice='repeat' THEN 'repeat'
   ELSE 'start' END;
 END IF;
 RETURN jsonb_build_object('signals',app.growth_signals(s,u,d,a),'day',d,'cue',cue,'done',n,'target',wanted,'remaining',until_day-d+1,
 'repeatBarrier',repeated>=2,'misses',misses,'recentCount',recent_n,'completed',completed,'lastChoice',last_choice,
 'goalEnd',goal.z,'goalStart',goal.b,'amount',coalesce(goal.sales,goal.profit),'isProfit',goal.sales IS NULL,
 'actual',actual,'salesCount',sold,'recent',recent,'previous',previous,'daysSold',days_sold);
END $$;

-- +migrate Down
CREATE OR REPLACE FUNCTION app.growth_signals(s uuid,u uuid,d date,a jsonb) RETURNS jsonb
LANGUAGE sql STABLE SET search_path='' AS $$
WITH sales AS (
 SELECT (purchased_at AT TIME ZONE app.business_tz())::date AS dt,
 subtotal-discount_amount AS revenue, net_profit AS profit
 FROM public.v_valid_invoices WHERE seller_id=s AND status='completed'
 AND purchased_at>=app.day_start(d-14) AND purchased_at<app.day_start(d)
), weeks AS (
 SELECT dt>=d-7 AS recent,count(*) AS n,count(DISTINCT dt) AS days,
 sum(revenue) AS sales, CASE WHEN count(profit)=count(*) THEN sum(profit) END AS profit
 FROM sales GROUP BY 1
), quotes AS (
 SELECT DISTINCT ON (o.tracking_id,o.observed_at>=app.day_start(d-7))
 t.product_id,o.tracking_id,o.price,o.availability,o.observed_at>=app.day_start(d-7) AS recent
 FROM public.competitor_price_observations o JOIN public.competitor_tracking t
 ON t.id=o.tracking_id AND t.seller_id=o.seller_id
 WHERE o.seller_id=s AND t.status='active' AND o.observed_at>=app.day_start(d-14)
 AND o.observed_at<app.day_start(d)
 ORDER BY o.tracking_id,o.observed_at>=app.day_start(d-7),o.observed_at DESC,o.id
), matched AS (
 SELECT x.product_id,percentile_cont(0.5) WITHIN GROUP (ORDER BY (x.price/y.price-1)::float8) AS change
 FROM quotes x JOIN quotes y USING(tracking_id)
 WHERE x.recent AND NOT y.recent AND x.availability='in_stock' AND y.availability='in_stock'
 GROUP BY x.product_id
), history AS (
 SELECT entry AS e,revision FROM app.growth_history
 WHERE seller=s AND author=u AND entry->>'closed' BETWEEN (d-364)::text AND d::text
 ORDER BY revision DESC LIMIT 180
), anchor AS (
 SELECT coalesce(a,(SELECT e FROM history ORDER BY revision DESC LIMIT 1)) AS v
), records AS (
 SELECT revision, jsonb_build_object(
 'started',e->'started','due',e->'due','closed',e->'closed',
 'same',e->>'metric'=v->>'metric' AND e->>'unit'=v->>'unit'
  AND e->>'period'=v->>'period' AND e->'target'=v->'target'
  AND e->'threshold'=v->'threshold'
  AND coalesce(e->>'counter','')=coalesce(v->>'counter','')
  AND CASE WHEN coalesce(v->>'counter','')='' THEN btrim(e->>'action')=btrim(v->>'action')
      ELSE nullif(btrim(e->>'tactic'),'')=btrim(v->>'tactic') END,
 'simple',NOT (e ?| ARRAY['bundle','portfolio','experiment','groups','assignment']),
 'done',e->'done','target',e->'target','threshold',e->'threshold',
 'profitMetric',e->>'metric'='weeklyProfit',
 'startDay',e#>'{initial,asOf}','endDay',e#>'{review,observation,asOf}',
 'base',e#>'{initial,amount}','end',e#>'{review,observation,amount}',
 'baseProfit',e#>'{initial,profit}','endProfit',e#>'{review,observation,profit}',
 'clean',e#>>'{initial,reliable}'='true' AND e#>>'{review,observation,reliable}'='true'
 AND e#>'{review,observation,revisedStart}' IS NULL AND nullif(btrim(e#>>'{review,disrupted}'),'') IS NULL
 AND e#>'{review,campaign}' IS NULL AND e#>'{review,impact}' IS NULL,
 'cost',e#>'{review,extraCost}','minutes',e#>'{review,actualMinutes}','rate',e->'minuteValue',
 'decision',e#>'{review,decision}','outcome',e#>'{review,outcome}',
 'checks',coalesce((SELECT jsonb_agg(jsonb_build_object(
    'day',c->'day','barrier',c->'barrier','strategy',c#>'{session,strategy}',
    'confidence',c#>'{session,confidence}','result',c#>'{session,previous}','session',c ? 'session') ORDER BY i)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(e->'checks')='array' THEN e->'checks' ELSE '[]' END)
    WITH ORDINALITY AS checks(c,i) WHERE c->>'automatic' IS DISTINCT FROM 'true'),'[]')
 ) AS item
 FROM history CROSS JOIN anchor WHERE e->>'focus'=v->>'focus'
)
SELECT jsonb_build_object('nowWeek',(SELECT to_jsonb(w) FROM weeks w WHERE recent),
 'priorWeek',(SELECT to_jsonb(w) FROM weeks w WHERE NOT recent),
 'products',(SELECT count(*) FROM matched),
 'priceMove',(SELECT percentile_cont(0.5) WITHIN GROUP(ORDER BY change) FROM matched),
 'records',coalesce((SELECT jsonb_agg(item ORDER BY revision DESC) FROM records),'[]'))
$$;
REVOKE ALL ON FUNCTION app.growth_signals(uuid,uuid,date,jsonb) FROM PUBLIC,anon,authenticated,app_worker,app_definer,app_public_actions;

CREATE OR REPLACE FUNCTION app.growth_scan(s uuid,u uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE
 d date:=(now() AT TIME ZONE app.business_tz())::date;
 a jsonb; last_check jsonb; appt jsonb; item jsonb; goal record;
 n int:=0; wanted int; until_day date; first_day date; elapsed int; span int;
 previous numeric; recent numeric; actual numeric; sold int; days_sold int;
 cue text:='start'; misses int; repeated int; last_choice text; recent_n int; completed int;
BEGIN
 SELECT active INTO a FROM app.growth_journal WHERE seller=s AND author=u;
 SELECT count(*) FILTER(WHERE x->>'decision' IN ('adapt','stop') OR x->>'short'='true'),
   (array_agg(x->>'decision' ORDER BY revision DESC))[1],
   count(*), count(*) FILTER(WHERE x->>'short'='false')
 INTO misses,last_choice,recent_n,completed
 FROM (SELECT revision,jsonb_build_object('decision',entry#>>'{review,decision}',
  'short',(entry->>'done')::numeric < (entry->>'target')::numeric) x
  FROM app.growth_history WHERE seller=s AND author=u AND entry->>'closed'>=(d-90)::text
  AND (a IS NULL OR entry->>'focus'=a->>'focus') ORDER BY revision DESC LIMIT 6) h;
 WITH periods AS (
 SELECT horizon_months h,month_start b,month_end z,target amount,true revenue,updated_at ts FROM public.revenue_goals WHERE seller_id=s
 UNION ALL SELECT horizon_months,month_start,month_end,target_profit,false,updated_at FROM public.profit_goals WHERE seller_id=s
 ), choice AS (SELECT * FROM app.goal_choices WHERE seller=s ORDER BY version DESC LIMIT 1)
 SELECT h,b,z,max(amount) FILTER(WHERE revenue) sales,max(amount) FILTER(WHERE NOT revenue) profit
 INTO goal FROM periods LEFT JOIN choice ON true
 WHERE h IN (3,6,12) AND d BETWEEN b AND z GROUP BY h,b,z
 ORDER BY bool_or(h=choice.horizon AND b=choice.starts) DESC NULLS LAST,max(ts) DESC,h LIMIT 1;
 SELECT coalesce(sum(subtotal-discount_amount) FILTER(WHERE purchased_at<app.day_start(d) AND purchased_at>=app.day_start(d-28)),0),
 coalesce(sum(subtotal-discount_amount) FILTER(WHERE purchased_at<app.day_start(d-28) AND purchased_at>=app.day_start(d-56)),0),
 count(DISTINCT (purchased_at AT TIME ZONE app.business_tz())::date) FILTER(WHERE purchased_at<app.day_start(d) AND purchased_at>=app.day_start(d-56)),
 count(*) FILTER(WHERE purchased_at>=app.day_start(goal.b)),
 coalesce(sum(CASE WHEN goal.sales IS NULL THEN net_profit ELSE subtotal-discount_amount END) FILTER(WHERE purchased_at>=app.day_start(goal.b)),0)
 INTO recent,previous,days_sold,sold,actual FROM public.v_valid_invoices
 WHERE seller_id=s AND status='completed' AND purchased_at>=app.day_start(least(d-56,goal.b)) AND purchased_at<now();
 IF a IS NOT NULL THEN
  first_day:=(a->>'started')::date; until_day:=(a->>'due')::date;
  wanted:=(a->>'target')::int; elapsed:=d-first_day; span:=until_day-first_day+1;
  SELECT v INTO last_check FROM jsonb_array_elements(a->'checks') v WHERE NOT coalesce((v->>'automatic')::boolean,false) LIMIT 1;
  SELECT v INTO appt FROM jsonb_array_elements(a->'checks') v WHERE v ? 'session' AND NOT coalesce((v->>'automatic')::boolean,false) LIMIT 1;
  SELECT count(*) INTO repeated FROM (SELECT v FROM jsonb_array_elements(a->'checks') v WHERE NOT coalesce((v->>'automatic')::boolean,false) LIMIT 3) x
   WHERE v->>'barrier'=last_check->>'barrier' AND v->>'barrier'<>'none';
  IF a->>'since' IS NOT NULL AND a->>'counter' IN ('contacts','addons','decisions','close','expenses','stocktake','prices','inquiries','followup','reasons') THEN
   IF jsonb_array_length(a->'bundle')=2 THEN
    FOR item IN SELECT value FROM jsonb_array_elements(a->'bundle') LOOP
     n:=n+least((item->>'count')::int,app.growth_count(s,u,item->>'key',(a->>'since')::timestamptz,least(now(),app.day_start(until_day+1))));
    END LOOP;
   ELSE n:=app.growth_count(s,u,a->>'counter',(a->>'since')::timestamptz,least(now(),app.day_start(until_day+1))); END IF;
  ELSE n:=coalesce((a->>'done')::int,0); END IF;
  n:=least(n,wanted);
  cue:=CASE WHEN d>until_day THEN 'review'
   WHEN d=until_day THEN 'final'
   WHEN appt#>>'{session,due}'<=d::text THEN 'appointment'
   WHEN elapsed>=30 AND coalesce(appt->>'day','')<(first_day+elapsed/30*30)::text THEN 'monthly'
   WHEN elapsed>=7 AND coalesce(appt->>'day','')<(first_day+elapsed/7*7)::text THEN 'weekly'
   WHEN n>=wanted THEN 'complete'
   WHEN repeated>=2 OR misses>=2 THEN 'help'
   WHEN n*span<elapsed*wanted THEN 'adjust'
   ELSE 'daily' END;
 ELSE
  cue:=CASE WHEN goal.b IS NULL THEN 'goal'
   WHEN goal.z-d<=7 THEN 'renew'
   WHEN sold=0 THEN 'verify'
   WHEN misses>=2 THEN 'help'
   WHEN last_choice IN ('adapt','stop') THEN 'alternative'
   WHEN actual<coalesce(goal.sales,goal.profit)*(d-goal.b)::numeric/(goal.z-goal.b+1) THEN 'gap'
   WHEN last_choice='repeat' THEN 'repeat'
   ELSE 'start' END;
 END IF;
 RETURN jsonb_build_object('signals',app.growth_signals(s,u,d,a),'day',d,'cue',cue,'done',n,'target',wanted,'remaining',until_day-d+1,
 'repeatBarrier',repeated>=2,'misses',misses,'recentCount',recent_n,'completed',completed,'lastChoice',last_choice,
 'goalEnd',goal.z,'goalStart',goal.b,'amount',coalesce(goal.sales,goal.profit),'isProfit',goal.sales IS NULL,
 'actual',actual,'salesCount',sold,'recent',recent,'previous',previous,'daysSold',days_sold);
END $$;

