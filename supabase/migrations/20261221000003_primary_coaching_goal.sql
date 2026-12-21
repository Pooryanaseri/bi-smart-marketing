-- +migrate Up
CREATE TABLE app.goal_choices (
 version bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 seller uuid NOT NULL REFERENCES public.sellers(id) ON DELETE CASCADE,
 actor uuid NOT NULL, horizon int NOT NULL CHECK(horizon IN (3,6,12)),
 starts date NOT NULL, ends date NOT NULL, chosen timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX goal_choices_recent ON app.goal_choices(seller,version DESC);
ALTER TABLE app.goal_choices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.goal_choices FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;
-- Only tenant-scoped reads and append-only owner choices. No write permission on revenue targets.
GRANT SELECT,INSERT ON app.goal_choices TO app_definer;
CREATE POLICY own_choice_read ON app.goal_choices FOR SELECT TO app_definer
 USING (seller=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role()) IS NOT NULL);
CREATE POLICY own_choice_insert ON app.goal_choices FOR INSERT TO app_definer
 WITH CHECK (seller=(SELECT app.current_seller_id()) AND actor=(SELECT app.current_user_id())
 AND (SELECT app.claimed_membership_role())='owner');
GRANT SELECT(seller_id,horizon_months,month_start,month_end) ON public.revenue_goals TO app_definer;
CREATE POLICY goal_choice_period ON public.revenue_goals FOR SELECT TO app_definer
 USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE FUNCTION public.coaching_goal() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object('version',version::text,'horizon',horizon,'start',starts,'end',ends)
 FROM app.goal_choices WHERE seller=app.current_seller_id() AND app.claimed_membership_role() IS NOT NULL
 ORDER BY version DESC LIMIT 1
$$;
CREATE FUNCTION public.choose_coaching_goal(h int,d date,starts_on date,expected bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); last_id bigint; lo date; hi date;
BEGIN
 IF sid IS NULL OR app.claimed_membership_role() IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'فقط مالک می‌تواند هدف اصلی را تعیین کند.' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text,721));
 SELECT max(version) INTO last_id FROM app.goal_choices WHERE seller=sid;
 SELECT month_start,month_end INTO lo,hi FROM (
 SELECT seller_id,horizon_months,month_start,month_end FROM public.revenue_goals UNION ALL
 SELECT seller_id,horizon_months,month_start,month_end FROM public.profit_goals) g
 WHERE seller_id=sid AND horizon_months=h AND d BETWEEN month_start AND month_end ORDER BY month_start DESC LIMIT 1;
 IF lo IS NULL OR starts_on IS DISTINCT FROM lo OR expected IS DISTINCT FROM coalesce(last_id,0)
 OR d IS DISTINCT FROM (now() AT TIME ZONE app.business_tz())::date
 THEN RAISE EXCEPTION 'دوره یا هدف تغییر کرده است. صفحه را تازه کنید.'; END IF;
 INSERT INTO app.goal_choices(seller,actor,horizon,starts,ends) VALUES(sid,app.current_user_id(),h,lo,hi);
