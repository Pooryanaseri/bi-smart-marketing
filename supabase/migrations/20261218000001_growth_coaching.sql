-- +migrate Up
-- Private journals are scoped to both the shop and the individual owner.
CREATE TABLE app.growth_journal (
 seller uuid REFERENCES public.sellers(id) ON DELETE CASCADE,
 author uuid NOT NULL, revision integer NOT NULL DEFAULT 0,
 profile jsonb NOT NULL DEFAULT '{}', active jsonb, PRIMARY KEY(seller,author)
);
CREATE TABLE app.growth_history (
 seller uuid NOT NULL, author uuid NOT NULL, revision integer NOT NULL, entry jsonb NOT NULL,
 PRIMARY KEY(seller,author,revision),
 FOREIGN KEY(seller,author) REFERENCES app.growth_journal(seller,author) ON DELETE CASCADE
);
CREATE TABLE app.growth_coaches (
 person uuid PRIMARY KEY REFERENCES app.kimia_team(user_id) ON DELETE CASCADE, approved_by uuid NOT NULL
);
CREATE TABLE app.growth_requests (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), seller uuid NOT NULL REFERENCES public.sellers(id) ON DELETE CASCADE,
 author uuid NOT NULL, coach uuid NOT NULL, question text NOT NULL CHECK(length(btrim(question)) BETWEEN 3 AND 600),
 sent timestamptz NOT NULL DEFAULT now(), reply text CHECK(length(btrim(reply)) BETWEEN 3 AND 600),
 answered timestamptz, revoked boolean NOT NULL DEFAULT false
);
CREATE UNIQUE INDEX growth_pending ON app.growth_requests(seller,author,coach) WHERE NOT revoked AND reply IS NULL;
CREATE INDEX growth_recent ON app.growth_requests(seller,author,sent DESC);
ALTER TABLE app.growth_journal ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.growth_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.growth_coaches ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.growth_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.growth_journal,app.growth_history,app.growth_coaches,app.growth_requests
 FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;

CREATE FUNCTION public.growth_team(p_person uuid DEFAULT NULL,p_enable boolean DEFAULT NULL) RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF public.support_role_live() IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF p_person IS NOT NULL AND p_enable IS NOT NULL THEN
   IF p_enable THEN
     INSERT INTO app.growth_coaches SELECT user_id,app.current_user_id() FROM app.kimia_team
     WHERE user_id=p_person AND enabled AND kind='agent' ON CONFLICT DO NOTHING;
     IF NOT FOUND THEN RAISE EXCEPTION 'عضو فعال و مجاز انتخاب کنید.'; END IF;
   ELSE
     DELETE FROM app.growth_coaches WHERE person=p_person;
     UPDATE app.growth_requests SET revoked=true WHERE coach=p_person AND NOT revoked;
   END IF;
   INSERT INTO public.operator_audit(user_id,action,detail) VALUES(app.current_user_id(),'growth.coach',jsonb_build_object('person',p_person,'enabled',p_enable));
 END IF;
 RETURN ARRAY(SELECT person FROM app.growth_coaches);
END $$;

CREATE FUNCTION app.growth_eligible(p_store uuid,p_person uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM app.growth_coaches c JOIN app.kimia_team t ON t.user_id=c.person
 JOIN app.kimia_assignments a ON a.person=c.person AND a.store=p_store
 JOIN public.seller_members m ON m.user_id=c.person AND m.seller_id=p_store
 WHERE c.person=p_person AND t.enabled AND t.kind='agent' AND a.assigned AND NOT a.paused
 AND m.role='support' AND m.status='active' AND NOT (coalesce(m.support_blocks,'{}') && ARRAY['goal','tasks','assistant','reports','finance','sales']))
$$;
REVOKE ALL ON FUNCTION app.growth_eligible(uuid,uuid) FROM PUBLIC,anon,authenticated,app_definer,app_public_actions;

CREATE FUNCTION public.growth_read(p_mode text) RETURNS jsonb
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
 'history', coalesce((SELECT jsonb_agg(h.entry ORDER BY h.revision DESC) FROM
 (SELECT revision,entry FROM app.growth_history WHERE seller=sid AND author=uid ORDER BY revision DESC LIMIT 40) h),'[]'),
 'coaches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',t.user_id,'name',t.label)) FROM app.kimia_team t
 JOIN app.kimia_assignments a ON a.person=t.user_id AND a.store=sid WHERE app.growth_eligible(sid,t.user_id)),'[]'),
 'requests',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.sent DESC) FROM (
 SELECT q.id,t.label AS name,q.question,q.sent,q.reply,q.revoked FROM app.growth_requests q LEFT JOIN app.kimia_team t ON q.coach=t.user_id
 WHERE q.seller=sid AND q.author=uid ORDER BY q.revoked,q.reply IS NOT NULL,q.sent DESC LIMIT 30) x),'[]'));
END $$;

