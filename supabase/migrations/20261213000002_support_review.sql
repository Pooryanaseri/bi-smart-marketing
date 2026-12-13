-- +migrate Up
ALTER TABLE public.seller_members ADD COLUMN support_blocks text[] NOT NULL DEFAULT '{}';
CREATE OR REPLACE FUNCTION app.new_support_permissions() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF NEW.role='support' AND (TG_OP='INSERT' OR OLD.role IS DISTINCT FROM 'support') THEN
   NEW.support_data:=true;
 END IF;
 RETURN NEW;
END
$$;
CREATE TRIGGER new_support_permissions BEFORE INSERT OR UPDATE OF role ON public.seller_members FOR EACH ROW EXECUTE FUNCTION app.new_support_permissions();
UPDATE public.seller_members m SET support_data=true WHERE role='support' AND NOT support_data
 AND NOT EXISTS (SELECT FROM public.audit_log a WHERE a.seller_id=m.seller_id AND a.entity_id=m.user_id AND a.action='team.support_data_off');

CREATE TABLE app.support_leads(user_id uuid PRIMARY KEY, appointed_by uuid NOT NULL, appointed_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE app.support_contact(singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton), phone text NOT NULL);
CREATE TABLE app.support_cases(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), seller_id uuid NOT NULL REFERENCES public.sellers(id),
 author uuid NOT NULL, subject_user uuid, body text NOT NULL CHECK(length(btrim(body)) BETWEEN 5 AND 2000),
 state text NOT NULL DEFAULT 'open' CHECK(state IN ('open','review','resolved')),
 created_at timestamptz NOT NULL DEFAULT now(), first_reply timestamptz, updated_at timestamptz NOT NULL DEFAULT now(),
 history jsonb NOT NULL DEFAULT '[]', score smallint CHECK(score BETWEEN 1 AND 5));
CREATE INDEX support_case_store ON app.support_cases(seller_id,created_at DESC);
CREATE INDEX support_activity_agent ON public.support_task_log(seller_id,done_by,done_at DESC);
ALTER TABLE app.support_leads ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.support_contact ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.support_cases ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.support_leads,app.support_cases,app.support_contact FROM PUBLIC,authenticated,anon,app_definer;

CREATE OR REPLACE FUNCTION app.support_may_enter_data() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id()
 AND m.user_id=app.current_user_id() AND m.status='active' AND m.role='support' AND m.support_data)
$$;

CREATE OR REPLACE FUNCTION public.support_role_live() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN app.current_seller_id() IS NULL THEN NULL
 WHEN app.is_operator() THEN 'admin'
 WHEN NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=app.current_seller_id() AND user_id=app.current_user_id() AND role='staff' AND pos_only) AND EXISTS(SELECT FROM app.support_leads WHERE user_id=app.current_user_id()) THEN 'lead'
 WHEN app.current_seller_role()='owner' THEN 'owner' END
$$;

