BEGIN;
-- +migrate Up
SET LOCAL lock_timeout='5s';
CREATE TABLE IF NOT EXISTS app.kimia_team(
 user_id uuid PRIMARY KEY, label text NOT NULL CHECK(length(btrim(label)) BETWEEN 2 AND 80),
 phone text UNIQUE, email text UNIQUE, CHECK(phone IS NOT NULL OR email IS NOT NULL), kind text NOT NULL CHECK(kind IN ('lead','agent')),
 enabled boolean NOT NULL DEFAULT true, created_at timestamptz NOT NULL DEFAULT now(),
 created_by uuid NOT NULL);
CREATE TABLE IF NOT EXISTS app.kimia_assignments(
 person uuid REFERENCES app.kimia_team(user_id), store uuid REFERENCES public.sellers(id) ON DELETE CASCADE,
 assigned boolean NOT NULL DEFAULT true, paused boolean NOT NULL DEFAULT false, PRIMARY KEY(person,store));
ALTER TABLE app.kimia_team ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.kimia_assignments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.kimia_team,app.kimia_assignments FROM PUBLIC,authenticated,anon,app_definer;

-- No browser role can bootstrap an operator. Use an isolated local identity
-- or an existing confirmed Supabase identity selected by its exact UUID.
CREATE OR REPLACE FUNCTION app.kimia_identity(mobile text, external_id uuid, mail text) RETURNS uuid
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE person uuid;
BEGIN
 mobile:=app.normalize_phone(mobile);
 mail:=nullif(lower(btrim(mail)),'');
 IF mobile IS NULL AND mail IS NULL OR mail IS NOT NULL AND (length(mail)>254 OR mail !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]{2,}$') THEN
   RAISE EXCEPTION 'موبایل یا ایمیل معتبر لازم است' USING ERRCODE='22023';
 END IF;
 IF external_id IS NULL THEN
   -- Do not silently link an existing identifier or inherit sessions from a prior account.
   INSERT INTO public.local_users(phone,email) VALUES(mobile,mail) RETURNING id INTO person;
 ELSE
   IF to_regclass('auth.users') IS NULL THEN RAISE EXCEPTION 'حساب Supabase یافت نشد'; END IF;
   EXECUTE 'SELECT id FROM auth.users WHERE id=$1 AND deleted_at IS NULL
      AND ($2 IS NULL OR (phone_confirmed_at IS NOT NULL AND app.normalize_phone(phone)=$2))
      AND ($3 IS NULL OR (email_confirmed_at IS NOT NULL AND lower(email)=$3))'
     INTO person USING external_id,mobile,mail;
 END IF;
 IF person IS NULL OR EXISTS(SELECT FROM public.local_signups WHERE user_id=person)
   OR EXISTS(SELECT FROM public.seller_members WHERE user_id=person)
   OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
   OR EXISTS(SELECT FROM app.support_leads WHERE user_id=person) THEN
   RAISE EXCEPTION 'یک حساب مستقل و تأییدشده بدون عضویت فروشگاه انتخاب کنید' USING ERRCODE='22023';
 END IF;
 RETURN person;
EXCEPTION WHEN unique_violation THEN
 RAISE EXCEPTION 'این موبایل یا ایمیل قبلاً ثبت شده است. شناسهٔ مستقل تیم را وارد کنید' USING ERRCODE='22023';