CREATE FUNCTION public.growth_write(p_op text,p_revision integer,p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.current_seller_id(); uid uuid:=app.current_user_id(); r text:=app.claimed_membership_role();
 j app.growth_journal; rid uuid; d date:=(now() AT TIME ZONE app.business_tz())::date;
BEGIN
 IF sid IS NULL OR uid IS NULL OR jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR length(p_data::text)>32000 THEN
 RAISE EXCEPTION 'درخواست نامعتبر است.' USING ERRCODE='42501'; END IF;
 IF p_op='reply' AND r='support' AND app.growth_eligible(sid,uid) THEN
   UPDATE app.growth_requests q SET reply=btrim(p_data->>'text'),answered=now() WHERE q.id=(p_data->>'id')::uuid AND q.seller=sid
   AND q.coach=uid AND NOT q.revoked AND q.reply IS NULL AND p_data->>'text' IS NOT NULL
   AND EXISTS(SELECT FROM public.seller_members m WHERE m.user_id=q.author AND m.seller_id=sid AND m.role='owner' AND m.status='active') RETURNING id INTO rid;
 ELSIF r IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501';
 ELSIF p_op='ask' THEN
   IF app.growth_eligible(sid,(p_data->>'id')::uuid) THEN
    INSERT INTO app.growth_requests(seller,author,coach,question) VALUES(sid,uid,(p_data->>'id')::uuid,btrim(p_data->>'text'))
    ON CONFLICT DO NOTHING RETURNING id INTO rid;
   END IF;
 ELSIF p_op='revoke' THEN
   UPDATE app.growth_requests SET revoked=true WHERE id=(p_data->>'id')::uuid AND seller=sid AND author=uid AND NOT revoked RETURNING id INTO rid;
 ELSE
   INSERT INTO app.growth_journal(seller,author) VALUES(sid,uid) ON CONFLICT DO NOTHING;
   SELECT * INTO j FROM app.growth_journal WHERE seller=sid AND author=uid FOR UPDATE;
   IF j.revision IS DISTINCT FROM p_revision THEN RAISE EXCEPTION 'برنامه تغییر کرده است. صفحه را تازه کنید.'; END IF;
   IF p_op='profile' THEN
     j.profile:=p_data;
   ELSIF p_op='start' AND j.active IS NULL AND (p_data->>'target')::int BETWEEN 1 AND 10000
     AND (p_data->>'due')::date BETWEEN d AND d+92 AND length(btrim(p_data->>'action')) BETWEEN 3 AND 180 THEN
     j.active:=p_data || jsonb_build_object('done',0,'started',d,'checks','[]'::jsonb);
   ELSIF p_op='check' AND j.active IS NOT NULL AND (p_data->>'done')::int BETWEEN 0 AND (j.active->>'target')::int THEN
     j.active:=j.active || jsonb_build_object('done',(p_data->>'done')::int,'checks',
      (SELECT jsonb_agg(v ORDER BY pos) FROM (SELECT v,pos FROM jsonb_array_elements(jsonb_build_array(p_data || jsonb_build_object('day',d)) || (j.active->'checks')) WITH ORDINALITY AS a(v,pos) ORDER BY pos LIMIT 30) x));
   ELSIF p_op='review' AND j.active IS NOT NULL AND p_data->>'decision' IN ('adapt','repeat','stop') AND length(btrim(p_data->>'lesson')) BETWEEN 3 AND 500 THEN
     INSERT INTO app.growth_history VALUES(sid,uid,j.revision+1,j.active || jsonb_build_object('review',p_data,'closed',d));
     j.active:=NULL;
   ELSE RAISE EXCEPTION 'مرحله یا اطلاعات برنامه معتبر نیست.' USING ERRCODE='22023'; END IF;
   UPDATE app.growth_journal SET active=j.active,profile=j.profile,revision=j.revision+1 WHERE seller=sid AND author=uid;
   rid:=uid;
 END IF;
 IF rid IS NULL THEN RAISE EXCEPTION 'این درخواست باز نیست یا دسترسی ندارید. برای هر مربی فقط یک درخواست باز مجاز است.' USING ERRCODE='42501'; END IF;
 PERFORM app.audit_append(sid,'growth.'||p_op,'growth',rid,NULL,NULL);
END $$;
REVOKE ALL ON FUNCTION public.growth_team(uuid,boolean),public.growth_read(text),public.growth_write(text,integer,jsonb) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.growth_team(uuid,boolean),public.growth_read(text),public.growth_write(text,integer,jsonb) TO authenticated;
-- +migrate Down
DO $$ BEGIN
 IF current_setting('migrate.allow_data_loss',true) IS DISTINCT FROM 'on' AND
  (EXISTS(SELECT FROM app.growth_journal) OR EXISTS(SELECT FROM app.growth_requests) OR EXISTS(SELECT FROM app.growth_coaches))
 THEN RAISE EXCEPTION 'Back up coaching records before rollback'; END IF;
END $$;
DROP FUNCTION public.growth_write(text,integer,jsonb),public.growth_read(text),public.growth_team(uuid,boolean),app.growth_eligible(uuid,uuid);
DROP TABLE app.growth_history,app.growth_journal,app.growth_requests,app.growth_coaches;