CREATE OR REPLACE FUNCTION public.support_permissions(person uuid,blocked text[],entry boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller();
BEGIN
 PERFORM app.acc_require_owner();
 IF blocked IS NULL OR entry IS NULL OR array_position(blocked,NULL) IS NOT NULL OR NOT blocked <@
 ARRAY['today','goal','customers','sales','products','finance','tax','marketing','market','assistant','status','import','accounting','settings','activation','tasks','export','reports'] THEN RAISE EXCEPTION 'مجوز نامعتبر'; END IF;
 UPDATE public.seller_members SET support_blocks=blocked,support_data=entry
 WHERE seller_id=sid AND user_id=person AND role='support' AND status='active';
 IF NOT FOUND THEN RAISE EXCEPTION 'پشتیبان فعال نیست'; END IF;
 PERFORM app.audit_append(sid,'team.support_permissions','team',person,NULL,jsonb_build_object('blocked',blocked,'entry',entry));
END
$$;

CREATE OR REPLACE FUNCTION public.support_manage(op text,p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); uid uuid:=app.current_user_id(); level_name text:=public.support_role_live();
 person uuid:=(p->>'person')::uuid; cid uuid:=(p->>'id')::uuid; msg text:=btrim(p->>'message'); result uuid;
BEGIN
 IF op IN ('appoint','remove','phone') AND level_name='admin' THEN
   IF op='phone' THEN
     IF msg IS NULL OR msg !~ '^[+]?[0-9]{7,15}$' THEN RAISE EXCEPTION 'شماره تماس معتبر وارد کنید'; END IF;
     INSERT INTO app.support_contact(phone) VALUES(msg) ON CONFLICT(singleton) DO UPDATE SET phone=excluded.phone;
   ELSIF op='appoint' THEN
     IF person=uid OR NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=person AND status='active' AND NOT (role='staff' AND pos_only)) THEN RAISE EXCEPTION 'حساب فعال دیگری را انتخاب کنید'; END IF;
     INSERT INTO app.support_leads VALUES(person,uid,now()) ON CONFLICT DO NOTHING;
   ELSE DELETE FROM app.support_leads WHERE user_id=person; END IF;
   result:=person;
 ELSIF op='file' AND app.current_seller_role()='owner' THEN
   IF person IS NOT NULL AND NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=sid AND user_id=person AND role='support') THEN RAISE EXCEPTION 'پشتیبان متعلق به این فروشگاه نیست'; END IF;
   INSERT INTO app.support_cases(seller_id,author,subject_user,body) VALUES(sid,uid,person,msg) RETURNING id INTO result;
 ELSIF op IN ('review','resolved') AND level_name IN ('admin','lead') THEN
   IF msg IS NULL OR length(msg) NOT BETWEEN 3 AND 1500 THEN RAISE EXCEPTION 'پاسخ لازم است'; END IF;
   UPDATE app.support_cases SET state=op, updated_at=now(), first_reply=coalesce(first_reply,now()),
    history=history||jsonb_build_array(jsonb_build_object('role',level_name,'message',msg,'time',now(),'state',op))
    WHERE id=cid AND state<>'resolved' AND subject_user IS DISTINCT FROM uid AND author<>uid RETURNING id,seller_id INTO result,sid;
 ELSIF op='reopen' AND app.current_seller_role()='owner' THEN
   IF msg IS NULL OR length(msg) NOT BETWEEN 3 AND 1500 THEN RAISE EXCEPTION 'علت بازگشایی لازم است'; END IF;
   UPDATE app.support_cases SET state='open',updated_at=now(),score=NULL,
    history=history||jsonb_build_array(jsonb_build_object('role','owner','message',msg,'time',now(),'state','open'))
    WHERE seller_id=sid AND id=cid AND state='resolved' RETURNING id INTO result;
 ELSIF op='rate' AND app.current_seller_role()='owner' AND (p->>'score')::int BETWEEN 1 AND 5 THEN
   UPDATE app.support_cases SET score=(p->>'score')::int WHERE seller_id=sid AND id=cid AND state='resolved' AND score IS NULL RETURNING id INTO result;
 ELSE RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF result IS NULL AND op<>'phone' THEN RAISE EXCEPTION 'درخواست معتبر نیست' USING ERRCODE='42501'; END IF;
 PERFORM app.audit_append(sid,'care.'||op,'support',result,NULL,jsonb_build_object('by',uid));
 RETURN result;
END
$$;

