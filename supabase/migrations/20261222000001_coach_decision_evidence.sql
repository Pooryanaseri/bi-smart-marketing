-- +migrate Up
ALTER TABLE app.growth_links ADD COLUMN decided timestamptz,
 ADD COLUMN policy_evidence uuid REFERENCES app.growth_links(request) ON DELETE SET NULL,
 ADD COLUMN pilot_signal text;
CREATE OR REPLACE FUNCTION app.finish_growth_link() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 UPDATE app.growth_links l SET finished=clock_timestamp(),
 complete=(NEW.entry->>'done')::int=(NEW.entry->>'target')::int,
 next_step=NEW.entry#>>'{review,decision}',
 pilot_signal=CASE
 WHEN NEW.entry#>>'{review,components,0,randomized}'='true'
 AND (NEW.entry#>>'{review,components,0,checked}')::int>=30
 AND (NEW.entry#>>'{review,components,0,minimum}')::numeric>0
 AND (NEW.entry#>>'{review,components,0,interval,0}')::numeric <= (NEW.entry#>>'{review,components,0,net}')::numeric
 AND (NEW.entry#>>'{review,components,0,interval,1}')::numeric >= (NEW.entry#>>'{review,components,0,net}')::numeric
 AND (NEW.entry->>'closed')::date > (NEW.entry->>'due')::date
 THEN CASE WHEN (NEW.entry#>>'{review,components,0,interval,0}')::numeric > (NEW.entry#>>'{review,components,0,minimum}')::numeric THEN 'above'
 WHEN (NEW.entry#>>'{review,components,0,interval,1}')::numeric < 0 THEN 'loss' ELSE 'uncertain' END END,
 pilot_net=CASE WHEN coalesce(NEW.entry#>>'{review,disrupted}','')='' AND NOT (NEW.entry->'review' ? 'campaign' AND NEW.entry#>>'{review,campaign}' IS NOT NULL)
 AND (NEW.entry->>'done')::int=(NEW.entry->>'target')::int
 AND jsonb_array_length(NEW.entry#>'{review,components}')=1
 AND NEW.entry#>>'{review,components,0,complete}'='true'
 AND NEW.entry#>>'{review,components,0,issue}' IS NULL
 AND NEW.entry#>>'{review,components,0,data,cash}'=NEW.entry#>>'{review,extraCost}'
 AND NEW.entry#>>'{review,components,0,data,minutes}'=NEW.entry#>>'{review,actualMinutes}'
 AND NEW.entry#>>'{review,components,0,randomized}'='true'
 AND (NEW.entry#>>'{review,components,0,checked}')::int>=10
 THEN (NEW.entry#>>'{review,components,0,net}')::numeric END
 FROM app.growth_requests q WHERE q.id=l.request AND q.seller=NEW.seller AND q.author=NEW.author AND l.finished IS NULL AND NOT q.revoked;
 RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION public.coach_cases(mode text) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.current_user_id(); sid uuid:=app.current_seller_id(); lvl text:=public.support_role_live(); r text:=app.claimed_membership_role();
BEGIN
 IF u IS NULL THEN RETURN '[]'; END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object(
 'id',l.request,'due',l.due,'focus',l.focus,'finished',l.finished,'complete',l.complete,'next',l.next_step,
 'contacted',l.contacted,'drill',l.drill,'drillDue',l.drill_due,'assigned',l.assigned,'assessment',l.assessment,
 'agent',CASE WHEN mode='team' THEN q.coach END,'linked',l.linked,
 'policy',l.policy,'reconsider',l.reconsider,'conclusion',l.conclusion,
 'signal',CASE WHEN mode='team' AND lvl='admin' AND l.pilot_net IS NOT NULL THEN l.pilot_signal END,
 'eligible',CASE WHEN mode='team' AND lvl='admin' AND l.reconsider<=(now() AT TIME ZONE app.business_tz())::date AND l.conclusion IS NULL THEN
   ARRAY(SELECT later.request FROM app.growth_links later JOIN app.growth_requests z ON z.id=later.request
     WHERE z.seller=q.seller AND z.coach=q.coach AND NOT z.revoked AND later.request<>l.request
       AND later.focus=l.focus AND later.linked>coalesce(l.decided,app.day_start(l.reconsider))
       AND later.contacted<=later.finished AND later.complete IS TRUE
       AND (later.pilot_net IS NULL OR later.pilot_net>=0)
       AND EXISTS(SELECT FROM public.seller_members own WHERE own.user_id=z.author AND own.seller_id=z.seller AND own.role='owner' AND own.status='active')) END,
 'decided',CASE WHEN mode='team' AND lvl='admin' THEN l.decided END,
 'verified',CASE WHEN mode='team' AND lvl='admin' THEN EXISTS(
   SELECT FROM app.growth_requests z WHERE z.id=l.policy_evidence AND NOT z.revoked
   AND app.growth_eligible(z.seller,z.coach)) END,
 'net',CASE WHEN mode='team' AND lvl='admin' THEN l.pilot_net END)
 ORDER BY l.finished NULLS FIRST,l.due,l.request)
 FROM app.growth_links l JOIN app.growth_requests q ON q.id=l.request JOIN app.kimia_team t ON t.user_id=q.coach
 JOIN public.seller_members m ON m.user_id=q.author AND m.seller_id=q.seller AND m.role='owner' AND m.status='active'
 WHERE NOT q.revoked AND (
 (mode='owner' AND r='owner' AND q.author=u AND q.seller=sid)
 OR (app.growth_eligible(q.seller,q.coach) AND (
 (mode='agent' AND r='support' AND q.seller=sid AND q.coach=u)
 OR (mode='team' AND (lvl='admin' OR (lvl='lead' AND t.supervisor_id=u))))))),'[]');
END $$;
CREATE OR REPLACE FUNCTION public.coach_case_change(op text,req uuid,val text,ref uuid,rev int) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.current_user_id(); sid uuid:=app.current_seller_id(); lvl text:=public.support_role_live();
 today date:=(now() AT TIME ZONE app.business_tz())::date; j app.growth_journal; c app.growth_links;
 team_cases jsonb; a jsonb;
BEGIN
 IF op='link' AND app.claimed_membership_role()='owner' THEN
   SELECT * INTO j FROM app.growth_journal WHERE seller=sid AND author=u FOR UPDATE;
   IF j.active IS NULL OR j.revision IS DISTINCT FROM rev OR EXISTS(
     SELECT FROM app.growth_links l JOIN app.growth_requests q ON q.id=l.request
     WHERE q.author=u AND q.seller=sid AND NOT q.revoked AND l.finished IS NULL)
     THEN RAISE EXCEPTION 'برنامه تغییر کرده یا مربی دیگری پیگیری می‌کند.'; END IF;
   PERFORM 1 FROM app.growth_requests q WHERE q.id=req AND q.author=u AND q.seller=sid AND NOT q.revoked
     AND q.reply IS NOT NULL AND app.growth_eligible(sid,q.coach) FOR UPDATE;
   IF FOUND THEN
     INSERT INTO app.growth_links(request,due,focus) VALUES(req,(j.active->>'due')::date,
      CASE WHEN j.active->>'focus' IN ('records','orders','basket','margin','stock','market','team','strategy','cash','retention') THEN j.active->>'focus' ELSE 'other' END);
     RETURN;
   END IF;
 ELSIF op='touch' THEN
   UPDATE app.growth_links SET contacted=clock_timestamp() WHERE request=req AND contacted IS NULL AND finished IS NULL
   AND public.coach_cases('agent') @> jsonb_build_array(jsonb_build_object('id',req));
   IF FOUND THEN RETURN; END IF;
 ELSIF lvl IN ('admin','lead') THEN
   SELECT * INTO c FROM app.growth_links WHERE request=req FOR UPDATE;
   team_cases:=public.coach_cases('team');
   SELECT x INTO a FROM jsonb_array_elements(team_cases) x WHERE x->>'id'=req::text;
   IF a IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='train' AND c.drill IS NULL AND val IN ('follow','verify','clarify') THEN
     UPDATE app.growth_links SET drill=val,trainer=u,assigned=clock_timestamp(),drill_due=today+7 WHERE request=req;
     RETURN;
   ELSIF op='assess' AND c.drill IS NOT NULL AND c.assessment IS NULL AND val IN ('pass','retry')
     AND EXISTS(SELECT FROM jsonb_array_elements(team_cases) x WHERE x->>'id'=ref::text AND ref<>req
     AND x->>'agent'=a->>'agent' AND (x->>'linked')::timestamptz>c.assigned AND x->>'finished' IS NOT NULL
     AND x->>'contacted' IS NOT NULL AND (x->>'contacted')::timestamptz <= (x->>'finished')::timestamptz) THEN
     UPDATE app.growth_links SET assessment=val,evidence=ref WHERE request=req;
     RETURN;
   ELSIF lvl='admin' AND op='decide' AND c.finished IS NOT NULL AND c.policy IS NULL AND val IN ('repeat','adapt','stop') THEN
     UPDATE app.growth_links SET policy=val,decided=clock_timestamp(),manager=u,reconsider=today+14 WHERE request=req;
     RETURN;
   ELSIF lvl='admin' AND op='revisit' AND c.reconsider<=today AND c.conclusion IS NULL AND val IN ('repeat','adapt','stop') THEN
     IF val='repeat' THEN
       PERFORM 1 FROM app.growth_links later
         JOIN app.growth_requests q ON q.id=later.request
         JOIN app.growth_requests origin ON origin.id=req AND origin.seller=q.seller AND origin.coach=q.coach
         WHERE later.request=ref AND ref<>req AND later.focus=c.focus
         AND later.linked>coalesce(c.decided,app.day_start(c.reconsider))
         AND later.contacted<=later.finished AND later.complete IS TRUE
         AND (later.pilot_net IS NULL OR later.pilot_net>=0)
         AND NOT q.revoked AND NOT origin.revoked AND team_cases @> jsonb_build_array(jsonb_build_object('id',ref))
         FOR UPDATE OF q;
       IF NOT FOUND THEN RAISE EXCEPTION 'برای ادامه، پرونده جدید و کامل همین فروشگاه، پشتیبان و موضوع را بررسی کنید.' USING ERRCODE='42501'; END IF;
     END IF;
     UPDATE app.growth_links SET conclusion=val,policy_evidence=CASE WHEN val='repeat' THEN ref END WHERE request=req;
     RETURN;
   END IF;
 END IF;
 RAISE EXCEPTION 'درخواست مجاز نیست یا وضعیت تغییر کرده است.' USING ERRCODE='42501';
END $$;
-- +migrate Down
DO $$ BEGIN IF EXISTS(SELECT FROM app.growth_links WHERE decided IS NOT NULL OR policy_evidence IS NOT NULL OR pilot_signal IS NOT NULL)
 THEN RAISE EXCEPTION 'Archive decision evidence before rollback'; END IF; END $$;
CREATE OR REPLACE FUNCTION app.finish_growth_link() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 UPDATE app.growth_links l SET finished=clock_timestamp(),
 complete=(NEW.entry->>'done')::int=(NEW.entry->>'target')::int,
 next_step=NEW.entry#>>'{review,decision}',
 pilot_net=CASE WHEN coalesce(NEW.entry#>>'{review,disrupted}','')='' AND NOT (NEW.entry->'review' ? 'campaign' AND NEW.entry#>>'{review,campaign}' IS NOT NULL)
 AND (NEW.entry->>'done')::int=(NEW.entry->>'target')::int
 AND jsonb_array_length(NEW.entry#>'{review,components}')=1
 AND NEW.entry#>>'{review,components,0,complete}'='true'
 AND NEW.entry#>>'{review,components,0,issue}' IS NULL
 AND NEW.entry#>>'{review,components,0,data,cash}'=NEW.entry#>>'{review,extraCost}'
 AND NEW.entry#>>'{review,components,0,data,minutes}'=NEW.entry#>>'{review,actualMinutes}'
 AND NEW.entry#>>'{review,components,0,randomized}'='true'
 AND (NEW.entry#>>'{review,components,0,checked}')::int>=10
 THEN (NEW.entry#>>'{review,components,0,net}')::numeric END
 FROM app.growth_requests q WHERE q.id=l.request AND q.seller=NEW.seller AND q.author=NEW.author AND l.finished IS NULL AND NOT q.revoked;
 RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION public.coach_cases(mode text) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.current_user_id(); sid uuid:=app.current_seller_id(); lvl text:=public.support_role_live(); r text:=app.claimed_membership_role();
BEGIN
 IF u IS NULL THEN RETURN '[]'; END IF;
 RETURN coalesce((SELECT jsonb_agg(jsonb_build_object(
 'id',l.request,'due',l.due,'focus',l.focus,'finished',l.finished,'complete',l.complete,'next',l.next_step,
 'contacted',l.contacted,'drill',l.drill,'drillDue',l.drill_due,'assigned',l.assigned,'assessment',l.assessment,
 'agent',CASE WHEN mode='team' THEN q.coach END,'linked',l.linked,
 'policy',l.policy,'reconsider',l.reconsider,'conclusion',l.conclusion,
 'net',CASE WHEN mode='team' AND lvl='admin' THEN l.pilot_net END)
 ORDER BY l.finished NULLS FIRST,l.due,l.request)
 FROM app.growth_links l JOIN app.growth_requests q ON q.id=l.request JOIN app.kimia_team t ON t.user_id=q.coach
 JOIN public.seller_members m ON m.user_id=q.author AND m.seller_id=q.seller AND m.role='owner' AND m.status='active'
 WHERE NOT q.revoked AND (
 (mode='owner' AND r='owner' AND q.author=u AND q.seller=sid)
 OR (app.growth_eligible(q.seller,q.coach) AND (
 (mode='agent' AND r='support' AND q.seller=sid AND q.coach=u)
 OR (mode='team' AND (lvl='admin' OR (lvl='lead' AND t.supervisor_id=u))))))),'[]');
END $$;
CREATE OR REPLACE FUNCTION public.coach_case_change(op text,req uuid,val text,ref uuid,rev int) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=app.current_user_id(); sid uuid:=app.current_seller_id(); lvl text:=public.support_role_live();
 today date:=(now() AT TIME ZONE app.business_tz())::date; j app.growth_journal; c app.growth_links;
 team_cases jsonb; a jsonb;
BEGIN
 IF op='link' AND app.claimed_membership_role()='owner' THEN
   SELECT * INTO j FROM app.growth_journal WHERE seller=sid AND author=u FOR UPDATE;
   IF j.active IS NULL OR j.revision IS DISTINCT FROM rev OR EXISTS(
     SELECT FROM app.growth_links l JOIN app.growth_requests q ON q.id=l.request
     WHERE q.author=u AND q.seller=sid AND NOT q.revoked AND l.finished IS NULL)
     THEN RAISE EXCEPTION 'برنامه تغییر کرده یا مربی دیگری پیگیری می‌کند.'; END IF;
   PERFORM 1 FROM app.growth_requests q WHERE q.id=req AND q.author=u AND q.seller=sid AND NOT q.revoked
     AND q.reply IS NOT NULL AND app.growth_eligible(sid,q.coach) FOR UPDATE;
   IF FOUND THEN
     INSERT INTO app.growth_links(request,due,focus) VALUES(req,(j.active->>'due')::date,
      CASE WHEN j.active->>'focus' IN ('records','orders','basket','margin','stock','market','team','strategy','cash','retention') THEN j.active->>'focus' ELSE 'other' END);
     RETURN;
   END IF;
 ELSIF op='touch' THEN
   UPDATE app.growth_links SET contacted=clock_timestamp() WHERE request=req AND contacted IS NULL AND finished IS NULL
   AND public.coach_cases('agent') @> jsonb_build_array(jsonb_build_object('id',req));
   IF FOUND THEN RETURN; END IF;
 ELSIF lvl IN ('admin','lead') THEN
   SELECT * INTO c FROM app.growth_links WHERE request=req FOR UPDATE;
   team_cases:=public.coach_cases('team');
   SELECT x INTO a FROM jsonb_array_elements(team_cases) x WHERE x->>'id'=req::text;
   IF a IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='train' AND c.drill IS NULL AND val IN ('follow','verify','clarify') THEN
     UPDATE app.growth_links SET drill=val,trainer=u,assigned=clock_timestamp(),drill_due=today+7 WHERE request=req;
     RETURN;
   ELSIF op='assess' AND c.drill IS NOT NULL AND c.assessment IS NULL AND val IN ('pass','retry')
     AND EXISTS(SELECT FROM jsonb_array_elements(team_cases) x WHERE x->>'id'=ref::text AND ref<>req
     AND x->>'agent'=a->>'agent' AND (x->>'linked')::timestamptz>c.assigned AND x->>'finished' IS NOT NULL
     AND x->>'contacted' IS NOT NULL AND (x->>'contacted')::timestamptz <= (x->>'finished')::timestamptz) THEN
     UPDATE app.growth_links SET assessment=val,evidence=ref WHERE request=req;
     RETURN;
   ELSIF lvl='admin' AND op='decide' AND c.finished IS NOT NULL AND c.policy IS NULL AND val IN ('repeat','adapt','stop') THEN
     UPDATE app.growth_links SET policy=val,manager=u,reconsider=today+14 WHERE request=req;
     RETURN;
   ELSIF lvl='admin' AND op='revisit' AND c.reconsider<=today AND c.conclusion IS NULL AND val IN ('repeat','adapt','stop') THEN
     UPDATE app.growth_links SET conclusion=val WHERE request=req;
     RETURN;
   END IF;
 END IF;
 RAISE EXCEPTION 'درخواست مجاز نیست یا وضعیت تغییر کرده است.' USING ERRCODE='42501';
END $$;
ALTER TABLE app.growth_links DROP COLUMN decided,DROP COLUMN policy_evidence,DROP COLUMN pilot_signal;
