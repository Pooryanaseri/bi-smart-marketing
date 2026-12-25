-- +migrate Up
-- One replaceable private coaching session per owner. No free text, recipients or customer ids.
CREATE TABLE app.growth_pulses (
 seller uuid NOT NULL REFERENCES public.sellers(id) ON DELETE CASCADE,
 author uuid NOT NULL, stamp timestamptz NOT NULL, revision bigint NOT NULL,
 -- One bit per half hour. Retries set the same bit. No journal content in telemetry.
 first_slot bigint NOT NULL DEFAULT floor(extract(epoch FROM now())/1800)::bigint,
 slots bit(337) NOT NULL DEFAULT 1::bit(337),
 facts jsonb NOT NULL, PRIMARY KEY(seller,author)
);
ALTER TABLE app.growth_pulses ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.growth_pulses FROM PUBLIC,anon,app_public_actions,app_definer,authenticated,app_worker;

CREATE FUNCTION app.growth_count(s uuid,u uuid,k text,t timestamptz,e timestamptz) RETURNS int
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE k
WHEN 'contacts' THEN (SELECT count(*) FROM public.call_logs WHERE seller_id=s AND called_at>=t AND called_at<$5)
    WHEN 'addons' THEN (SELECT count(*) FROM public.till_addons WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'decisions' THEN (SELECT count(*) FROM public.insights WHERE seller_id=s AND decided_by=u AND decided_at>=t AND decided_at<$5)
    WHEN 'close' THEN (SELECT count(*) FROM public.acc_cash_closes WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'expenses' THEN (SELECT count(*) FROM public.acc_entries e WHERE e.seller_id=s AND e.kind='expense'
      AND e.created_at>=t AND e.created_at<$5 AND NOT EXISTS
      (SELECT FROM public.acc_entries r WHERE r.seller_id=e.seller_id AND r.reverses_id=e.id AND r.created_at<$5))
    WHEN 'stocktake' THEN (SELECT count(DISTINCT product_id) FROM public.inventory_events WHERE seller_id=s AND event_type='adjustment' AND created_at>=t AND created_at<$5)
    WHEN 'prices' THEN (SELECT count(*) FROM public.competitor_price_observations WHERE seller_id=s AND origin IN ('manual','csv')
       AND created_at>=t AND created_at<$5)
    WHEN 'inquiries' THEN (SELECT count(*) FROM public.inquiries WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'followup' THEN (SELECT count(*) FROM public.inquiries WHERE seller_id=s AND followed_up_at>=t AND followed_up_at<$5)
    WHEN 'reasons' THEN (SELECT count(*) FROM public.return_reasons WHERE seller_id=s AND created_at>=t AND created_at<$5)
 ELSE 0 END::int
$$;
REVOKE ALL ON FUNCTION app.growth_count(uuid,uuid,text,timestamptz,timestamptz) FROM PUBLIC,anon,app_public_actions,app_definer,authenticated,app_worker;

CREATE FUNCTION app.growth_scan(s uuid,u uuid) RETURNS jsonb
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
 RETURN jsonb_build_object('day',d,'cue',cue,'done',n,'target',wanted,'remaining',until_day-d+1,
 'repeatBarrier',repeated>=2,'misses',misses,'recentCount',recent_n,'completed',completed,'lastChoice',last_choice,
 'goalEnd',goal.z,'goalStart',goal.b,'amount',coalesce(goal.sales,goal.profit),'isProfit',goal.sales IS NULL,
 'actual',actual,'salesCount',sold,'recent',recent,'previous',previous,'daysSold',days_sold);
END $$;
REVOKE ALL ON FUNCTION app.growth_scan(uuid,uuid) FROM PUBLIC,anon,app_public_actions,app_definer,authenticated,app_worker;

CREATE FUNCTION public.job_growth_pulse() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); n int;
BEGIN
 DELETE FROM app.growth_pulses p WHERE p.seller=s AND NOT EXISTS
 (SELECT 1 FROM public.seller_members m WHERE m.seller_id=s AND m.user_id=p.author AND m.role='owner' AND m.status='active');
 INSERT INTO app.growth_pulses(seller,author,stamp,revision,facts)
 SELECT s,m.user_id,now(),coalesce(j.revision,0),app.growth_scan(s,m.user_id)
 FROM public.seller_members m LEFT JOIN app.growth_journal j ON j.seller=s AND j.author=m.user_id
 WHERE m.seller_id=s AND m.role='owner' AND m.status='active'
 ON CONFLICT(seller,author) DO UPDATE SET stamp=excluded.stamp,revision=excluded.revision,facts=excluded.facts,
 slots=(app.growth_pulses.slots << least(337,excluded.first_slot-floor(extract(epoch FROM app.growth_pulses.stamp)/1800)::bigint)::int) | 1::bit(337)
 WHERE app.growth_pulses.stamp<excluded.stamp;
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN n;
END $$;
REVOKE ALL ON FUNCTION public.job_growth_pulse() FROM PUBLIC,anon,app_public_actions,app_definer,authenticated;
GRANT EXECUTE ON FUNCTION public.job_growth_pulse() TO app_worker;

CREATE FUNCTION public.owner_growth_pulse() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.current_seller_id(); u uuid:=app.current_user_id(); p app.growth_pulses;
 slot_now bigint:=floor(extract(epoch FROM now())/1800)::bigint;
 coverage jsonb:='{}';
BEGIN
 IF app.claimed_membership_role() IS DISTINCT FROM 'owner' OR NOT EXISTS
 (SELECT 1 FROM public.seller_members WHERE seller_id=s AND user_id=u AND role='owner' AND status='active')
 THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO p FROM app.growth_pulses WHERE seller=s AND author=u;
 IF p.stamp IS NOT NULL THEN
  coverage:=jsonb_build_object('slots',least(336,greatest(0,slot_now-p.first_slot)),
   'scanned',bit_count((p.slots << least(337,greatest(0,slot_now-floor(extract(epoch FROM p.stamp)/1800)::bigint))::int) >> 1));
 END IF;
 IF NOT EXISTS(SELECT 1 FROM app.goal_choices WHERE seller=s AND chosen>p.stamp)
 AND NOT EXISTS(SELECT 1 FROM public.revenue_goals WHERE seller_id=s AND updated_at>p.stamp)
 AND NOT EXISTS(SELECT 1 FROM public.profit_goals WHERE seller_id=s AND updated_at>p.stamp)
 AND p.stamp>now()-interval '30 minutes' AND p.facts->>'day'=((now() AT TIME ZONE app.business_tz())::date)::text
 AND p.revision=coalesce((SELECT revision FROM app.growth_journal WHERE seller=s AND author=u),0)
 THEN RETURN p.facts || coverage || jsonb_build_object('stamp',p.stamp); END IF;
 RETURN app.growth_scan(s,u) || coverage;
END $$;
REVOKE ALL ON FUNCTION public.owner_growth_pulse() FROM PUBLIC,anon,app_public_actions,app_definer,app_worker;
GRANT EXECUTE ON FUNCTION public.owner_growth_pulse() TO authenticated;

-- A boolean for the existing opted-in morning brief. Never export the cue or notes.
CREATE FUNCTION public.job_growth_due() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT EXISTS (SELECT 1 FROM app.growth_pulses p
 JOIN public.seller_members m ON m.seller_id=p.seller AND m.user_id=p.author AND m.role='owner' AND m.status='active'
 JOIN app.growth_journal j ON j.seller=p.seller AND j.author=p.author AND j.revision=p.revision
 WHERE p.seller=app.require_seller() AND p.stamp>now()-interval '40 minutes'
 AND p.facts->>'day'=((now() AT TIME ZONE app.business_tz())::date)::text
 AND p.facts->>'cue' IN ('review','final','appointment','monthly','weekly','help','adjust','renew','gap'))
$$;
REVOKE ALL ON FUNCTION public.job_growth_due() FROM PUBLIC,anon,app_public_actions,app_definer,authenticated;
GRANT EXECUTE ON FUNCTION public.job_growth_due() TO app_worker;

-- +migrate Down
DROP FUNCTION public.job_growth_due();
DROP FUNCTION public.owner_growth_pulse();
DROP FUNCTION public.job_growth_pulse();
DROP FUNCTION app.growth_scan(uuid,uuid);
DROP FUNCTION app.growth_count(uuid,uuid,text,timestamptz,timestamptz);
DROP TABLE app.growth_pulses;