CREATE TABLE app.support_scans(
 bucket timestamptz PRIMARY KEY, checked_at timestamptz NOT NULL DEFAULT now(),
 unanswered int NOT NULL, overdue int NOT NULL, idle int NOT NULL
);
ALTER TABLE app.support_scans ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.support_scans FROM PUBLIC,authenticated,anon,app_definer;
CREATE OR REPLACE FUNCTION public.support_scan() RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE hour_start timestamptz:=date_trunc('hour',now());
BEGIN
 IF EXISTS(SELECT FROM app.support_scans WHERE bucket=hour_start) THEN RETURN; END IF;
 INSERT INTO app.support_scans(bucket,unanswered,overdue,idle)
 SELECT hour_start,count(*) FILTER(WHERE state='open' AND updated_at<now()-interval '24 hours'),
 count(*) FILTER(WHERE state<>'resolved' AND created_at<now()-interval '72 hours'),
 (SELECT count(*) FROM public.seller_members m JOIN public.sellers s ON s.id=m.seller_id
 WHERE m.role='support' AND m.status='active' AND s.status='active' AND m.created_at<now()-interval '7 days'
 AND NOT EXISTS(SELECT FROM public.support_task_log t WHERE t.seller_id=m.seller_id AND t.done_by=m.user_id AND t.done_at>=now()-interval '7 days'))
 FROM app.support_cases ON CONFLICT DO NOTHING;
 DELETE FROM app.support_scans WHERE bucket<now()-interval '90 days';
END
$$;
REVOKE ALL ON FUNCTION public.support_scan() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.support_scan() TO app_worker;

