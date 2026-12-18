-- +migrate Up
-- Private reminders, never directly accessible to tenant roles.
CREATE TABLE app.support_followups (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 seller_id uuid NOT NULL REFERENCES public.sellers(id),
 agent_id uuid NOT NULL,
 due_date date NOT NULL,
 note text NOT NULL CHECK(length(btrim(note)) BETWEEN 3 AND 500),
 created_at timestamptz NOT NULL DEFAULT now(),
 completed_at timestamptz,
 result text CHECK(length(btrim(result)) BETWEEN 3 AND 500),
 CHECK ((completed_at IS NULL) = (result IS NULL))
);
ALTER TABLE app.support_followups ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.support_followups FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;
CREATE INDEX support_followups_agent_due ON app.support_followups(seller_id,agent_id,due_date) WHERE completed_at IS NULL;
CREATE INDEX support_followups_history ON app.support_followups(seller_id,agent_id,created_at DESC);

CREATE FUNCTION public.support_followup_change(p_op text,p_due date,p_note text,p_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); uid uuid:=app.current_user_id(); d date:=(now() AT TIME ZONE app.business_tz())::date; answer uuid;
BEGIN
 -- Membership is checked explicitly; a crafted store id or closed owner permission cannot pass.
 IF sid IS NULL OR uid IS NULL OR app.claimed_membership_role() IS DISTINCT FROM 'support' OR NOT EXISTS (
 SELECT FROM public.seller_members m WHERE m.seller_id=sid AND m.user_id=uid AND m.role='support' AND m.status='active' AND NOT 'tasks'=ANY(m.support_blocks)
 ) THEN RAISE EXCEPTION 'دسترسی به پیگیری این فروشگاه ندارید' USING ERRCODE='42501'; END IF;
 IF p_note IS NULL OR length(btrim(p_note)) NOT BETWEEN 3 AND 500 THEN RAISE EXCEPTION 'شرح پیگیری را وارد کنید' USING ERRCODE='22023'; END IF;
 IF p_op='add' AND p_due BETWEEN d AND d+365 THEN
   INSERT INTO app.support_followups(seller_id,agent_id,due_date,note) VALUES(sid,uid,p_due,btrim(p_note)) RETURNING id INTO answer;
 ELSIF p_op='complete' AND p_id IS NOT NULL THEN
   UPDATE app.support_followups SET completed_at=now(),result=btrim(p_note)
   WHERE id=p_id AND seller_id=sid AND agent_id=uid AND completed_at IS NULL RETURNING id INTO answer;
 ELSE RAISE EXCEPTION 'عملیات یا تاریخ نامعتبر است' USING ERRCODE='22023'; END IF;
 IF answer IS NULL THEN RAISE EXCEPTION 'پیگیری باز متعلق به شما نیست' USING ERRCODE='42501'; END IF;
 PERFORM app.audit_append(sid,'support.followup_'||p_op,'support_followup',answer,NULL,jsonb_build_object('agent',uid));
 RETURN answer;
END $$;

-- The existing global monitoring entitlement is preserved for both supervisor and app manager.
-- An ordinary supporter receives only their own active memberships, with sensitive groups suppressed.
CREATE FUNCTION public.support_portfolio(p_as_of date) RETURNS jsonb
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
REVOKE ALL ON FUNCTION public.support_portfolio(date),public.support_followup_change(text,date,text,uuid) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.support_portfolio(date),public.support_followup_change(text,date,text,uuid) TO authenticated;
-- +migrate Down
-- Preserve follow-up records on downgrade; intentional backup/restore only.
DO $$ BEGIN RAISE EXCEPTION 'Back up support followups before an intentional rollback'; END $$;