END $$;
REVOKE ALL ON FUNCTION app.kimia_identity(text,uuid,text) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION app.kimia_first_admin(mobile text, external_id uuid DEFAULT NULL, mail text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE person uuid;
BEGIN
 LOCK TABLE public.platform_operators IN SHARE ROW EXCLUSIVE MODE;
 IF EXISTS(SELECT FROM public.platform_operators) THEN RAISE EXCEPTION 'مدیر قبلاً تعریف شده است'; END IF;
 person:=app.kimia_identity(mobile,external_id,mail);
 IF EXISTS(SELECT FROM app.kimia_team WHERE user_id=person) THEN RAISE EXCEPTION 'حساب تکراری است'; END IF;
 INSERT INTO public.platform_operators(user_id) VALUES(person);
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(person,'team.bootstrap','{}');
 RETURN person;
END $$;
REVOKE ALL ON FUNCTION app.kimia_first_admin(text,uuid,text) FROM PUBLIC,anon,authenticated;

-- Public store signup must not attach an alternate login to a privileged phone.
CREATE OR REPLACE FUNCTION app.kimia_identity_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE person uuid;
BEGIN
 IF TG_TABLE_NAME='local_users' THEN
   IF NEW.phone IS NOT DISTINCT FROM OLD.phone AND NEW.email IS NOT DISTINCT FROM OLD.email THEN RETURN NEW; END IF;
   person:=OLD.id;
 ELSE person:=NEW.user_id; END IF;
 IF EXISTS(SELECT FROM app.kimia_team WHERE user_id=person) OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
   OR EXISTS(SELECT FROM app.support_leads WHERE user_id=person) THEN
   IF TG_TABLE_NAME='local_signups' THEN RETURN NULL; END IF;
   RAISE EXCEPTION 'شناسه ورود تیم قابل تغییر نیست' USING ERRCODE='42501';
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.kimia_identity_guard() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE TRIGGER kimia_login_guard BEFORE UPDATE OF phone,email ON public.local_users FOR EACH ROW EXECUTE FUNCTION app.kimia_identity_guard();
CREATE OR REPLACE TRIGGER kimia_signup_guard BEFORE INSERT OR UPDATE ON public.local_signups FOR EACH ROW EXECUTE FUNCTION app.kimia_identity_guard();

CREATE OR REPLACE FUNCTION app.kimia_member_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='active' AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=NEW.user_id)
   AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=NEW.user_id) THEN
   RAISE EXCEPTION 'حساب مستقل مدیر را نمی‌توان عضو فروشگاه کرد' USING ERRCODE='42501';
 END IF;
 IF NEW.status='active' AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=NEW.user_id)
   AND (NEW.role<>'support' OR NOT EXISTS(
     SELECT FROM app.kimia_team t JOIN app.kimia_assignments a ON a.person=t.user_id
      WHERE t.user_id=NEW.user_id AND t.enabled AND t.kind='agent' AND a.store=NEW.seller_id AND a.assigned AND NOT a.paused
   )) THEN RAISE EXCEPTION 'تخصیص فعال پشتیبان لازم است' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.kimia_member_guard() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE TRIGGER kimia_member_guard BEFORE INSERT OR UPDATE OF role,status ON public.seller_members FOR EACH ROW EXECUTE FUNCTION app.kimia_member_guard();

-- NULL is a direct report to the app manager. Only backfill on the first install:
-- running the installer again must not undo an explicit transfer to the manager.
DO $teams$
BEGIN
 IF NOT EXISTS (SELECT FROM pg_catalog.pg_attribute WHERE attrelid='app.kimia_team'::regclass
                AND attname='supervisor_id' AND NOT attisdropped) THEN
   ALTER TABLE app.kimia_team ADD COLUMN supervisor_id uuid
     CHECK (supervisor_id IS NULL OR (kind='agent' AND supervisor_id<>user_id));
   UPDATE app.kimia_team t SET supervisor_id=t.created_by
    WHERE t.kind='agent' AND NOT EXISTS(SELECT FROM public.platform_operators o WHERE o.user_id=t.created_by)
      AND (EXISTS(SELECT FROM app.kimia_team h WHERE h.user_id=t.created_by AND h.kind='lead')
           OR EXISTS(SELECT FROM app.support_leads l WHERE l.user_id=t.created_by));
 END IF;
END
$teams$;
CREATE INDEX IF NOT EXISTS kimia_team_supervisor_idx ON app.kimia_team(supervisor_id);