CREATE OR REPLACE FUNCTION public.support_overview(monitor boolean) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); uid uuid:=app.current_user_id(); lvl text:=public.support_role_live(); today date:=(now() AT TIME ZONE app.business_tz())::date;
BEGIN
 IF monitor IS NULL OR (monitor AND coalesce(lvl,'') NOT IN ('admin','lead')) OR (NOT monitor AND app.current_seller_role() IS DISTINCT FROM 'owner') THEN
   RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 RETURN jsonb_build_object('role',lvl,'phone',(SELECT phone FROM app.support_contact),
 'scan',CASE WHEN monitor THEN (SELECT checked_at FROM app.support_scans ORDER BY bucket DESC LIMIT 1) END,
 'trend',CASE WHEN monitor THEN (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.bucket DESC) FROM
 (SELECT DISTINCT ON ((bucket AT TIME ZONE app.business_tz())::date) bucket,unanswered,overdue,idle FROM app.support_scans
 WHERE bucket>now()-interval '7 days' ORDER BY (bucket AT TIME ZONE app.business_tz())::date DESC,bucket DESC) d) END,
 'leads',CASE WHEN monitor AND lvl='admin' THEN (SELECT jsonb_agg(user_id) FROM app.support_leads) END,
 'cases',(SELECT jsonb_agg(jsonb_build_object('id',c.id,'store',s.name,'message',c.body,'state',c.state,'created',c.created_at,
 'agent',coalesce(nullif(m.display_name,''),left(c.subject_user::text,8)),'history',c.history,'score',c.score,
 'late',c.state='open' AND c.updated_at<now()-interval '24 hours',
 'hours',round(extract(epoch from c.first_reply-c.created_at)/3600,1),
 'stuck',c.state<>'resolved' AND c.created_at<now()-interval '72 hours') ORDER BY c.state='resolved',c.created_at)
 FROM app.support_cases c JOIN public.sellers s ON s.id=c.seller_id LEFT JOIN public.seller_members m ON m.seller_id=c.seller_id AND m.user_id=c.subject_user
 WHERE (monitor AND c.subject_user IS DISTINCT FROM uid AND c.author<>uid) OR (NOT monitor AND c.seller_id=sid)),
 'agents',(SELECT jsonb_agg(jsonb_build_object('id',m.user_id,'store',s.name,'seller',s.id,'name',coalesce(nullif(m.display_name,''),u.email,u.phone,left(m.user_id::text,8)),
 'tasks',t.n,'minutes',t.minutes,'last',t.last_at,'notes',t.notes,'idle',coalesce(t.last_at,m.created_at)<now()-interval '7 days',
 'pending',sg.pending,'executed',sg.executed,'recent',rev.recent,'prior',rev.prior,
 'target',g.target,'actual',g.actual,'pace',g.pace,'end',g.month_end,'open',c.n,'rating',c.rating,'rated',c.rated,
 'blocked',m.support_blocks,'entry',m.support_data) ORDER BY s.name,m.user_id)
 FROM public.seller_members m JOIN public.sellers s ON s.id=m.seller_id LEFT JOIN public.local_users u ON u.id=m.user_id
 CROSS JOIN LATERAL (SELECT count(*) FILTER(WHERE done_at>=now()-interval '7 days') n,
 coalesce(sum(minutes) FILTER(WHERE done_at>=now()-interval '7 days'),0) minutes,max(done_at) last_at,
 jsonb_agg(jsonb_build_object('key',task_key,'time',done_at,'note',note,'minutes',minutes) ORDER BY done_at DESC)
 FILTER(WHERE done_at>=now()-interval '30 days') notes FROM public.support_task_log WHERE seller_id=s.id AND done_by=m.user_id) t
 CROSS JOIN LATERAL (SELECT count(*) FILTER(WHERE state<>'resolved') n,round(avg(score),1) rating,count(score) rated
 FROM app.support_cases WHERE seller_id=s.id AND subject_user=m.user_id AND (NOT monitor OR (subject_user<>uid AND author<>uid))) c
 CROSS JOIN LATERAL (SELECT count(*) FILTER(WHERE status='pending_approval' AND (expires_at IS NULL OR expires_at>now())) pending,
 count(*) FILTER(WHERE status='executed' AND created_at>=now()-interval '30 days') executed
 FROM public.smart_suggestions WHERE seller_id=s.id) sg
 CROSS JOIN LATERAL (SELECT coalesce(sum(subtotal-discount_amount) FILTER(WHERE purchased_at>=app.day_start(today-7)),0) recent,
 coalesce(sum(subtotal-discount_amount) FILTER(WHERE purchased_at<app.day_start(today-7)),0) prior
 FROM public.v_valid_invoices WHERE seller_id=s.id AND status='completed' AND purchased_at>=app.day_start(today-14) AND purchased_at<app.day_start(today)) rev
 LEFT JOIN LATERAL (SELECT r.target,r.month_end,round(100.0*(today-r.month_start+1)/(r.month_end-r.month_start+1),1) pace,
 (SELECT coalesce(sum(i.subtotal-i.discount_amount),0) FROM public.v_valid_invoices i WHERE i.seller_id=s.id AND i.status='completed'
 AND i.purchased_at>=app.day_start(r.month_start) AND i.purchased_at<app.day_start(today+1)) actual
 FROM public.revenue_goals r WHERE r.seller_id=s.id AND today BETWEEN r.month_start AND r.month_end ORDER BY r.updated_at DESC LIMIT 1) g ON true
 WHERE m.status='active' AND m.role='support' AND (monitor OR m.seller_id=sid)));
END
$$;
REVOKE ALL ON FUNCTION public.support_overview(boolean),public.support_manage(text,jsonb),public.support_permissions(uuid,text[],boolean),public.support_role_live() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.support_overview(boolean),public.support_manage(text,jsonb),public.support_permissions(uuid,text[],boolean),public.support_role_live() TO authenticated;
CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  -- Only subscription creation and payment/term updates executed as the activation procedure's owner inside its guarded section.
  IF TG_TABLE_SCHEMA='public' AND ((TG_OP='UPDATE' AND TG_TABLE_NAME IN ('subscriptions','billing_payments')) OR (TG_OP='INSERT' AND TG_TABLE_NAME='subscriptions'))
     AND current_setting('app.activating_subscription',true)='on'
     AND current_user=pg_get_userbyid((SELECT proowner FROM pg_proc WHERE oid='public.support_activate_subscription(uuid)'::regprocedure))
  THEN RETURN NULL; END IF;
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