END $$;
ALTER FUNCTION public.coaching_goal() OWNER TO app_definer;
ALTER FUNCTION public.choose_coaching_goal(int,date,date,bigint) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.coaching_goal(),public.choose_coaching_goal(int,date,date,bigint) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.coaching_goal(),public.choose_coaching_goal(int,date,date,bigint) TO authenticated;
CREATE OR REPLACE FUNCTION public.support_portfolio(p_as_of date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE uid uuid:=app.current_user_id(); lvl text:=public.support_role_live(); global_view boolean:=coalesce(lvl IN ('admin','lead'),false); today date:=(now() AT TIME ZONE app.business_tz())::date;
BEGIN
 IF uid IS NULL OR p_as_of IS NULL OR p_as_of>today OR (NOT global_view AND app.claimed_membership_role() IS DISTINCT FROM 'support') THEN
 RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object(
 'id',s.id,'name',s.name,'current',coalesce(s.id=app.current_seller_id(),false),
 'goalVisible',acl.goal_ok,'tasksVisible',acl.tasks_ok,'billingVisible',acl.billing_ok,
 'target',g.target,'actual',r.actual,'pace',g.pace,'end',g.month_end,'horizon',g.horizon_months,
 'remainingDays',CASE WHEN g.month_end IS NOT NULL THEN greatest(0,g.month_end-p_as_of) END,
 'subscriptionState',CASE WHEN acl.billing_ok THEN sub.j->>'state' END,
 'subscriptionDays',CASE WHEN acl.billing_ok THEN ((sub.j->>'ends_at')::timestamptz AT TIME ZONE app.business_tz())::date-today END,
 'recent',r.recent,'prior',r.prior,
 'pending',sg.pending,'executed',sg.executed,'lastSale',r.last_sale,
 'agents',coalesce(a.members,'[]'::jsonb),'openCases',c.n,
 'followups',CASE WHEN acl.tasks_ok THEN coalesce(f.items,'[]'::jsonb) ELSE '[]'::jsonb END,
 'due',CASE WHEN acl.tasks_ok THEN f.due END,
 'followupCount',CASE WHEN acl.tasks_ok THEN f.open_n END,
 'lastFollowup',CASE WHEN acl.tasks_ok THEN f.last_done END
 ) ORDER BY s.name,s.id)
 FROM public.sellers s
 LEFT JOIN public.seller_members mine ON mine.seller_id=s.id AND mine.user_id=uid AND mine.status='active' AND mine.role='support'
 CROSS JOIN LATERAL (SELECT global_view OR NOT (coalesce(mine.support_blocks,'{}') && ARRAY['goal','reports','finance','sales']) AS goal_ok,
 global_view OR NOT 'tasks'=ANY(coalesce(mine.support_blocks,'{}')) AS tasks_ok,
 global_view OR NOT 'activation'=ANY(coalesce(mine.support_blocks,'{}')) AS billing_ok,
 global_view OR NOT (coalesce(mine.support_blocks,'{}') && ARRAY['marketing','reports']) AS suggestions_ok) acl
 LEFT JOIN LATERAL (SELECT rg.target,rg.month_end,rg.month_start,rg.horizon_months,
  100.0*(p_as_of-rg.month_start+1)/(rg.month_end-rg.month_start+1) AS pace
 FROM public.revenue_goals rg WHERE acl.goal_ok AND rg.seller_id=s.id AND p_as_of BETWEEN rg.month_start AND rg.month_end
 AND NOT EXISTS (SELECT FROM (SELECT * FROM app.goal_choices WHERE seller=s.id ORDER BY version DESC LIMIT 1) pick
 WHERE p_as_of BETWEEN pick.starts AND pick.ends AND (rg.horizon_months,rg.month_start)<>(pick.horizon,pick.starts))
 ORDER BY rg.updated_at DESC,rg.horizon_months,rg.month_start DESC LIMIT 1) g ON true
 LEFT JOIN LATERAL (SELECT CASE WHEN g.target IS NOT NULL THEN coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE i.purchased_at>=app.day_start(g.month_start)),0) END AS actual,
 coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE i.purchased_at>=app.day_start(p_as_of-7) AND i.purchased_at<app.day_start(p_as_of)),0) AS recent,
 coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE i.purchased_at>=app.day_start(p_as_of-14) AND i.purchased_at<app.day_start(p_as_of-7)),0) AS prior,
 max(i.purchased_at) AS last_sale
 FROM public.v_valid_invoices i WHERE acl.goal_ok AND i.seller_id=s.id AND i.status='completed' AND i.purchased_at<app.day_start(p_as_of+1)
 AND i.purchased_at>=app.day_start(least(coalesce(g.month_start,p_as_of-14),p_as_of-14)) HAVING acl.goal_ok) r ON true
 LEFT JOIN LATERAL (SELECT app.subscription_state(s.id) j WHERE acl.billing_ok) sub ON true
 LEFT JOIN LATERAL (SELECT count(*) FILTER(WHERE status='pending_approval' AND (expires_at IS NULL OR expires_at>now())) pending,
 count(*) FILTER(WHERE status='executed' AND created_at>=now()-interval '30 days') executed
 FROM public.smart_suggestions WHERE seller_id=s.id AND acl.suggestions_ok HAVING acl.suggestions_ok) sg ON true
 LEFT JOIN LATERAL (SELECT jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(t.label,nullif(m.display_name,''),left(m.user_id::text,8)),
 'supervisor',t.supervisor_id,'supervisorName',coalesce(l.label,CASE WHEN t.supervisor_id IS NOT NULL THEN left(t.supervisor_id::text,8) ELSE 'مستقیم / بدون سرپرست' END),
 'last',logs.last,'todayDone',logs.today_n,'weekDone',logs.week_n,'weekMinutes',logs.minutes,'idle',acl.tasks_ok AND coalesce(logs.last,m.created_at)<now()-interval '7 days') ORDER BY m.user_id) members
 FROM public.seller_members m LEFT JOIN app.kimia_team t ON t.user_id=m.user_id LEFT JOIN app.kimia_team l ON l.user_id=t.supervisor_id
 LEFT JOIN LATERAL (SELECT max(done_at) last,count(*) FILTER(WHERE done_at>=app.day_start(today) AND done_at<app.day_start(today+1)) today_n,
 count(*) FILTER(WHERE done_at>=app.day_start(today-6)) week_n,coalesce(sum(minutes) FILTER(WHERE done_at>=app.day_start(today-6)),0) minutes
 FROM public.support_task_log WHERE seller_id=s.id AND done_by=m.user_id AND acl.tasks_ok) logs ON true
 WHERE m.seller_id=s.id AND m.role='support' AND m.status='active' AND (global_view OR m.user_id=uid)) a ON true
 LEFT JOIN LATERAL (SELECT count(*) n FROM app.support_cases sc WHERE global_view AND sc.seller_id=s.id AND sc.state<>'resolved' AND sc.author<>uid AND sc.subject_user IS DISTINCT FROM uid HAVING global_view) c ON true
 LEFT JOIN LATERAL (SELECT count(*) FILTER(WHERE q.completed_at IS NULL AND q.due_date<=today) due,
 count(*) FILTER(WHERE q.completed_at IS NULL) open_n,max(q.completed_at) last_done,
 (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.completed_at NULLS FIRST,x.due_date,x.created_at DESC) FROM (
 SELECT z.id,z.agent_id,z.due_date,z.note,z.created_at,z.completed_at,z.result FROM app.support_followups z WHERE z.seller_id=s.id AND (global_view OR z.agent_id=uid) AND acl.tasks_ok
 ORDER BY z.completed_at NULLS FIRST,z.due_date,z.created_at DESC LIMIT 50) x) items
 FROM app.support_followups q JOIN public.seller_members fm ON fm.seller_id=q.seller_id AND fm.user_id=q.agent_id AND fm.status='active' AND fm.role='support'
 WHERE q.seller_id=s.id AND acl.tasks_ok AND (global_view OR q.agent_id=uid)) f ON true
 WHERE s.status='active' AND (global_view OR mine.user_id IS NOT NULL)), '[]'::jsonb);