CREATE OR REPLACE FUNCTION public.kimia_team_change(op text, p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=app.current_user_id(); lvl text:=public.support_role_live(); person uuid:=(p->>'person')::uuid;
 store_id uuid:=(p->>'store')::uuid; mobile text:=app.normalize_phone(p->>'phone'); k text:=p->>'kind';
 target_lead uuid:=nullif(p->>'supervisor','')::uuid;
 t app.kimia_team%ROWTYPE; a app.kimia_assignments%ROWTYPE;
BEGIN
 IF coalesce(lvl,'') NOT IN ('admin','lead') OR actor IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF lvl='lead' THEN
   IF op='transfer' OR (target_lead IS NOT NULL AND target_lead<>actor) THEN
     RAISE EXCEPTION 'انتقال پشتیبان فقط با مدیر اپ است' USING ERRCODE='42501';
   END IF;
   target_lead:=actor;
 END IF;
 IF op IN ('transfer','create') AND target_lead IS NOT NULL THEN
   PERFORM 1 FROM app.support_leads l WHERE l.user_id=target_lead FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION 'سرپرست فعال انتخاب کنید' USING ERRCODE='22023'; END IF;
 END IF;
 IF op='create' THEN
   IF k IS NULL OR k NOT IN ('agent','lead') OR (k='lead' AND lvl<>'admin') THEN RAISE EXCEPTION 'فقط مدیر می‌تواند سرپرست ایجاد کند' USING ERRCODE='42501'; END IF;
   IF coalesce(length(btrim(p->>'name')),0) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام معتبر وارد کنید' USING ERRCODE='22023'; END IF;
   IF k='lead' AND target_lead IS NOT NULL THEN RAISE EXCEPTION 'سرپرست مستقیماً زیر نظر مدیر است' USING ERRCODE='22023'; END IF;
   person:=app.kimia_identity(mobile,(p->>'external')::uuid,p->>'email');
   INSERT INTO app.kimia_team(user_id,label,phone,email,kind,created_by,supervisor_id) VALUES(person,btrim(p->>'name'),mobile,nullif(lower(btrim(p->>'email')),''),k,actor,target_lead);
   IF k='lead' THEN INSERT INTO app.support_leads(user_id,appointed_by) VALUES(person,actor); END IF;
 ELSE
   SELECT * INTO t FROM app.kimia_team WHERE user_id=person FOR UPDATE;
   IF NOT FOUND OR person=actor OR (lvl='lead' AND (t.kind<>'agent' OR t.supervisor_id IS DISTINCT FROM actor)) OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
     THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='transfer' AND lvl='admin' AND t.kind='agent' THEN
     UPDATE app.kimia_team SET supervisor_id=target_lead WHERE user_id=person;
   ELSIF op IN ('pause','resume') THEN
     IF t.enabled=(op='resume') THEN RETURN person; END IF;
     UPDATE app.kimia_team SET enabled=(op='resume') WHERE user_id=person;
     IF op='pause' THEN
       DELETE FROM app.support_leads WHERE user_id=person;
       UPDATE app.kimia_assignments x SET paused=true WHERE x.person=t.user_id AND assigned AND EXISTS(
         SELECT FROM public.seller_members m WHERE m.user_id=t.user_id AND m.seller_id=x.store AND m.status='active' AND m.role='support');
       UPDATE public.seller_members SET status='revoked' WHERE user_id=person AND role='support' AND status='active';
       UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=person AND revoked_at IS NULL;
       UPDATE public.local_login_codes SET consumed_at=now() WHERE user_id=person AND consumed_at IS NULL;
     ELSIF t.kind='lead' THEN
       INSERT INTO app.support_leads(user_id,appointed_by) VALUES(person,actor);
     ELSE
       WITH restored AS (UPDATE app.kimia_assignments x SET paused=false WHERE x.person=t.user_id AND assigned AND paused RETURNING store)
       UPDATE public.seller_members SET status='active' WHERE user_id=person AND role='support' AND seller_id IN (SELECT store FROM restored);
     END IF;
   ELSIF op IN ('assign','detach') AND t.kind='agent' AND t.enabled THEN
     IF NOT EXISTS(SELECT FROM public.sellers WHERE id=store_id AND status='active') THEN RAISE EXCEPTION 'فروشگاه فعال نیست'; END IF;
     SELECT * INTO a FROM app.kimia_assignments x WHERE x.person=t.user_id AND store=store_id;
     IF op='assign' THEN
       IF EXISTS(SELECT FROM public.seller_members m WHERE m.user_id=person AND m.seller_id=store_id AND
         (m.role<>'support' OR (m.status='revoked' AND a.assigned IS DISTINCT FROM false))) THEN
         RAISE EXCEPTION 'عضویت مسدود است. ابتدا مالک فروشگاه باید آن را فعال کند' USING ERRCODE='42501'; END IF;
       INSERT INTO app.kimia_assignments VALUES(person,store_id,true,false)
         ON CONFLICT ON CONSTRAINT kimia_assignments_pkey DO UPDATE SET assigned=true, paused=false;
       INSERT INTO public.seller_members(user_id,seller_id,role,display_name) VALUES(person,store_id,'support',t.label)
         ON CONFLICT ON CONSTRAINT seller_members_seller_user_key DO UPDATE SET status='active' WHERE seller_members.role='support';
     ELSE
       UPDATE public.seller_members SET status='revoked',is_default=false WHERE user_id=person AND seller_id=store_id AND role='support' AND status='active';
       IF NOT FOUND THEN RAISE EXCEPTION 'عضویت فعال نیست'; END IF;
       UPDATE app.kimia_assignments x SET assigned=false,paused=false WHERE x.person=t.user_id AND store=store_id;
     END IF;
   ELSE RAISE EXCEPTION 'عملیات مجاز نیست' USING ERRCODE='42501'; END IF;
 END IF;
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(actor,'team.'||op,jsonb_build_object('person',person,'store',store_id,
   'from_supervisor',t.supervisor_id,'to_supervisor',CASE WHEN op IN ('create','transfer') THEN target_lead ELSE t.supervisor_id END));
 RETURN person;
END $$;
REVOKE ALL ON FUNCTION public.kimia_team_change(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.kimia_team_change(text,jsonb) TO authenticated;

CREATE OR REPLACE FUNCTION public.kimia_team_board() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lvl text:=public.support_role_live(); board jsonb;
BEGIN
 IF coalesce(lvl,'') NOT IN ('admin','lead') THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 SELECT jsonb_build_object('role',lvl,'hierarchy',true,
 'leads',CASE WHEN lvl='admin' THEN (SELECT jsonb_agg(jsonb_build_object('id',h.id,'name',h.label,'enabled',l.user_id IS NOT NULL) ORDER BY h.label,h.id)
   FROM (SELECT user_id id,label FROM app.kimia_team WHERE kind='lead'
     UNION ALL SELECT x.id,'سرپرست · '||left(x.id::text,8)
       FROM (SELECT user_id id FROM app.support_leads UNION SELECT supervisor_id FROM app.kimia_team WHERE supervisor_id IS NOT NULL) x
       WHERE NOT EXISTS(SELECT FROM app.kimia_team t WHERE t.user_id=x.id)) h
   LEFT JOIN app.support_leads l ON l.user_id=h.id) END,
 'stores',(SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) ORDER BY s.name) FROM public.sellers s WHERE s.status='active'),
 'people',(SELECT jsonb_agg(jsonb_build_object('id',t.user_id,'name',t.label,'phone',t.phone,'email',t.email,'kind',t.kind,'supervisor',t.supervisor_id,'enabled',t.enabled,
 'last',t.last_login,'tasks',(SELECT count(*) FROM public.support_task_log WHERE done_by=t.user_id AND done_at>=now()-interval '30 days'),
 'stores',(SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'active',m.status='active','paused',a.paused) ORDER BY s.name)
 FROM app.kimia_assignments a JOIN public.sellers s ON s.id=a.store JOIN public.seller_members m ON m.seller_id=a.store AND m.user_id=a.person
 WHERE a.person=t.user_id AND a.assigned)) ORDER BY t.created_at DESC) FROM app.kimia_team t WHERE lvl='admin' OR (t.kind='agent' AND t.supervisor_id=app.current_user_id())),
 'events',(SELECT jsonb_agg(e ORDER BY e.at DESC) FROM (
 SELECT a.at,a.action,t.label,coalesce(u.label,'مدیر اپ') actor,s.name store,
 CASE WHEN a.action='team.transfer' THEN coalesce(dest.label, left(a.detail->>'to_supervisor',8),'مدیر اپ') END destination FROM public.operator_audit a
 JOIN app.kimia_team t ON t.user_id::text=a.detail->>'person'
 LEFT JOIN app.kimia_team u ON u.user_id=a.user_id LEFT JOIN public.sellers s ON s.id::text=a.detail->>'store'
 LEFT JOIN app.kimia_team dest ON dest.user_id::text=a.detail->>'to_supervisor'
 WHERE a.action LIKE 'team.%' AND (lvl='admin' OR (t.kind='agent' AND t.supervisor_id=app.current_user_id())) ORDER BY a.at DESC LIMIT 25) e)) INTO board;
 RETURN board;
