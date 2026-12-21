-- +migrate Up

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