END $$;


CREATE OR REPLACE FUNCTION public.growth_read(p_mode text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); uid uuid:=app.current_user_id(); r text:=app.claimed_membership_role(); base jsonb;
BEGIN
 IF r='support' AND p_mode='inbox' AND sid IS NOT NULL THEN
   IF NOT app.growth_eligible(sid,uid) THEN RETURN NULL; END IF;
   RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',q.id,'question',q.question,'sent',q.sent) ORDER BY q.sent)
   FROM app.growth_requests q JOIN public.seller_members m ON m.seller_id=q.seller AND m.user_id=q.author
   WHERE q.seller=sid AND q.coach=uid AND m.role='owner' AND m.status='active' AND NOT q.revoked AND q.reply IS NULL),'[]');
 END IF;
 IF r IS DISTINCT FROM 'owner' OR sid IS NULL OR uid IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 SELECT jsonb_build_object('revision',revision,'active',active,'profile',profile) INTO base FROM app.growth_journal WHERE seller=sid AND author=uid;
 base:=coalesce(base,'{"revision":0,"profile":{}}');
 IF p_mode='brief' THEN RETURN base; END IF;
 RETURN base || jsonb_build_object(
 'outcomeHistory',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'started',entry->'started','due',entry->'due','closed',entry->'closed',
   'target',entry->'target','done',entry->'done','metric',entry->'metric',
   'threshold',entry->'threshold','minuteValue',entry->'minuteValue',
   'initial',entry->'initial','portfolio',entry->'portfolio','forecastRecord',entry->'forecastRecord',
   'review',jsonb_build_object('result',jsonb_build_object('pace',jsonb_build_object(
      'choiceVersion',entry#>'{review,result,pace,choiceVersion}', 'start',entry#>'{review,result,pace,start}','end',entry#>'{review,result,pace,end}',
      'target',entry#>'{review,result,pace,target}','profitGoal',entry#>'{review,result,pace,profitGoal}')),
      'decision',entry#>'{review,decision}','outcome',entry#>'{review,outcome}',
      'resourceDays',entry#>'{review,resourceDays}',
      'actualMinutes',entry#>'{review,actualMinutes}','extraCost',entry#>'{review,extraCost}',
      'components',entry#>'{review,components}','observation',entry#>'{review,observation}',
      'campaign',entry#>'{review,campaign}','impact',entry#>'{review,impact}',
      'finalDay',entry#>'{review,finalDay}','disrupted',entry#>'{review,disrupted}'))
    ORDER BY revision DESC) FROM app.growth_history
    WHERE seller=sid AND author=uid AND (entry ? 'forecastRecord' OR entry ? 'portfolio' OR entry ? 'assignment')
    AND entry->>'closed' >= to_char((now() AT TIME ZONE app.business_tz())::date-179,'YYYY-MM-DD')),'[]'),
 'history', coalesce((SELECT jsonb_agg(h.entry ORDER BY h.revision DESC) FROM
 (SELECT revision,entry FROM app.growth_history WHERE seller=sid AND author=uid ORDER BY revision DESC LIMIT 40) h),'[]'),
 'coaches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',t.user_id,'name',t.label)) FROM app.kimia_team t
 JOIN app.kimia_assignments a ON a.person=t.user_id AND a.store=sid WHERE app.growth_eligible(sid,t.user_id)),'[]'),
 'requests',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.sent DESC) FROM (
 SELECT q.id,t.label AS name,q.question,q.sent,q.reply,q.revoked FROM app.growth_requests q LEFT JOIN app.kimia_team t ON q.coach=t.user_id
 WHERE q.seller=sid AND q.author=uid ORDER BY q.revoked,q.reply IS NOT NULL,q.sent DESC LIMIT 30) x),'[]'));