END $$;
ALTER TABLE app.kimia_team ADD COLUMN IF NOT EXISTS last_login timestamptz;
CREATE OR REPLACE FUNCTION public.kimia_team_login() RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 UPDATE app.kimia_team SET last_login=now() WHERE user_id=app.current_user_id() AND enabled
$$;
REVOKE ALL ON FUNCTION public.kimia_team_board(),public.kimia_team_login() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.kimia_team_board(),public.kimia_team_login() TO authenticated;
CREATE OR REPLACE FUNCTION public.custom_access_token_hook(event jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_claims jsonb := coalesce(event -> 'claims', '{}'::jsonb);
  v_user   uuid;
  m        record;
BEGIN
  BEGIN
    v_user := (event ->> 'user_id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    v_user := NULL;
  END;

  SELECT sm.seller_id, sm.role INTO m
  FROM public.seller_members sm
  JOIN public.sellers s ON s.id = sm.seller_id AND s.status = 'active'
  WHERE sm.user_id = v_user AND sm.status = 'active'
  ORDER BY sm.is_default DESC, sm.created_at
  LIMIT 1;

  v_claims:=v_claims-'kimia_team';
  IF FOUND THEN
    v_claims := v_claims || jsonb_build_object('seller_id', m.seller_id, 'seller_role', m.role);
  ELSE

    v_claims := v_claims - 'seller_id' - 'seller_role';
  END IF;

  IF NOT (v_claims ? 'seller_id') AND (
    EXISTS(SELECT FROM public.platform_operators WHERE user_id=v_user)
    OR EXISTS(SELECT FROM app.support_leads WHERE user_id=v_user)
    OR EXISTS(SELECT FROM app.kimia_team WHERE user_id=v_user AND enabled)) THEN
    v_claims:=v_claims||jsonb_build_object('kimia_team',true);
  END IF;
  RETURN jsonb_set(event, '{claims}', v_claims);
END
$$;

CREATE OR REPLACE FUNCTION public.support_role_live() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN app.current_seller_id() IS NULL AND (app.current_claims()->>'kimia_team') IS DISTINCT FROM 'true' THEN NULL
 WHEN app.is_operator() THEN 'admin'
 WHEN NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=app.current_seller_id() AND user_id=app.current_user_id() AND role='staff' AND pos_only) AND EXISTS(SELECT FROM app.support_leads WHERE user_id=app.current_user_id()) THEN 'lead'
 WHEN app.current_seller_role()='owner' THEN 'owner' END
$$;

CREATE OR REPLACE FUNCTION public.support_manage(op text,p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); uid uuid:=app.current_user_id(); level_name text:=public.support_role_live();
 person uuid:=(p->>'person')::uuid; cid uuid:=(p->>'id')::uuid; msg text:=btrim(p->>'message'); result uuid;
BEGIN
 IF op IN ('appoint','remove','phone') AND level_name='admin' THEN
   IF op IN ('appoint','remove') AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=person) THEN
     RAISE EXCEPTION 'از مدیریت تیم کیمیا استفاده کنید' USING ERRCODE='42501';
   END IF;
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
 IF sid IS NULL THEN
   INSERT INTO public.operator_audit(user_id,action,detail) VALUES(uid,'care.'||op,jsonb_build_object('person',result));
 ELSE
 PERFORM app.audit_append(sid,'care.'||op,'support',result,NULL,jsonb_build_object('by',uid));
 END IF;
 RETURN result;