CREATE OR REPLACE FUNCTION public.support_activate_subscription(payment uuid)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); p public.billing_payments%ROWTYPE; term_end timestamptz; greatest_start timestamptz; previous_flag text:=current_setting('app.activating_subscription',true);
BEGIN
 IF EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND 'activation'=ANY(m.support_blocks)) OR app.current_seller_role() IS DISTINCT FROM 'support' OR NOT EXISTS
 (SELECT FROM public.my_support_stores() WHERE seller_id=sid) THEN
   RAISE EXCEPTION 'فعال‌سازی فقط برای پشتیبان همین فروشگاه مجاز است.' USING ERRCODE='42501';
 END IF;
 SELECT * INTO p FROM public.billing_payments WHERE id=payment AND seller_id=sid
 AND status='paid' AND kind='subscription' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'خرید تأییدشده پیدا نشد.'; END IF;
 IF NOT p.awaiting_activation THEN RETURN p.covers_until; END IF;
 PERFORM set_config('app.activating_subscription','on',true);
 -- Older stores may have no subscription row until the first paid activation.
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at) VALUES(sid,p.plan_key,now())
 ON CONFLICT(seller_id) DO NOTHING;
 SELECT greatest(now(),trial_ends_at,paid_until) INTO greatest_start FROM public.subscriptions WHERE seller_id=sid FOR UPDATE;
 UPDATE public.subscriptions SET plan_key=p.plan_key,updated_at=now(),
   paid_until=greatest_start+make_interval(months=>p.months)
 WHERE seller_id=sid RETURNING paid_until INTO term_end;
 IF NOT FOUND THEN RAISE EXCEPTION 'پرونده اشتراک فروشگاه پیدا نشد.'; END IF;
 UPDATE public.billing_payments SET awaiting_activation=false,
 covers_from=greatest_start, covers_until=term_end WHERE id=p.id;
 PERFORM set_config('app.activating_subscription',coalesce(previous_flag,''),true);
 PERFORM app.audit_append(sid,'billing.activated','billing_payment',p.id,NULL,
   jsonb_build_object('user',app.current_user_id(),'paid_until',term_end));
 RETURN term_end;
END $$;

CREATE OR REPLACE FUNCTION public.support_pending_subscriptions()
RETURNS TABLE(payment_id uuid, months integer, paid_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT p.id,p.months,p.paid_at FROM public.billing_payments p
 JOIN public.my_support_stores() s ON s.seller_id=p.seller_id
 WHERE p.seller_id=app.current_seller_id() AND app.current_seller_role()='support'
 AND NOT EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND 'activation'=ANY(m.support_blocks)) AND p.awaiting_activation ORDER BY p.paid_at,p.id
$$;

CREATE OR REPLACE FUNCTION public.support_task_done(p_key text, p_period date, p_minutes integer, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND 'tasks'=ANY(m.support_blocks)) OR NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش کار پشتیبانی ثبت می‌کنند.' USING ERRCODE = '42501'; END IF;
  IF p_key !~ '^[a-z_]{2,40}$' OR p_period IS NULL OR p_period > (now() AT TIME ZONE app.business_tz())::date + 7 THEN
    RAISE EXCEPTION 'کار نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_minutes IS NOT NULL AND p_minutes NOT BETWEEN 0 AND 600 THEN RAISE EXCEPTION 'دقیقه بین ۰ و ۶۰۰ باشد.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.support_task_log (seller_id, task_key, period, done_by, minutes, note)
  VALUES (v_seller, p_key, p_period, app.current_user_id(), p_minutes, nullif(left(btrim(coalesce(p_note, '')), 500), ''))
  ON CONFLICT (seller_id, task_key, period) DO NOTHING;
END
$function$;