END $$;



-- +migrate Down


CREATE OR REPLACE FUNCTION public.growth_read(p_mode text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); uid uuid:=app.current_user_id(); r text:=app.claimed_membership_role(); base jsonb;
BEGIN
 IF r='support' AND p_mode='inbox' AND sid IS NOT NULL THEN
   IF NOT app.growth_eligible(sid,uid) THEN RETURN NULL; END IF;
   RETURN coalesce((SELECT jsonb_agg(jsonb_build_object('id',q.id,'question',q.question,'sent',q.sent) ORDER BY q.sent)
   FROM app.growth_requests q JOIN public.seller_members m ON m.seller_id=q.seller AND m.user_id=q.author
   WHERE q.seller=sid AND q.coach=uid AND m.role='owner' AND m.status='active' AND NOT q.revoked AND q.reply IS NULL),'[]');
 END IF;
 IF r IS DISTINCT FROM 'owner' OR sid IS NULL OR uid IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 SELECT jsonb_build_object('revision',revision,'active',active,'profile',profile) INTO base FROM app.growth_journal WHERE seller=sid AND author=uid;
 base:=coalesce(base,'{"revision":0,"profile":{}}');
 IF p_mode='brief' THEN RETURN base; END IF;
 RETURN base || jsonb_build_object(
 'outcomeHistory',coalesce((SELECT jsonb_agg(jsonb_build_object(
   'started',entry->'started','due',entry->'due','closed',entry->'closed',
   'target',entry->'target','done',entry->'done','metric',entry->'metric',
   'threshold',entry->'threshold','minuteValue',entry->'minuteValue',
   'initial',entry->'initial','portfolio',entry->'portfolio','forecastRecord',entry->'forecastRecord',
   'review',jsonb_build_object('result',jsonb_build_object('pace',jsonb_build_object(
      'start',entry#>'{review,result,pace,start}','end',entry#>'{review,result,pace,end}',
      'target',entry#>'{review,result,pace,target}','profitGoal',entry#>'{review,result,pace,profitGoal}')),
      'decision',entry#>'{review,decision}','outcome',entry#>'{review,outcome}',
      'resourceDays',entry#>'{review,resourceDays}',
      'actualMinutes',entry#>'{review,actualMinutes}','extraCost',entry#>'{review,extraCost}',
      'components',entry#>'{review,components}','observation',entry#>'{review,observation}',
      'campaign',entry#>'{review,campaign}','impact',entry#>'{review,impact}',
      'finalDay',entry#>'{review,finalDay}','disrupted',entry#>'{review,disrupted}'))
    ORDER BY revision DESC) FROM app.growth_history
    WHERE seller=sid AND author=uid AND (entry ? 'forecastRecord' OR entry ? 'portfolio' OR entry ? 'assignment')
    AND entry->>'closed' >= to_char((now() AT TIME ZONE app.business_tz())::date-179,'YYYY-MM-DD')),'[]'),
 'history', coalesce((SELECT jsonb_agg(h.entry ORDER BY h.revision DESC) FROM
 (SELECT revision,entry FROM app.growth_history WHERE seller=sid AND author=uid ORDER BY revision DESC LIMIT 40) h),'[]'),
 'coaches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',t.user_id,'name',t.label)) FROM app.kimia_team t
 JOIN app.kimia_assignments a ON a.person=t.user_id AND a.store=sid WHERE app.growth_eligible(sid,t.user_id)),'[]'),
 'requests',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.sent DESC) FROM (
 SELECT q.id,t.label AS name,q.question,q.sent,q.reply,q.revoked FROM app.growth_requests q LEFT JOIN app.kimia_team t ON q.coach=t.user_id
 WHERE q.seller=sid AND q.author=uid ORDER BY q.revoked,q.reply IS NOT NULL,q.sent DESC LIMIT 30) x),'[]'));