END
$$;

CREATE OR REPLACE FUNCTION public.support_overview(monitor boolean) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); uid uuid:=app.current_user_id(); lvl text:=public.support_role_live(); today date:=(now() AT TIME ZONE app.business_tz())::date;
BEGIN
 IF monitor IS NULL OR (monitor AND coalesce(lvl,'') NOT IN ('admin','lead')) OR (NOT monitor AND app.current_seller_role() IS DISTINCT FROM 'owner') THEN
   RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 RETURN jsonb_build_object('role',lvl,'phone',(SELECT phone FROM app.support_contact),
 'scan',CASE WHEN monitor THEN (SELECT checked_at FROM app.support_scans ORDER BY bucket DESC LIMIT 1) END,
 'trend',CASE WHEN monitor THEN (SELECT jsonb_agg(to_jsonb(d) ORDER BY d.bucket DESC) FROM
 (SELECT DISTINCT ON ((bucket AT TIME ZONE app.business_tz())::date) bucket,unanswered,overdue,idle FROM app.support_scans
 WHERE bucket>now()-interval '7 days' ORDER BY (bucket AT TIME ZONE app.business_tz())::date DESC,bucket DESC) d) END,
 'leads',CASE WHEN monitor AND lvl='admin' THEN (SELECT jsonb_agg(user_id) FROM app.support_leads l WHERE NOT EXISTS(SELECT FROM app.kimia_team t WHERE t.user_id=l.user_id)) END,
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
COMMIT;
SELECT 'kimia_team_ok' AS installation_status;