CREATE OR REPLACE FUNCTION public.team_set_support_data(p_user uuid, p_on boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_tier text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اجازه پشتیبان را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  UPDATE public.seller_members SET support_data = p_on WHERE seller_id = v_seller AND user_id = p_user AND role = 'support';
  IF NOT FOUND THEN RAISE EXCEPTION 'این شخص پشتیبان این فروشگاه نیست.' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, CASE WHEN p_on THEN 'team.support_data_on' ELSE 'team.support_data_off' END, 'team', p_user, NULL, NULL);
END
$function$;

CREATE OR REPLACE FUNCTION public.team_support_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_tier text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  RETURN jsonb_build_object('tier_support', v_tier, 'data_allowed', true,
    'members', (SELECT coalesce(jsonb_object_agg(m.user_id, m.support_data), '{}') FROM public.seller_members m
                 WHERE m.seller_id = v_seller AND m.role = 'support'));
END
$function$;


GRANT UPDATE(support_blocks) ON public.seller_members TO app_definer;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.support_permissions(uuid,text[],boolean) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
-- +migrate Down
CREATE OR REPLACE FUNCTION app.guard_support_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
BEGIN
  -- Only UPDATE statements executed as the activation procedure's owner inside its guarded section.
  IF TG_OP='UPDATE' AND TG_TABLE_SCHEMA='public' AND TG_TABLE_NAME IN ('subscriptions','billing_payments')
     AND current_setting('app.activating_subscription',true)='on'
     AND current_user=pg_get_userbyid((SELECT proowner FROM pg_proc WHERE oid='public.support_activate_subscription(uuid)'::regprocedure))
  THEN RETURN NULL; END IF;
  IF app.current_seller_role() = 'support' AND TG_TABLE_NAME NOT IN ('goal_levers_cache', 'basket_stats_cache', 'support_task_log', 'seller_members', 'audit_log')
     AND NOT app.support_may_enter_data() THEN
    RAISE EXCEPTION 'پشتیبان این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

DROP TRIGGER new_support_permissions ON public.seller_members;
DROP FUNCTION app.new_support_permissions();
DROP FUNCTION public.support_scan();
DROP TABLE app.support_scans;
CREATE OR REPLACE FUNCTION public.support_activate_subscription(payment uuid)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); p public.billing_payments%ROWTYPE; term_end timestamptz; greatest_start timestamptz; previous_flag text:=current_setting('app.activating_subscription',true);
BEGIN
 IF app.current_seller_role() IS DISTINCT FROM 'support' OR NOT EXISTS
 (SELECT FROM public.my_support_stores() WHERE seller_id=sid) THEN
   RAISE EXCEPTION 'فعال‌سازی فقط برای پشتیبان همین فروشگاه مجاز است.' USING ERRCODE='42501';
 END IF;
 SELECT * INTO p FROM public.billing_payments WHERE id=payment AND seller_id=sid
 AND status='paid' AND kind='subscription' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'خرید تأییدشده پیدا نشد.'; END IF;
 IF NOT p.awaiting_activation THEN RETURN p.covers_until; END IF;
 SELECT greatest(now(),trial_ends_at,paid_until) INTO greatest_start FROM public.subscriptions WHERE seller_id=sid FOR UPDATE;
 PERFORM set_config('app.activating_subscription','on',true);
 UPDATE public.subscriptions SET plan_key=p.plan_key,updated_at=now(),
   paid_until=greatest_start+make_interval(months=>p.months)
 WHERE seller_id=sid RETURNING paid_until INTO term_end;
 IF NOT FOUND THEN RAISE EXCEPTION 'پرونده اشتراک فروشگاه پیدا نشد.'; END IF;
 UPDATE public.billing_payments SET awaiting_activation=false,
 covers_from=greatest_start, covers_until=term_end WHERE id=p.id;
 PERFORM set_config('app.activating_subscription',coalesce(previous_flag,''),true);
 PERFORM app.audit_append(sid,'billing.activated','billing_payment',p.id,NULL,
   jsonb_build_object('user',app.current_user_id(),'paid_until',term_end));
 RETURN term_end;
END $$;