END $$;



DO $$ BEGIN IF EXISTS(SELECT FROM app.goal_choices) THEN RAISE EXCEPTION 'Archive goal choices before rollback'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.support_portfolio(p_as_of date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE uid uuid:=app.current_user_id(); lvl text:=public.support_role_live(); global_view boolean:=coalesce(lvl IN ('admin','lead'),false); today date:=(now() AT TIME ZONE app.business_tz())::date;
BEGIN
 IF uid IS NULL OR p_as_of IS NULL OR p_as_of>today OR (NOT global_view AND app.claimed_membership_role() IS DISTINCT FROM 'support') THEN
 RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object(
 'id',s.id,'name',s.name,'current',coalesce(s.id=app.current_seller_id(),false),
 'goalVisible',acl.goal_ok,'tasksVisible',acl.tasks_ok,'billingVisible',acl.billing_ok,
 'target',g.target,'actual',r.actual,'pace',g.pace,'end',g.month_end,'horizon',g.horizon_months,
 'remainingDays',CASE WHEN g.month_end IS NOT NULL THEN greatest(0,g.month_end-p_as_of) END,
 'subscriptionState',CASE WHEN acl.billing_ok THEN sub.j->>'state' END,
 'subscriptionDays',CASE WHEN acl.billing_ok THEN ((sub.j->>'ends_at')::timestamptz AT TIME ZONE app.business_tz())::date-today END,
 'recent',r.recent,'prior',r.prior,
 'pending',sg.pending,'executed',sg.executed,'lastSale',r.last_sale,
 'agents',coalesce(a.members,'[]'::jsonb),'openCases',c.n,
 'followups',CASE WHEN acl.tasks_ok THEN coalesce(f.items,'[]'::jsonb) ELSE '[]'::jsonb END,
 'due',CASE WHEN acl.tasks_ok THEN f.due END,
 'followupCount',CASE WHEN acl.tasks_ok THEN f.open_n END,
 'lastFollowup',CASE WHEN acl.tasks_ok THEN f.last_done END
 ) ORDER BY s.name,s.id)
 FROM public.sellers s
 LEFT JOIN public.seller_members mine ON mine.seller_id=s.id AND mine.user_id=uid AND mine.status='active' AND mine.role='support'
 CROSS JOIN LATERAL (SELECT global_view OR NOT (coalesce(mine.support_blocks,'{}') && ARRAY['goal','reports','finance','sales']) AS goal_ok,
 global_view OR NOT 'tasks'=ANY(coalesce(mine.support_blocks,'{}')) AS tasks_ok,
 global_view OR NOT 'activation'=ANY(coalesce(mine.support_blocks,'{}')) AS billing_ok,
 global_view OR NOT (coalesce(mine.support_blocks,'{}') && ARRAY['marketing','reports']) AS suggestions_ok) acl
 LEFT JOIN LATERAL (SELECT rg.target,rg.month_end,rg.month_start,rg.horizon_months,
  100.0*(p_as_of-rg.month_start+1)/(rg.month_end-rg.month_start+1) AS pace
 FROM public.revenue_goals rg WHERE acl.goal_ok AND rg.seller_id=s.id AND p_as_of BETWEEN rg.month_start AND rg.month_end
 ORDER BY rg.updated_at DESC,rg.horizon_months,rg.month_start DESC LIMIT 1) g ON true
 LEFT JOIN LATERAL (SELECT CASE WHEN g.target IS NOT NULL THEN coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE i.purchased_at>=app.day_start(g.month_start)),0) END AS actual,
 coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE i.purchased_at>=app.day_start(p_as_of-7) AND i.purchased_at<app.day_start(p_as_of)),0) AS recent,
 coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE i.purchased_at>=app.day_start(p_as_of-14) AND i.purchased_at<app.day_start(p_as_of-7)),0) AS prior,
 max(i.purchased_at) AS last_sale
 FROM public.v_valid_invoices i WHERE acl.goal_ok AND i.seller_id=s.id AND i.status='completed' AND i.purchased_at<app.day_start(p_as_of+1)
 AND i.purchased_at>=app.day_start(least(coalesce(g.month_start,p_as_of-14),p_as_of-14)) HAVING acl.goal_ok) r ON true
 LEFT JOIN LATERAL (SELECT app.subscription_state(s.id) j WHERE acl.billing_ok) sub ON true
 LEFT JOIN LATERAL (SELECT count(*) FILTER(WHERE status='pending_approval' AND (expires_at IS NULL OR expires_at>now())) pending,
 count(*) FILTER(WHERE status='executed' AND created_at>=now()-interval '30 days') executed
 FROM public.smart_suggestions WHERE seller_id=s.id AND acl.suggestions_ok HAVING acl.suggestions_ok) sg ON true
 LEFT JOIN LATERAL (SELECT jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(t.label,nullif(m.display_name,''),left(m.user_id::text,8)),
 'supervisor',t.supervisor_id,'supervisorName',coalesce(l.label,CASE WHEN t.supervisor_id IS NOT NULL THEN left(t.supervisor_id::text,8) ELSE 'مستقیم / بدون سرپرست' END),
 'last',logs.last,'todayDone',logs.today_n,'weekDone',logs.week_n,'weekMinutes',logs.minutes,'idle',acl.tasks_ok AND coalesce(logs.last,m.created_at)<now()-interval '7 days') ORDER BY m.user_id) members
 FROM public.seller_members m LEFT JOIN app.kimia_team t ON t.user_id=m.user_id LEFT JOIN app.kimia_team l ON l.user_id=t.supervisor_id
 LEFT JOIN LATERAL (SELECT max(done_at) last,count(*) FILTER(WHERE done_at>=app.day_start(today) AND done_at<app.day_start(today+1)) today_n,
 count(*) FILTER(WHERE done_at>=app.day_start(today-6)) week_n,coalesce(sum(minutes) FILTER(WHERE done_at>=app.day_start(today-6)),0) minutes
 FROM public.support_task_log WHERE seller_id=s.id AND done_by=m.user_id AND acl.tasks_ok) logs ON true
 WHERE m.seller_id=s.id AND m.role='support' AND m.status='active' AND (global_view OR m.user_id=uid)) a ON true
 LEFT JOIN LATERAL (SELECT count(*) n FROM app.support_cases sc WHERE global_view AND sc.seller_id=s.id AND sc.state<>'resolved' AND sc.author<>uid AND sc.subject_user IS DISTINCT FROM uid HAVING global_view) c ON true
 LEFT JOIN LATERAL (SELECT count(*) FILTER(WHERE q.completed_at IS NULL AND q.due_date<=today) due,
 count(*) FILTER(WHERE q.completed_at IS NULL) open_n,max(q.completed_at) last_done,
 (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.completed_at NULLS FIRST,x.due_date,x.created_at DESC) FROM (
 SELECT z.id,z.agent_id,z.due_date,z.note,z.created_at,z.completed_at,z.result FROM app.support_followups z WHERE z.seller_id=s.id AND (global_view OR z.agent_id=uid) AND acl.tasks_ok
 ORDER BY z.completed_at NULLS FIRST,z.due_date,z.created_at DESC LIMIT 50) x) items
 FROM app.support_followups q JOIN public.seller_members fm ON fm.seller_id=q.seller_id AND fm.user_id=q.agent_id AND fm.status='active' AND fm.role='support'
 WHERE q.seller_id=s.id AND acl.tasks_ok AND (global_view OR q.agent_id=uid)) f ON true
 WHERE s.status='active' AND (global_view OR mine.user_id IS NOT NULL)), '[]'::jsonb);
END $$;
DROP FUNCTION public.choose_coaching_goal(int,date,date,bigint),public.coaching_goal();
DROP POLICY goal_choice_period ON public.revenue_goals;
REVOKE SELECT(seller_id,horizon_months,month_start,month_end) ON public.revenue_goals FROM app_definer;
DROP TABLE app.goal_choices;
