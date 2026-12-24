-- +migrate Up
-- Keep audit references and reserve identities. Removed people are not resumable.
ALTER TABLE app.kimia_team ADD COLUMN removed_at timestamptz,
 ADD CONSTRAINT removed_member_disabled CHECK(removed_at IS NULL OR NOT enabled);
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
   IF p->>'external' IS NULL THEN PERFORM app.password_provision(person,p->>'password_verifier'); END IF;
 ELSE
   SELECT * INTO t FROM app.kimia_team WHERE user_id=person FOR UPDATE;
   IF NOT FOUND OR t.removed_at IS NOT NULL OR person=actor OR (lvl='lead' AND (t.kind<>'agent' OR t.supervisor_id IS DISTINCT FROM actor)) OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
     THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='delete' THEN
     IF lvl IS DISTINCT FROM 'admin' OR (p->>'confirm') IS DISTINCT FROM person::text THEN
       RAISE EXCEPTION 'فقط مدیر اپ پس از تأیید می‌تواند عضو را حذف کند.' USING ERRCODE='42501';
     END IF;
     -- Lock supervisor appointments before moving reports, including paused agents.
     DELETE FROM app.support_leads WHERE user_id=person;
     IF t.kind='lead' THEN
       INSERT INTO public.operator_audit(user_id,action,detail)
       SELECT actor,'team.transfer',jsonb_build_object('person',m.user_id,'from_supervisor',person,'to_supervisor',NULL)
       FROM app.kimia_team m WHERE m.supervisor_id=person AND m.removed_at IS NULL;
       UPDATE app.kimia_team SET supervisor_id=NULL WHERE supervisor_id=person;
     END IF;
     UPDATE app.kimia_team SET enabled=false,removed_at=clock_timestamp(),supervisor_id=NULL WHERE user_id=person;
     UPDATE app.kimia_assignments x SET assigned=false,paused=false WHERE x.person=t.user_id;
     UPDATE public.seller_members SET status='revoked',is_default=false
       WHERE user_id=person AND role='support' AND (status='active' OR is_default);
     DELETE FROM app.growth_coaches g WHERE g.person=t.user_id;
     UPDATE app.growth_requests SET revoked=true WHERE coach=person AND NOT revoked;
     PERFORM 1 FROM public.local_users WHERE id=person FOR UPDATE;
     UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=person AND revoked_at IS NULL;
     UPDATE public.local_login_codes SET consumed_at=now() WHERE user_id=person AND consumed_at IS NULL;
     DELETE FROM app.password_credentials WHERE user_id=person;
   ELSIF op='transfer' AND lvl='admin' AND t.kind='agent' THEN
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

CREATE OR REPLACE FUNCTION public.kimia_team_board() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE lvl text:=public.support_role_live(); board jsonb;
BEGIN
 IF coalesce(lvl,'') NOT IN ('admin','lead') THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 SELECT jsonb_build_object('role',lvl,'hierarchy',true,
 'leads',CASE WHEN lvl='admin' THEN (SELECT jsonb_agg(jsonb_build_object('id',h.id,'name',h.label,'enabled',l.user_id IS NOT NULL) ORDER BY h.label,h.id)
   FROM (SELECT user_id id,label FROM app.kimia_team WHERE kind='lead' AND removed_at IS NULL
     UNION ALL SELECT x.id,'سرپرست · '||left(x.id::text,8)
       FROM (SELECT user_id id FROM app.support_leads UNION SELECT supervisor_id FROM app.kimia_team WHERE supervisor_id IS NOT NULL) x
       WHERE NOT EXISTS(SELECT FROM app.kimia_team t WHERE t.user_id=x.id)) h
   LEFT JOIN app.support_leads l ON l.user_id=h.id) END,
 'stores',(SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) ORDER BY s.name) FROM public.sellers s WHERE s.status='active'),
 'people',(SELECT jsonb_agg(jsonb_build_object('id',t.user_id,'name',t.label,'phone',t.phone,'email',t.email,'kind',t.kind,'supervisor',t.supervisor_id,'enabled',t.enabled,
 'last',t.last_login,'tasks',(SELECT count(*) FROM public.support_task_log WHERE done_by=t.user_id AND done_at>=now()-interval '30 days'),
 'stores',(SELECT jsonb_agg(jsonb_build_object('id',s.id,'name',s.name,'active',m.status='active','paused',a.paused) ORDER BY s.name)
 FROM app.kimia_assignments a JOIN public.sellers s ON s.id=a.store JOIN public.seller_members m ON m.seller_id=a.store AND m.user_id=a.person
 WHERE a.person=t.user_id AND a.assigned)) ORDER BY t.created_at DESC) FROM app.kimia_team t WHERE t.removed_at IS NULL AND (lvl='admin' OR (t.kind='agent' AND t.supervisor_id=app.current_user_id()))),
 'events',(SELECT jsonb_agg(e ORDER BY e.at DESC) FROM (
 SELECT a.at,a.action,t.label,coalesce(u.label,'مدیر اپ') actor,s.name store,
 CASE WHEN a.action='team.transfer' THEN coalesce(dest.label, left(a.detail->>'to_supervisor',8),'مدیر اپ') END destination FROM public.operator_audit a
 JOIN app.kimia_team t ON t.user_id::text=a.detail->>'person'
 LEFT JOIN app.kimia_team u ON u.user_id=a.user_id LEFT JOIN public.sellers s ON s.id::text=a.detail->>'store'
 LEFT JOIN app.kimia_team dest ON dest.user_id::text=a.detail->>'to_supervisor'
 WHERE a.action LIKE 'team.%' AND (lvl='admin' OR (t.kind='agent' AND t.supervisor_id=app.current_user_id())) ORDER BY a.at DESC LIMIT 25) e)) INTO board;
 RETURN board;
END $$;

-- +migrate Down
-- Do not restore credentials, sessions, privileges or assignments on rollback.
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
   IF p->>'external' IS NULL THEN PERFORM app.password_provision(person,p->>'password_verifier'); END IF;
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

ALTER TABLE app.kimia_team DROP COLUMN removed_at;