CREATE OR REPLACE FUNCTION public.support_pending_subscriptions()
RETURNS TABLE(payment_id uuid, months integer, paid_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT p.id,p.months,p.paid_at FROM public.billing_payments p
 JOIN public.my_support_stores() s ON s.seller_id=p.seller_id
 WHERE p.seller_id=app.current_seller_id() AND app.current_seller_role()='support'
 AND p.awaiting_activation ORDER BY p.paid_at,p.id
$$;

CREATE OR REPLACE FUNCTION public.support_task_done(p_key text, p_period date, p_minutes integer, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش کار پشتیبانی ثبت می‌کنند.' USING ERRCODE = '42501'; END IF;
  IF p_key !~ '^[a-z_]{2,40}$' OR p_period IS NULL OR p_period > (now() AT TIME ZONE app.business_tz())::date + 7 THEN
    RAISE EXCEPTION 'کار نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_minutes IS NOT NULL AND p_minutes NOT BETWEEN 0 AND 600 THEN RAISE EXCEPTION 'دقیقه بین ۰ و ۶۰۰ باشد.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.support_task_log (seller_id, task_key, period, done_by, minutes, note)
  VALUES (v_seller, p_key, p_period, app.current_user_id(), p_minutes, nullif(left(btrim(coalesce(p_note, '')), 500), ''))
  ON CONFLICT (seller_id, task_key, period) DO NOTHING;
END
$function$;

CREATE OR REPLACE FUNCTION public.team_set_support_data(p_user uuid, p_on boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_tier text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اجازه پشتیبان را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  IF p_on AND v_tier IS NOT NULL AND v_tier NOT IN ('standard', 'dedicated') THEN
    RAISE EXCEPTION 'در سطح «پایه» پشتیبان ناظر است؛ برای ورود داده به سطح «همراه» بروید.' USING ERRCODE = '22023';
  END IF;
  UPDATE public.seller_members SET support_data = p_on WHERE seller_id = v_seller AND user_id = p_user AND role = 'support';
  IF NOT FOUND THEN RAISE EXCEPTION 'این شخص پشتیبان این فروشگاه نیست.' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, CASE WHEN p_on THEN 'team.support_data_on' ELSE 'team.support_data_off' END, 'team', p_user, NULL, NULL);
END
$function$;

CREATE OR REPLACE FUNCTION public.team_support_access()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_tier text;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  RETURN jsonb_build_object('tier_support', v_tier, 'data_allowed', v_tier IS NULL OR v_tier IN ('standard', 'dedicated'),
    'members', (SELECT coalesce(jsonb_object_agg(m.user_id, m.support_data), '{}') FROM public.seller_members m
                 WHERE m.seller_id = v_seller AND m.role = 'support'));
END
$function$;

CREATE OR REPLACE FUNCTION app.support_may_enter_data()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT coalesce((
    SELECT m.support_data
           AND coalesce((SELECT p.support IN ('standard', 'dedicated') FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key
                          WHERE s.seller_id = m.seller_id), true)          -- no subscription: a store the operator runs
      FROM public.seller_members m
     WHERE m.seller_id = nullif(app.current_claims() ->> 'seller_id', '')::uuid AND m.user_id = app.current_user_id()
       AND m.role = 'support' AND m.status = 'active'), false)
$function$;


DROP FUNCTION public.support_overview(boolean),public.support_manage(text,jsonb),public.support_permissions(uuid,text[],boolean);
DROP FUNCTION public.support_role_live();
DROP TABLE app.support_cases,app.support_contact,app.support_leads;
DROP INDEX public.support_activity_agent;
UPDATE public.seller_members m SET support_data=false WHERE m.role='support' AND NOT EXISTS(
 SELECT FROM public.audit_log a WHERE a.seller_id=m.seller_id AND a.entity_id=m.user_id AND a.action='team.support_data_on');
ALTER TABLE public.seller_members DROP COLUMN support_blocks;
