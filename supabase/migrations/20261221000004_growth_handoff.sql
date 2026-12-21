-- +migrate Up
-- A request can follow one accepted plan. No journal text or customer identifiers leave the owner view.
CREATE TABLE app.growth_links(
 request uuid PRIMARY KEY REFERENCES app.growth_requests(id) ON DELETE CASCADE,
 linked timestamptz NOT NULL DEFAULT clock_timestamp(), due date NOT NULL, focus text NOT NULL,
 finished timestamptz, complete boolean, next_step text, pilot_net numeric,
 contacted timestamptz, drill text, trainer uuid, assigned timestamptz, drill_due date,
 evidence uuid REFERENCES app.growth_links(request) ON DELETE SET NULL, assessment text,
 policy text, manager uuid, reconsider date, conclusion text
);
ALTER TABLE app.growth_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.growth_links FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;

CREATE FUNCTION app.finish_growth_link() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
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
REVOKE ALL ON FUNCTION app.finish_growth_link() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER growth_finish AFTER INSERT ON app.growth_history FOR EACH ROW EXECUTE FUNCTION app.finish_growth_link();

CREATE FUNCTION public.coach_cases(mode text) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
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

CREATE FUNCTION public.coach_case_change(op text,req uuid,val text,ref uuid,rev int) RETURNS void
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
REVOKE ALL ON FUNCTION public.coach_cases(text),public.coach_case_change(text,uuid,text,uuid,int) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.coach_cases(text),public.coach_case_change(text,uuid,text,uuid,int) TO authenticated;
-- +migrate Down
DO $$ BEGIN IF EXISTS(SELECT FROM app.growth_links) THEN RAISE EXCEPTION 'Archive shared commitments before rollback'; END IF; END $$;
DROP TRIGGER growth_finish ON app.growth_history;
DROP FUNCTION app.finish_growth_link(),public.coach_case_change(text,uuid,text,uuid,int),public.coach_cases(text);
DROP TABLE app.growth_links;
