-- +migrate Up
-- Rename the visible role only. Keep the existing support/agent keys and permissions.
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
    RAISE EXCEPTION 'مربی این فروشگاه ناظر است و داده وارد نمی‌کند؛ ورود داده با اجازه مالک و از سطح «همراه» به بالاست.'
      USING ERRCODE = '42501';
  END IF;
  RETURN NULL;
END
$function$;

CREATE OR REPLACE FUNCTION app.kimia_member_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='active' AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=NEW.user_id)
   AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=NEW.user_id)
   AND NOT (TG_OP='INSERT' AND NEW.role='owner' AND NEW.user_id IS NOT DISTINCT FROM app.current_user_id()
     AND EXISTS (SELECT FROM public.operator_store_creations c WHERE c.seller_id=NEW.seller_id AND c.created_by=NEW.user_id)) THEN
   RAISE EXCEPTION 'حساب مستقل مدیر را نمی‌توان عضو فروشگاه کرد' USING ERRCODE='42501';
 END IF;
 IF NEW.status='active' AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=NEW.user_id)
   AND (NEW.role<>'support' OR NOT EXISTS(
     SELECT FROM app.kimia_team t JOIN app.kimia_assignments a ON a.person=t.user_id
      WHERE t.user_id=NEW.user_id AND t.enabled AND t.kind='agent' AND a.store=NEW.seller_id AND a.assigned AND NOT a.paused
   )) THEN RAISE EXCEPTION 'تخصیص فعال مربی لازم است' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION app.operator_support_member(p_seller uuid, p_phone text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_user uuid;
BEGIN
  IF p_phone IS NOT NULL THEN
    v_user := app.operator_login_for(p_phone, NULL);
    IF EXISTS (SELECT 1 FROM public.seller_members WHERE seller_id = p_seller AND user_id = v_user AND role <> 'support' AND status = 'active') THEN
      RAISE EXCEPTION 'این شماره مالک یا کارمند همین فروشگاه است و نمی‌تواند مربی‌اش باشد.' USING ERRCODE = '22023';
    END IF;
  END IF;
  UPDATE public.seller_members SET status = 'revoked'
   WHERE seller_id = p_seller AND role = 'support' AND status = 'active' AND user_id IS DISTINCT FROM v_user;
  IF v_user IS NOT NULL THEN
    INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
    VALUES (p_seller, v_user, 'support', 'active',
            NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
    ON CONFLICT (seller_id, user_id) DO UPDATE SET role = 'support', status = 'active';
  END IF;
  RETURN v_user;
END
$function$;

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
       IF NOT FOUND THEN RAISE EXCEPTION 'برای ادامه، پرونده جدید و کامل همین فروشگاه، مربی و موضوع را بررسی کنید.' USING ERRCODE='42501'; END IF;
     END IF;
     UPDATE app.growth_links SET conclusion=val,policy_evidence=CASE WHEN val='repeat' THEN ref END WHERE request=req;
     RETURN;
   END IF;
 END IF;
 RAISE EXCEPTION 'درخواست مجاز نیست یا وضعیت تغییر کرده است.' USING ERRCODE='42501';
END $$;

CREATE OR REPLACE FUNCTION public.goal_costs(p_start date, p_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_owner boolean := app.current_seller_role() = 'owner'; v_to date := least(p_as_of, p_end); v_days integer; v_all integer;
  v_profit numeric; v_exp numeric := 0; v_entries integer := 0; v_fixed numeric; v_src text; v_period_exp numeric; v_rises jsonb := '[]';
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش هزینه‌ها را می‌بینند.' USING ERRCODE = '42501'; END IF;
  IF p_start IS NULL OR p_end < p_start OR v_to < p_start THEN RETURN NULL; END IF;
  v_days := v_to - p_start + 1; v_all := p_end - p_start + 1;
  SELECT coalesce(sum(i.net_profit), 0) INTO v_profit FROM public.v_valid_invoices i
   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_start) AND i.purchased_at < app.day_start(v_to + 1);
  SELECT a.monthly_fixed_costs INTO v_fixed FROM public.analytics_settings a;
  IF v_owner THEN
    SELECT coalesce(sum(l.debit - l.credit), 0), count(DISTINCT e.id) INTO v_exp, v_entries
      FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
      JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
     WHERE a.type = 'expense' AND a.kind NOT IN ('cogs', 'inventory_adjustment') AND e.entry_date BETWEEN p_start AND v_to;
    -- what rose: an expense account's 30-day rate now against the 90 days before (from 14 days in; at least 10% and 100,000)
    IF v_days >= 14 THEN
      SELECT coalesce(jsonb_agg(jsonb_build_object('account', x.name, 'now_monthly', round(x.now30), 'before_monthly', round(x.before30)) ORDER BY x.now30 - x.before30 DESC), '[]')
        INTO v_rises
        FROM (SELECT a.name,
                     sum(l.debit - l.credit) FILTER (WHERE e.entry_date BETWEEN p_start AND v_to) * 30.0 / v_days AS now30,
                     coalesce(sum(l.debit - l.credit) FILTER (WHERE e.entry_date BETWEEN p_start - 90 AND p_start - 1), 0) / 3.0 AS before30
                FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
                JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
               WHERE a.type = 'expense' AND a.kind NOT IN ('cogs', 'inventory_adjustment') AND e.entry_date BETWEEN p_start - 90 AND v_to
               GROUP BY a.id, a.name) x
       WHERE x.now30 > x.before30 * 1.1 AND x.now30 - x.before30 >= 100000;
    END IF;
  END IF;
  v_src := CASE WHEN v_entries > 0 THEN 'books' WHEN coalesce(v_fixed, 0) > 0 THEN 'fixed' ELSE 'none' END;
  IF v_src = 'fixed' THEN v_exp := round(v_fixed * v_days / 30.44); END IF;
  v_period_exp := CASE v_src WHEN 'books' THEN round(v_exp * v_all / v_days) WHEN 'fixed' THEN round(v_fixed * v_all / 30.44) END;
  RETURN jsonb_build_object('from', p_start, 'to', v_to, 'days', v_days, 'period_days', v_all, 'profit', round(v_profit),
    'source', v_src, 'expenses', round(v_exp), 'after', round(v_profit - v_exp), 'fixed_monthly', v_fixed,
    'period_expenses', v_period_exp, 'books_owner_only', NOT v_owner, 'rises', v_rises,
    'rule', 'profit = the goal''s (valid completed invoices); expenses = expense accounts of the books in the same days, cost of goods left out (it is in the profit); without entries: the monthly fixed costs × days ÷ 30.44; for the whole period: at the same daily rate');
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_recording(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش این بررسی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  SELECT min(pg.month_start) INTO v_from FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of;
  v_from := coalesce(v_from, p_as_of - 30);
  IF v_from > p_as_of - 1 THEN RETURN NULL; END IF;
  RETURN app.recording_check(v_from, p_as_of - 1) || jsonb_build_object('of_goal', EXISTS (SELECT 1 FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of));
END
$function$;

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
 'coaches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(t.label,nullif(m.display_name,''),'مربی '||left(m.user_id::text,6)))) FROM public.seller_members m
 LEFT JOIN app.kimia_team t ON t.user_id=m.user_id WHERE m.seller_id=sid AND m.role='support' AND app.growth_eligible(sid,m.user_id)), '[]'),
 'requests',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.sent DESC) FROM (
 SELECT q.id,t.label AS name,q.question,q.sent,q.reply,q.revoked FROM app.growth_requests q LEFT JOIN app.kimia_team t ON q.coach=t.user_id
 WHERE q.seller=sid AND q.author=uid ORDER BY q.revoked,q.reply IS NOT NULL,q.sent DESC LIMIT 30) x),'[]'));
END $$;

CREATE OR REPLACE FUNCTION public.growth_team(p_person uuid DEFAULT NULL,p_enable boolean DEFAULT NULL) RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF public.support_role_live() IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF p_person IS NOT NULL OR p_enable IS NOT NULL THEN
   RAISE EXCEPTION 'برای این کار باید مربی فعال فروشگاه باشید.' USING ERRCODE='42501';
 END IF;
 RETURN ARRAY(SELECT DISTINCT m.user_id FROM public.seller_members m WHERE m.role='support' AND app.growth_eligible(m.seller_id,m.user_id));
END $$;

CREATE OR REPLACE FUNCTION public.kimia_team_change(op text, p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=app.current_user_id(); lvl text:=public.support_role_live(); person uuid:=(p->>'person')::uuid;
 store_id uuid:=(p->>'store')::uuid; mobile text:=app.normalize_phone(p->>'phone'); k text:=p->>'kind';
 target_lead uuid:=nullif(p->>'supervisor','')::uuid;
 roster uuid[]; expected uuid[];
 t app.kimia_team%ROWTYPE; a app.kimia_assignments%ROWTYPE;
BEGIN
 IF coalesce(lvl,'') NOT IN ('admin','lead') OR actor IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF op='handoff' OR (op IN ('delete','pause') AND target_lead IS NOT NULL) THEN
   IF lvl<>'admin' THEN RAISE EXCEPTION 'واگذاری تیم فقط در اختیار مدیر اپ است.' USING ERRCODE='42501'; END IF;
   IF target_lead IS NULL OR target_lead=person THEN RAISE EXCEPTION 'سرپرست فعال دیگری انتخاب کنید.' USING ERRCODE='22023'; END IF;
   PERFORM 1 FROM app.support_leads l WHERE l.user_id=target_lead FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION 'سرپرست مقصد فعال نیست.' USING ERRCODE='22023'; END IF;
 END IF;
 IF lvl='lead' THEN
   IF op='transfer' OR (target_lead IS NOT NULL AND target_lead<>actor) THEN
     RAISE EXCEPTION 'انتقال مربی فقط با مدیر اپ است' USING ERRCODE='42501';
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
   IF NOT FOUND OR (t.removed_at IS NOT NULL AND op<>'handoff') OR person=actor OR (lvl='lead' AND (t.kind<>'agent' OR t.supervisor_id IS DISTINCT FROM actor)) OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
     THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='handoff' OR (lvl='admin' AND op IN ('pause','delete') AND target_lead IS NOT NULL) THEN
     IF t.kind<>'lead' OR (op='handoff' AND t.enabled) OR (op='pause' AND NOT t.enabled) THEN
       RAISE EXCEPTION 'وضعیت سرپرست تغییر کرده است. صفحه را تازه کنید.' USING ERRCODE='22023';
     END IF;
     -- Close the old appointment first to serialize against new assignments. Any error rolls back all updates.
     DELETE FROM app.support_leads WHERE user_id=person;
     roster:=ARRAY(SELECT m.user_id FROM app.kimia_team m
        WHERE m.kind='agent' AND m.removed_at IS NULL AND (m.supervisor_id=person OR m.pending_from=person)
        ORDER BY m.user_id FOR UPDATE);
     expected:=ARRAY(SELECT id::uuid FROM jsonb_array_elements_text(p->'reports') AS ids(id) ORDER BY id::uuid);
     IF cardinality(roster)=0 OR roster<>expected THEN
       RAISE EXCEPTION 'فهرست مربیان تغییر کرده است. صفحه را تازه و تیم را دوباره بررسی کنید.' USING ERRCODE='22023';
     END IF;
     INSERT INTO public.operator_audit(user_id,action,detail)
       SELECT actor,'team.transfer',jsonb_build_object('person',m.user_id,'from_supervisor',person,'to_supervisor',target_lead)
       FROM app.kimia_team m WHERE m.user_id=ANY(roster);
     UPDATE app.kimia_team SET supervisor_id=target_lead,pending_from=NULL WHERE user_id=ANY(roster);
     IF op='handoff' THEN RETURN person; END IF;
   END IF;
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
       UPDATE app.kimia_team SET supervisor_id=NULL,pending_from=person WHERE supervisor_id=person AND removed_at IS NULL;
     END IF;
     UPDATE app.kimia_team SET enabled=false,removed_at=clock_timestamp(),supervisor_id=NULL,pending_from=NULL WHERE user_id=person;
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
     UPDATE app.kimia_team SET supervisor_id=target_lead,pending_from=NULL WHERE user_id=person;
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

CREATE OR REPLACE FUNCTION public.operator_create_store(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_key text := p ->> 'idempotency_key'; v_name text := regexp_replace(btrim(coalesce(p ->> 'name', '')), '\s+', ' ', 'g');
  v_industry text := nullif(btrim(coalesce(p ->> 'industry', '')), ''); v_city text := nullif(btrim(coalesce(p ->> 'city', '')), '');
  v_phone text := app.normalize_phone(nullif(btrim(coalesce(p ->> 'owner_phone', '')), ''));
  v_email text := lower(nullif(btrim(coalesce(p ->> 'owner_email', '')), ''));
  v_support text := app.normalize_phone(nullif(btrim(coalesce(p ->> 'support_phone', '')), ''));
  v_billing text := coalesce(p ->> 'billing', 'trial'); v_days integer; v_seller uuid; v_owner uuid; v_sup uuid;
  v_self boolean := coalesce(p->>'self_owner','false')='true';
  v_term int := (p->>'term_months')::int;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF v_key IS NULL OR length(v_key) NOT BETWEEN 8 AND 100 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_key, 9024));
  SELECT seller_id INTO v_seller FROM public.operator_store_creations WHERE idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('seller_id', v_seller, 'created', false); END IF;
  IF length(v_name) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF v_industry IS NOT NULL AND v_industry !~ '^[a-z_]{2,40}$' THEN RAISE EXCEPTION 'صنف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_city IS NOT NULL AND length(v_city) > 60 THEN RAISE EXCEPTION 'نام شهر طولانی است.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'owner_phone', '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_email IS NOT NULL AND v_email !~ '^[^[:space:]@]{1,64}@[^[:space:]@]{1,255}\.[^[:space:]@]{2,}$' THEN RAISE EXCEPTION 'ایمیل مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_self THEN
    IF v_phone IS NOT NULL OR v_email IS NOT NULL OR p->>'owner_password_verifier' IS NOT NULL THEN
      RAISE EXCEPTION 'برای مالکیت خودتان اطلاعات حساب دیگری را وارد نکنید.' USING ERRCODE='22023';
    END IF;
    SELECT id,phone,email INTO v_owner,v_phone,v_email FROM public.local_users
      WHERE id=app.current_user_id() AND disabled_at IS NULL AND NOT self_registered_unverified;
    IF NOT FOUND THEN RAISE EXCEPTION 'حساب مدیر برای مالکیت فروشگاه تأیید نشده است.' USING ERRCODE='22023'; END IF;
  END IF;
  IF v_phone IS NULL AND v_email IS NULL THEN RAISE EXCEPTION 'شماره همراه یا ایمیل مالک را وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'support_phone', '')), '') IS NOT NULL AND v_support IS NULL THEN RAISE EXCEPTION 'شماره همراه مربی درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_support IS NOT NULL AND v_support = v_phone THEN RAISE EXCEPTION 'مالک نمی‌تواند مربی فروشگاه خودش باشد.' USING ERRCODE = '22023'; END IF;
  IF v_billing NOT IN ('trial', 'managed') THEN RAISE EXCEPTION 'نوع اشتراک نامعتبر است.' USING ERRCODE = '22023'; END IF;
  v_days := CASE WHEN v_billing = 'trial' THEN coalesce((p ->> 'trial_days')::integer, extract(day FROM app.trial_length())::integer) END;
  IF v_billing = 'trial' AND v_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'دوره رایگان ۱ تا ۹۰ روز است.' USING ERRCODE = '22023'; END IF;

  INSERT INTO public.sellers (name, industry, city) VALUES (v_name, v_industry, v_city) RETURNING id INTO v_seller;
  IF NOT v_self THEN
    BEGIN
      v_owner := app.operator_login_for(v_phone, v_email);
    EXCEPTION WHEN invalid_parameter_value THEN
      RAISE EXCEPTION 'اطلاعات مالک با حساب قبلی یکسان نیست یا هویت او تأیید نشده است. برای حساب خودتان گزینه مالکیت مدیر را انتخاب کنید.' USING ERRCODE='22023';
    END;
  END IF;
  IF v_term IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_owner::text || lower(v_name), 9025));
    IF EXISTS(SELECT FROM public.seller_members m JOIN public.sellers s ON s.id=m.seller_id
        WHERE m.user_id=v_owner AND m.role='owner' AND m.status='active' AND lower(s.name)=lower(v_name) AND s.status='active') THEN
      RAISE EXCEPTION 'فروشگاهی با همین نام برای این مالک وجود دارد. برای تمدید از فهرست فروشگاه‌ها استفاده کنید.' USING ERRCODE='22023';
    END IF;
    IF v_billing<>'managed' THEN RAISE EXCEPTION 'دوره را مدیر تعیین می‌کند.' USING ERRCODE='22023'; END IF;
    PERFORM public.operator_apply_term(v_seller,v_term,NULL);
    IF p->>'owner_password_verifier' IS NOT NULL AND EXISTS (SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN
      RAISE EXCEPTION 'مالک حساب دارد. پس از بررسی شناسه، گزینه حساب دارای رمز را فعال کنید.' USING ERRCODE='22023';
    END IF;
  END IF;
  PERFORM app.password_provision(v_owner,p->>'owner_password_verifier');
  IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN RAISE EXCEPTION 'مالک هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
  IF v_self THEN
    IF v_term IS NULL THEN RAISE EXCEPTION 'دوره را انتخاب کنید.' USING ERRCODE='22023'; END IF;
    INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  ELSIF v_term IS NOT NULL AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=v_owner) THEN
    RAISE EXCEPTION 'برای مالکیت مدیر از گزینه خودم مالک این کسب‌وکار هستم استفاده کنید.' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_owner, 'owner', 'active', NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_owner AND x.status = 'active' AND x.is_default));
  IF v_billing = 'trial' THEN
    INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES (v_seller, 'standard', now() + make_interval(days => v_days));
  END IF;
  IF v_term IS NOT NULL AND v_support IS NOT NULL AND EXISTS(SELECT FROM public.local_users WHERE phone=v_support AND self_registered_unverified) THEN
    RAISE EXCEPTION 'هویت حساب مربی تأیید نشده است. مربی را بعد از بررسی تخصیص دهید.' USING ERRCODE='22023';
  END IF;
  SELECT u.id INTO v_sup FROM public.local_users u JOIN app.kimia_team t ON u.id=t.user_id
    WHERE u.phone=v_support AND t.kind='agent' AND t.enabled AND u.disabled_at IS NULL;
  IF v_sup IS NOT NULL THEN
    PERFORM public.kimia_team_change('assign',jsonb_build_object('person',v_sup,'store',v_seller));
  ELSE
    v_sup := app.operator_support_member(v_seller, v_support);
  END IF;
  IF v_sup IS NOT NULL THEN
   IF v_term IS NOT NULL AND p->>'support_password_verifier' IS NOT NULL AND EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN
     RAISE EXCEPTION 'مربی حساب دارد. پس از بررسی شماره، گزینه حساب دارای رمز مربی را فعال کنید.' USING ERRCODE='22023';
   END IF;
   PERFORM app.password_provision(v_sup,p->>'support_password_verifier');
   IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN RAISE EXCEPTION 'مربی هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
  END IF;
  IF NOT v_self THEN
    INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  END IF;
  PERFORM app.audit_append(v_seller, 'store.created_by_operator', 'seller', v_seller, NULL,
    jsonb_build_object('billing', v_billing, 'trial_days', v_days, 'industry', v_industry, 'support', v_sup IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.create', jsonb_build_object('seller_id', v_seller, 'name', v_name, 'billing', v_billing, 'trial_days', v_days, 'industry', v_industry));
  RETURN jsonb_build_object('seller_id', v_seller, 'created', true, 'owner_login', coalesce(v_phone, v_email));
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها نامعتبر است.' USING ERRCODE = '22023';
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_support(p_seller uuid, p_phone text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_phone text := app.normalize_phone(nullif(btrim(coalesce(p_phone, '')), '')); v_user uuid;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sellers WHERE id = p_seller) THEN RAISE EXCEPTION 'فروشگاه پیدا نشد.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p_phone, '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه مربی درست نیست.' USING ERRCODE = '22023'; END IF;
  v_user := app.operator_support_member(p_seller, v_phone);
  PERFORM app.audit_append(p_seller, 'store.support_set_by_operator', 'seller', p_seller, NULL, jsonb_build_object('support', v_user IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.support', jsonb_build_object('seller_id', p_seller, 'removed', v_user IS NULL));
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_support_password(p_seller uuid,p_phone text,p_verifier text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 PERFORM public.operator_set_support(p_seller,p_phone);
 IF nullif(btrim(p_phone),'') IS NOT NULL THEN
  u:=app.local_user_by(app.normalize_phone(p_phone));
  PERFORM app.password_provision(u,p_verifier);
  IF NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN RAISE EXCEPTION 'مربی هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
 END IF;
END $$;

CREATE OR REPLACE FUNCTION public.profit_leaks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date := p_as_of - 29; v_stale jsonb; v_loss jsonb; v_disc jsonb; v_credit jsonb;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه (و مربی‌اش) نشتی سود را می‌بیند.' USING ERRCODE = '42501'; END IF;

  WITH sold AS (
    SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
     WHERE i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
     GROUP BY 1
  ), s AS (
    SELECT l.product_name, l.sku, l.sale_price, l.cost_price, l.replacement_cost, l.below_cost, l.price_to_keep_margin, sold.units,
           round((l.replacement_cost - l.cost_price) * sold.units) AS amount
      FROM public.lagging_prices() l JOIN sold ON sold.product_id = l.product_id
     WHERE l.replacement_cost > l.cost_price AND sold.units > 0
  )
  SELECT jsonb_build_object('key', 'stale_prices', 'amount', coalesce(sum(amount), 0), 'count', count(*),
           'below_cost', count(*) FILTER (WHERE below_cost),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product_name, 'sku', x.sku, 'price', x.sale_price,
              'new_cost', x.replacement_cost, 'price_to_keep_margin', x.price_to_keep_margin, 'units', x.units, 'amount', x.amount, 'below_cost', x.below_cost)
              ORDER BY x.amount DESC) FROM (SELECT * FROM s ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', '(purchase price now − cost on the books) × units sold in 30 days', 'link', '/pricing#lag-h')
    INTO v_stale FROM s;

  WITH l AS (
    SELECT p.name AS product, it.net_profit, it.quantity FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     WHERE it.net_profit < 0 AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), byp AS (SELECT product, sum(-net_profit) AS amount, sum(quantity) AS units, count(*) AS lines FROM l GROUP BY 1)
  SELECT jsonb_build_object('key', 'loss_lines', 'amount', coalesce(round(sum(amount)), 0), 'count', coalesce(sum(lines), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product, 'units', x.units, 'amount', round(x.amount)) ORDER BY x.amount DESC)
             FROM (SELECT * FROM byp ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', 'lines of valid invoices with net profit below zero, 30 days', 'link', '/products')
    INTO v_loss FROM byp;

  WITH b AS (SELECT * FROM public.team_scoreboard(v_from, p_as_of) WHERE user_id IS NOT NULL),
  st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b),
  hi AS (
    SELECT b.*, st.share AS store_share, round((b.discount_share - st.share) * (b.revenue + b.manual_discount)) AS excess
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03
  )
  SELECT jsonb_build_object('key', 'manual_discounts', 'amount', coalesce(sum(excess), 0), 'count', count(*),
           'store_share', (SELECT round(share, 4) FROM st),
           'examples', coalesce(jsonb_agg(jsonb_build_object('member', coalesce(display_name, CASE WHEN role = 'owner' THEN 'مالک' ELSE 'کارمند' END),
              'discount', manual_discount, 'share', discount_share, 'excess', excess) ORDER BY excess DESC), '[]'),
           'rule', 'members whose hand-given discounts are over twice the store''s share and over 3% of their gross: the part above the store''s share',
           'link', '/goal#team-h')
    INTO v_disc FROM hi;

  -- 0183: old credit comes from the books, which are the owner's: the supporter sees it empty, marked so
  IF app.current_seller_role() = 'owner' THEN
    WITH c AS (SELECT * FROM public.credit_cost(p_as_of, NULL) WHERE receivable > 0 AND receivable_age_days > 30)
    SELECT jsonb_build_object('key', 'credit', 'amount', coalesce(round(sum(receivable_value_lost)), 0), 'count', count(*),
             'cash', coalesce(round(sum(receivable)), 0),
             'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('customer', x.customer_name, 'receivable', round(x.receivable), 'days', round(x.receivable_age_days)) ORDER BY x.receivable DESC)
               FROM (SELECT * FROM c ORDER BY receivable DESC LIMIT 3) x), '[]'),
             'rule', 'unpaid customer balances older than 30 days; amount = what the wait already cost at the store''s monthly rate',
             'link', '/accounting?tab=reports')
      INTO v_credit FROM c;
  ELSE
    v_credit := jsonb_build_object('key', 'credit', 'amount', 0, 'count', 0, 'cash', 0, 'examples', '[]'::jsonb, 'owner_only', true,
                                   'rule', 'from the books: the owner''s only', 'link', NULL);
  END IF;

  RETURN jsonb_build_object('as_of', p_as_of, 'from', v_from,
    'leaks', jsonb_build_array(v_stale, v_loss, v_disc, v_credit),
    'total', (v_stale ->> 'amount')::numeric + (v_loss ->> 'amount')::numeric + (v_disc ->> 'amount')::numeric + (v_credit ->> 'amount')::numeric);
END
$function$;

CREATE OR REPLACE FUNCTION public.purchase_savings(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_owner boolean := app.current_seller_role() = 'owner';
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش این فهرست را می‌بینند.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT jsonb_build_object('as_of', p_as_of, 'monthly', coalesce(sum(g.monthly), 0), 'products', count(*), 'owner_only_details', NOT v_owner,
      'rule', 'last purchase cost (posted, 180 days) over another supplier''s lowest by more than 3%: (last − lowest) × units sold a month (90 days ÷ 3)',
      'items', coalesce(jsonb_agg(jsonb_build_object('product', pr.name, 'monthly', g.monthly, 'units_month', g.units_month)
                 || CASE WHEN v_owner THEN jsonb_build_object('last_cost', g.last_cost, 'best_cost', g.best_cost, 'best_date', g.best_date,
                      'last_supplier', (SELECT s.name FROM public.suppliers s WHERE s.id = g.last_supplier),
                      'best_supplier', (SELECT s.name FROM public.suppliers s WHERE s.id = g.best_supplier)) ELSE '{}'::jsonb END
               ORDER BY g.monthly DESC), '[]'::jsonb))
    FROM app.purchase_gaps(p_as_of) g JOIN public.products pr ON pr.id = g.product_id);
END
$function$;

CREATE OR REPLACE FUNCTION public.stockout_report(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش این گزارش را می‌بینند.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT jsonb_build_object('as_of', p_as_of, 'lost_90', coalesce(sum(x.lost_profit), 0), 'products', count(*),
      'out_now', count(*) FILTER (WHERE x.out_now),
      'rule', 'products whose stock is tracked (a receipt recorded, never below zero in 90 days): days out all day × units a day on in-stock days × profit a unit (its own invoices, else price − cost)',
      'items', coalesce(jsonb_agg(jsonb_build_object('product', p.name, 'sku', p.sku, 'out_days', x.out_days, 'in_days', x.in_days,
                 'velocity', x.velocity, 'unit_profit', x.unit_profit, 'lost', x.lost_profit, 'out_now', x.out_now, 'last_out', x.last_out)
               ORDER BY x.lost_profit DESC), '[]'::jsonb))
    FROM app.stockout_losses(p_as_of) x JOIN public.products p ON p.id = x.product_id);
END
$function$;

CREATE OR REPLACE FUNCTION public.support_activate_subscription(payment uuid)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); p public.billing_payments%ROWTYPE; term_end timestamptz; greatest_start timestamptz; previous_flag text:=current_setting('app.activating_subscription',true);
BEGIN
 IF EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND 'activation'=ANY(m.support_blocks)) OR app.current_seller_role() IS DISTINCT FROM 'support' OR NOT EXISTS
 (SELECT FROM public.my_support_stores() WHERE seller_id=sid) THEN
   RAISE EXCEPTION 'فعال‌سازی فقط برای مربی همین فروشگاه مجاز است.' USING ERRCODE='42501';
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
   IF person IS NOT NULL AND NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=sid AND user_id=person AND role='support') THEN RAISE EXCEPTION 'مربی متعلق به این فروشگاه نیست'; END IF;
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

CREATE OR REPLACE FUNCTION public.support_permissions(person uuid,blocked text[],entry boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller();
BEGIN
 PERFORM app.acc_require_owner();
 IF blocked IS NULL OR entry IS NULL OR array_position(blocked,NULL) IS NOT NULL OR NOT blocked <@
 ARRAY['today','goal','customers','sales','products','finance','tax','marketing','market','assistant','status','import','accounting','settings','activation','tasks','export','reports'] THEN RAISE EXCEPTION 'مجوز نامعتبر'; END IF;
 UPDATE public.seller_members SET support_blocks=blocked,support_data=entry
 WHERE seller_id=sid AND user_id=person AND role='support' AND status='active';
 IF NOT FOUND THEN RAISE EXCEPTION 'مربی فعال نیست'; END IF;
 PERFORM app.audit_append(sid,'team.support_permissions','team',person,NULL,jsonb_build_object('blocked',blocked,'entry',entry));
END
$$;

CREATE OR REPLACE FUNCTION public.support_task_done(p_key text, p_period date, p_minutes integer, p_note text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller();
BEGIN
  IF EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND 'tasks'=ANY(m.support_blocks)) OR NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش کار مربیگری ثبت می‌کنند.' USING ERRCODE = '42501'; END IF;
  IF p_key !~ '^[a-z_]{2,40}$' OR p_period IS NULL OR p_period > (now() AT TIME ZONE app.business_tz())::date + 7 THEN
    RAISE EXCEPTION 'کار نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF p_minutes IS NOT NULL AND p_minutes NOT BETWEEN 0 AND 600 THEN RAISE EXCEPTION 'دقیقه بین ۰ و ۶۰۰ باشد.' USING ERRCODE = '22023'; END IF;
  INSERT INTO public.support_task_log (seller_id, task_key, period, done_by, minutes, note)
  VALUES (v_seller, p_key, p_period, app.current_user_id(), p_minutes, nullif(left(btrim(coalesce(p_note, '')), 500), ''))
  ON CONFLICT (seller_id, task_key, period) DO NOTHING;
END
$function$;

CREATE OR REPLACE FUNCTION public.support_tasks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_week date := app.week_start(p_as_of); v_tasks jsonb := '[]'; v_full boolean;
  v_last timestamptz; v_before integer; g public.profit_goals%ROWTYPE; v_actual numeric; v_pace numeric;
  v_wait_c integer; v_wait_s integer; v_wait_b integer; v_stopped numeric; v_inq integer; v_cart integer; v_ends timestamptz;
  v_sold integer; v_nocost integer; v_cust integer; v_reach integer; v_late boolean; v_wait interval; v_rec jsonb;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش کارهای مربی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  -- «همراه» (or a store the operator runs): the supporter does the work
  v_full := coalesce(public.store_support_level() IN ('standard', 'dedicated'), true);

  -- daily: no sale recorded in 2 days, while there were sales in the 30 before
  SELECT max(i.purchased_at) INTO v_last FROM public.v_valid_invoices i WHERE i.purchased_at < app.day_start(p_as_of + 1);
  SELECT count(*) INTO v_before FROM public.v_valid_invoices i
   WHERE i.purchased_at >= app.day_start(p_as_of - 31) AND i.purchased_at < app.day_start(p_as_of - 1);
  IF v_before > 0 AND (v_last IS NULL OR v_last < app.day_start(p_as_of - 1)) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'no_sales', 'kind', 'daily', 'priority', 2, 'link', '/sell',
      'title', 'فروشی ثبت نشده است',
      'why', format('آخرین فروش ثبت‌شده %s روز پیش است، در حالی که در ۳۰ روز قبل از آن %s فروش ثبت شد.',
                    (p_as_of - (v_last AT TIME ZONE app.business_tz())::date), v_before),
      'action', CASE WHEN v_full THEN 'از مالک یا کارمند بپرسید؛ اگر فاکتور یا فایل فروش دادند، خودتان وارد کنید.' ELSE 'به مالک یادآوری کنید که فروش‌ها را ثبت کند.' END);
  END IF;

  -- 0196: daily: sales recorded in part in the last 14 days — busy days of the store without an invoice, or cash
  -- counted over the books (a sale without its invoice); the goal and the guarantee are judged on recorded sales
  v_rec := app.recording_check(p_as_of - 14, p_as_of - 1);
  IF coalesce((v_rec ->> 'silent_n')::integer, 0) > 0 OR coalesce((v_rec ->> 'cash_over_found')::boolean, false) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'recording_gap', 'kind', 'daily', 'priority', 1, 'link', '/goal#recording-h',
      'title', 'فروش کامل ثبت نشده است',
      'why', concat_ws(' ',
        CASE WHEN (v_rec ->> 'silent_n')::integer > 0 THEN format('در ۱۴ روز اخیر %s روز که فروشگاه معمولاً دست‌کم ۳ فاکتور دارد، بی‌فاکتور مانده است.', (v_rec ->> 'silent_n')::integer) END,
        CASE WHEN (v_rec ->> 'cash_over_found')::boolean THEN 'شمارش صندوق بیشتر از دفتر بوده است؛ یعنی فروشی بی‌فاکتور مانده.' END,
        'هدف و ضمانت هدف فقط با فروش ثبت‌شده سنجیده می‌شوند.'),
      'action', CASE WHEN v_full THEN 'فاکتورهای آن روزها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'از مالک بخواهید فروش آن روزها را ثبت کند.' END);
  END IF;

  -- daily: behind the running goal
  SELECT pg.* INTO g FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NOT NULL THEN
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of + 1);
    -- 0190: watched against an internal target 10% above the goal, so a slip shows long before the goal is at risk;
    -- the daily quota is what each remaining day must bring to get back on that line
    v_pace := g.target_profit * app.gs_line() * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
    IF v_pace > 0 AND v_actual < 0.97 * v_pace AND p_as_of - g.month_start >= app.gs_start_day() - 1 THEN
      v_late := NOT EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.task_key = 'goal_behind' AND l.period BETWEEN p_as_of - app.gs_urgent_days() AND p_as_of);
      v_tasks := v_tasks || jsonb_build_object('key', 'goal_behind', 'kind', 'daily',
        'priority', CASE WHEN v_late AND p_as_of - g.month_start >= app.gs_start_day() + app.gs_urgent_days() - 1 THEN 0 ELSE 1 END, 'link', '/goal?tab=how',
        'title', CASE WHEN v_late AND p_as_of - g.month_start >= app.gs_start_day() + app.gs_urgent_days() - 1 THEN 'فوری: ' || app.gs_urgent_days() || ' روز بدون جبران؛ عقب‌تر از برنامه هدف' ELSE 'عقب‌تر از برنامه هدف سود (با حاشیه ' || app.gs_margin_pct() || '٪)' END,
        'why', format('سود تا امروز %s تومان؛ برای هدف به‌اضافه %s٪ حاشیه باید حدود %s تومان می‌بود (%s٪). از امروز روزی %s تومان لازم است؛ میانگین تا حالا روزی %s تومان بوده.',
                      to_char(round(v_actual), 'FM999,999,999,999'), app.gs_margin_pct(), to_char(round(v_pace), 'FM999,999,999,999'), round(v_actual / v_pace * 100),
                      to_char(round(greatest(g.target_profit * app.gs_line() - v_actual, 0) / greatest(g.month_end - p_as_of, 1)), 'FM999,999,999,999'),
                      to_char(round(v_actual / greatest(p_as_of - g.month_start + 1, 1)), 'FM999,999,999,999')),
        'action', CASE WHEN v_full THEN 'سهمیه امروز «نقشه جبران» در صفحه «هدف سود» را اجرا کنید و کارهای تأییدی را برای مالک بگذارید.'
                       ELSE 'سهمیه امروز «نقشه جبران» صفحه «هدف سود» را برای مالک بفرستید و پیگیری کنید.' END);
    END IF;
  END IF;

  -- daily: decisions waiting for the owner (0190: one day on «همراه», where the supporter prepares them; else 2)
  v_wait := CASE WHEN v_full THEN interval '1 day' ELSE interval '2 days' END;
  SELECT count(*) INTO v_wait_c FROM public.campaigns c WHERE c.status = 'pending_approval' AND c.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_s FROM public.smart_suggestions s WHERE s.status = 'pending_approval' AND s.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_b FROM public.bundle_offers b WHERE b.status = 'proposed' AND b.created_at < now() - v_wait;
  IF v_wait_c + v_wait_s + v_wait_b > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'waiting', 'kind', 'daily', 'priority', 1, 'link', '/',
      'title', 'تصمیم‌های منتظر مالک',
      'why', format('%s کمپین، %s پیشنهاد و %s بسته بیش از %s روز منتظر تأیید مالک است.', v_wait_c, v_wait_s, v_wait_b, extract(day FROM v_wait)),
      'action', 'به مالک یادآوری کنید (بله یا تماس)؛ تأیید فقط با خود مالک است.');
  END IF;

  -- daily: the scheduler stopped
  v_stopped := public.worker_stopped_minutes();
  IF v_stopped IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'system', 'kind', 'daily', 'priority', 1, 'link', '/status',
      'title', 'کارهای خودکار متوقف است',
      'why', format('زمان‌بند %s دقیقه است کار نکرده؛ تحلیل شبانه و پیام‌ها ساخته نمی‌شوند.', round(v_stopped)),
      'action', 'به مدیر سرویس خبر بدهید.');
  END IF;

  -- daily: follow-ups left open
  SELECT count(*) INTO v_inq FROM public.inquiries q WHERE q.status = 'open' AND q.created_at < now() - interval '2 days';
  SELECT count(*) INTO v_cart FROM public.abandoned_checkouts a WHERE a.status = 'open' AND a.created_at < now() - interval '2 days';
  IF v_inq + v_cart > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'followups', 'kind', 'daily', 'priority', 2, 'link', '/inquiries',
      'title', 'پیگیری‌های باز',
      'why', format('%s استعلام و %s سبد خرید سایت بیش از ۲ روز بی‌پاسخ مانده است.', v_inq, v_cart),
      'action', CASE WHEN v_full THEN 'خودتان پیگیری کنید و نتیجه را ثبت کنید.' ELSE 'به کارمند فروش یادآوری کنید.' END);
  END IF;

  -- daily: the subscription ends soon
  SELECT greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) INTO v_ends FROM public.subscriptions s;
  IF v_ends IS NOT NULL AND v_ends > now() AND v_ends < now() + interval '10 days' THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'renewal', 'kind', 'daily', 'priority', 3, 'link', '/billing',
      'title', 'اشتراک رو به پایان',
      'why', format('اشتراک %s روز دیگر تمام می‌شود.', ceil(extract(epoch FROM v_ends - now()) / 86400)),
      'action', 'به مالک خبر بدهید؛ پرداخت فقط با مالک است.');
  END IF;

  -- weekly
  IF g.id IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'goal_report', 'kind', 'weekly', 'priority', 2, 'link', '/goal',
      'title', 'گزارش یک‌خطی هدف برای مالک',
      'why', format('سود تا امروز %s تومان از هدف %s تومان.', to_char(round(v_actual), 'FM999,999,999,999'), to_char(round(g.target_profit), 'FM999,999,999,999')),
      'action', 'یک خط پیشرفت هدف و کار مهم هفته بعد را برای مالک بفرستید.');
  END IF;
  v_tasks := v_tasks || jsonb_build_object('key', 'tools_review', 'kind', 'weekly', 'priority', 3, 'link', '/goal?tab=history',
    'title', 'مرور کارنامه ابزارها',
    'why', 'کدام ابزار استفاده نشد یا کمتر از قولش آورد.',
    'action', CASE WHEN v_full THEN 'یک یا دو کار هفته بعد را آماده کنید و برای تأیید مالک بگذارید.' ELSE 'یک یا دو کار هفته بعد را به مالک پیشنهاد بدهید.' END);

  SELECT count(*), count(*) FILTER (WHERE p.cost_price = 0) INTO v_sold, v_nocost FROM public.products p
   WHERE p.id IN (SELECT it.product_id FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
                   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1));
  SELECT count(*), count(*) FILTER (WHERE coalesce(c.phone, '') <> '' AND c.marketing_consent AND NOT c.archived_for_marketing)
    INTO v_cust, v_reach FROM public.customers c WHERE c.erased_at IS NULL;
  IF v_nocost > 0 OR v_cust - v_reach > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'data_quality', 'kind', 'weekly', 'priority', 2, 'link', '/products',
      'title', 'کیفیت داده',
      'why', format('%s کالای فروخته‌شده بدون قیمت خرید؛ %s مشتری بدون شماره یا اجازه پیامک (از %s).', v_nocost, v_cust - v_reach, v_cust),
      'action', CASE WHEN v_full THEN 'قیمت‌های خرید و شماره‌ها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'فهرست را برای مالک بفرستید.' END);
  END IF;
  IF v_full THEN
    v_tasks := v_tasks
      || jsonb_build_object('key', 'data_entry', 'kind', 'weekly', 'priority', 2, 'link', '/import',
           'title', 'ورود داده عقب‌مانده', 'why', 'فاکتورهای کاغذی، فایل‌های فروش و مشتری‌های تازه این هفته.',
           'action', 'از مالک بگیرید و وارد کنید (با اجازه مالک در «تیم»).')
      || jsonb_build_object('key', 'campaign_draft', 'kind', 'weekly', 'priority', 2, 'link', '/',
           'title', 'پیش‌نویس کمپین هفته', 'why', 'یک کمپین سودآور برای این هفته، از پیشنهادهای آپ.',
           'action', 'آماده کنید و برای تأیید مالک بگذارید؛ ارسال فقط با مالک است.')
      || jsonb_build_object('key', 'review_call', 'kind', 'weekly', 'priority', 1, 'link', '/goal',
           'title', 'بازبینی هفتگی با مالک', 'why', 'پیشرفت هدف، تصمیم‌های منتظر و کار هفته بعد.',
           'action', 'یک تماس یا پیام کوتاه با مالک.');
  END IF;

  -- done: weekly in this week; daily today, or within 3 days (no nagging about the same thing)
  RETURN jsonb_build_object('as_of', p_as_of, 'week', v_week, 'full', v_full, 'tasks', (
    SELECT coalesce(jsonb_agg(t || jsonb_build_object('period', CASE WHEN t ->> 'kind' = 'weekly' THEN v_week ELSE p_as_of END,
             'done', (SELECT jsonb_build_object('at', l.done_at, 'minutes', l.minutes, 'note', l.note, 'period', l.period)
                        FROM public.support_task_log l WHERE l.task_key = t ->> 'key'
                         AND CASE WHEN t ->> 'kind' = 'weekly' THEN l.period = v_week ELSE l.period BETWEEN p_as_of - 2 AND p_as_of END
                       ORDER BY l.period DESC LIMIT 1))
           ORDER BY (t ->> 'kind') = 'weekly', (t ->> 'priority')::integer, t ->> 'key'), '[]')
      FROM jsonb_array_elements(v_tasks) t),
    'rule', 'daily tasks appear only when their signal holds; weekly from Saturday; a daily task done in the last 3 days shows as done');
END
$function$;

CREATE OR REPLACE FUNCTION public.tax_invoice_lines(p_from date, p_to date)
 RETURNS TABLE (invoice_id uuid, order_number text, purchased_at timestamptz, buyer_type smallint, buyer_tax_id text, buyer_name text,
                product_name text, sstid text, quantity integer, unit_price numeric, line_discount numeric, line_net numeric,
                vat_rate numeric, invoice_tax_recorded numeric, invoice_total numeric, missing text[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_rate numeric;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و مربی‌اش گزارش مالیاتی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  IF p_to < p_from OR p_to - p_from > 370 THEN RAISE EXCEPTION 'بازه حداکثر یک سال است.' USING ERRCODE = '22023'; END IF;
  SELECT t.vat_rate INTO v_rate FROM public.seller_tax_profiles t WHERE t.seller_id = v_seller;
  RETURN QUERY
  SELECT v.id, v.order_number, v.purchased_at,
         (CASE WHEN c.tax_id IS NOT NULL THEN 1 ELSE 2 END)::smallint,
         c.tax_id, nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''),
         p.name, p.tax_sstid, ii.quantity, ii.unit_price, ii.discount_amount, ii.quantity * ii.unit_price - ii.discount_amount,
         coalesce(p.vat_rate, v_rate), v.tax_amount, v.total_amount,
         array_remove(ARRAY[CASE WHEN p.tax_sstid IS NULL THEN 'sstid' END, CASE WHEN v_rate IS NULL AND p.vat_rate IS NULL THEN 'vat_rate' END], NULL)
  FROM public.v_valid_invoices v
  JOIN public.invoice_items ii ON ii.seller_id = v.seller_id AND ii.invoice_id = v.id
  JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
  LEFT JOIN public.customers c ON c.seller_id = v.seller_id AND c.id = v.customer_id AND c.erased_at IS NULL
  WHERE v.seller_id = v_seller AND v.purchased_at >= app.day_start(p_from) AND v.purchased_at < app.day_start(p_to + 1)
  ORDER BY v.purchased_at, v.order_number, p.name;
END
$function$;

CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff', 'support') THEN RAISE EXCEPTION 'نقش باید «مالک»، «کارمند» یا «مربی» باشد.' USING ERRCODE = '22023'; END IF;
  -- an email or a mobile number (0120)
  IF position('@' IN coalesce(v_email, '')) > 0 THEN
    IF v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' OR length(v_email) > 254 THEN
      RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  ELSIF app.normalize_phone(v_email) IS NOT NULL THEN
    INSERT INTO public.local_users (phone) VALUES (app.normalize_phone(v_email)) ON CONFLICT (phone) DO NOTHING;
  ELSE
    RAISE EXCEPTION 'ایمیل یا شماره همراه درست نیست.' USING ERRCODE = '22023';
  END IF;
  v_user := app.local_user_by(v_email);
  IF EXISTS(SELECT FROM public.local_users WHERE id=v_user AND self_registered_unverified) THEN
    RAISE EXCEPTION 'حساب ثبت‌نام مستقل نیاز به احراز هویت توسط مدیر دارد' USING ERRCODE='22023';
  END IF;
  IF v_user = app.current_user_id() THEN
    RAISE EXCEPTION 'نقش خودتان را از اینجا نمی‌توانید تغییر دهید.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_user, p_role, 'active',
          NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
  ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active';
  PERFORM app.audit_append(v_seller, 'team.invited', 'team', v_user, NULL, jsonb_build_object('role', p_role));
  RETURN v_user;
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
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اجازه مربی را تعیین می‌کند.' USING ERRCODE = '42501'; END IF;
  SELECT p.support INTO v_tier FROM public.subscriptions s JOIN public.billing_plans p ON p.key = s.plan_key WHERE s.seller_id = v_seller;
  UPDATE public.seller_members SET support_data = p_on WHERE seller_id = v_seller AND user_id = p_user AND role = 'support';
  IF NOT FOUND THEN RAISE EXCEPTION 'این شخص مربی این فروشگاه نیست.' USING ERRCODE = 'P0002'; END IF;
  PERFORM app.audit_append(v_seller, CASE WHEN p_on THEN 'team.support_data_on' ELSE 'team.support_data_off' END, 'team', p_user, NULL, NULL);
END
$function$;

-- +migrate Down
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

CREATE OR REPLACE FUNCTION app.kimia_member_guard() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status='active' AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=NEW.user_id)
   AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=NEW.user_id)
   AND NOT (TG_OP='INSERT' AND NEW.role='owner' AND NEW.user_id IS NOT DISTINCT FROM app.current_user_id()
     AND EXISTS (SELECT FROM public.operator_store_creations c WHERE c.seller_id=NEW.seller_id AND c.created_by=NEW.user_id)) THEN
   RAISE EXCEPTION 'حساب مستقل مدیر را نمی‌توان عضو فروشگاه کرد' USING ERRCODE='42501';
 END IF;
 IF NEW.status='active' AND EXISTS(SELECT FROM app.kimia_team WHERE user_id=NEW.user_id)
   AND (NEW.role<>'support' OR NOT EXISTS(
     SELECT FROM app.kimia_team t JOIN app.kimia_assignments a ON a.person=t.user_id
      WHERE t.user_id=NEW.user_id AND t.enabled AND t.kind='agent' AND a.store=NEW.seller_id AND a.assigned AND NOT a.paused
   )) THEN RAISE EXCEPTION 'تخصیص فعال پشتیبان لازم است' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END $$;

CREATE OR REPLACE FUNCTION app.operator_support_member(p_seller uuid, p_phone text)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE v_user uuid;
BEGIN
  IF p_phone IS NOT NULL THEN
    v_user := app.operator_login_for(p_phone, NULL);
    IF EXISTS (SELECT 1 FROM public.seller_members WHERE seller_id = p_seller AND user_id = v_user AND role <> 'support' AND status = 'active') THEN
      RAISE EXCEPTION 'این شماره مالک یا کارمند همین فروشگاه است و نمی‌تواند پشتیبانش باشد.' USING ERRCODE = '22023';
    END IF;
  END IF;
  UPDATE public.seller_members SET status = 'revoked'
   WHERE seller_id = p_seller AND role = 'support' AND status = 'active' AND user_id IS DISTINCT FROM v_user;
  IF v_user IS NOT NULL THEN
    INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
    VALUES (p_seller, v_user, 'support', 'active',
            NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
    ON CONFLICT (seller_id, user_id) DO UPDATE SET role = 'support', status = 'active';
  END IF;
  RETURN v_user;
END
$function$;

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

CREATE OR REPLACE FUNCTION public.goal_costs(p_start date, p_end date, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_owner boolean := app.current_seller_role() = 'owner'; v_to date := least(p_as_of, p_end); v_days integer; v_all integer;
  v_profit numeric; v_exp numeric := 0; v_entries integer := 0; v_fixed numeric; v_src text; v_period_exp numeric; v_rises jsonb := '[]';
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش هزینه‌ها را می‌بینند.' USING ERRCODE = '42501'; END IF;
  IF p_start IS NULL OR p_end < p_start OR v_to < p_start THEN RETURN NULL; END IF;
  v_days := v_to - p_start + 1; v_all := p_end - p_start + 1;
  SELECT coalesce(sum(i.net_profit), 0) INTO v_profit FROM public.v_valid_invoices i
   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_start) AND i.purchased_at < app.day_start(v_to + 1);
  SELECT a.monthly_fixed_costs INTO v_fixed FROM public.analytics_settings a;
  IF v_owner THEN
    SELECT coalesce(sum(l.debit - l.credit), 0), count(DISTINCT e.id) INTO v_exp, v_entries
      FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
      JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
     WHERE a.type = 'expense' AND a.kind NOT IN ('cogs', 'inventory_adjustment') AND e.entry_date BETWEEN p_start AND v_to;
    -- what rose: an expense account's 30-day rate now against the 90 days before (from 14 days in; at least 10% and 100,000)
    IF v_days >= 14 THEN
      SELECT coalesce(jsonb_agg(jsonb_build_object('account', x.name, 'now_monthly', round(x.now30), 'before_monthly', round(x.before30)) ORDER BY x.now30 - x.before30 DESC), '[]')
        INTO v_rises
        FROM (SELECT a.name,
                     sum(l.debit - l.credit) FILTER (WHERE e.entry_date BETWEEN p_start AND v_to) * 30.0 / v_days AS now30,
                     coalesce(sum(l.debit - l.credit) FILTER (WHERE e.entry_date BETWEEN p_start - 90 AND p_start - 1), 0) / 3.0 AS before30
                FROM public.acc_lines l JOIN public.acc_entries e ON e.seller_id = l.seller_id AND e.id = l.entry_id
                JOIN public.acc_accounts a ON a.seller_id = l.seller_id AND a.id = l.account_id
               WHERE a.type = 'expense' AND a.kind NOT IN ('cogs', 'inventory_adjustment') AND e.entry_date BETWEEN p_start - 90 AND v_to
               GROUP BY a.id, a.name) x
       WHERE x.now30 > x.before30 * 1.1 AND x.now30 - x.before30 >= 100000;
    END IF;
  END IF;
  v_src := CASE WHEN v_entries > 0 THEN 'books' WHEN coalesce(v_fixed, 0) > 0 THEN 'fixed' ELSE 'none' END;
  IF v_src = 'fixed' THEN v_exp := round(v_fixed * v_days / 30.44); END IF;
  v_period_exp := CASE v_src WHEN 'books' THEN round(v_exp * v_all / v_days) WHEN 'fixed' THEN round(v_fixed * v_all / 30.44) END;
  RETURN jsonb_build_object('from', p_start, 'to', v_to, 'days', v_days, 'period_days', v_all, 'profit', round(v_profit),
    'source', v_src, 'expenses', round(v_exp), 'after', round(v_profit - v_exp), 'fixed_monthly', v_fixed,
    'period_expenses', v_period_exp, 'books_owner_only', NOT v_owner, 'rises', v_rises,
    'rule', 'profit = the goal''s (valid completed invoices); expenses = expense accounts of the books in the same days, cost of goods left out (it is in the profit); without entries: the monthly fixed costs × days ÷ 30.44; for the whole period: at the same daily rate');
END
$function$;

CREATE OR REPLACE FUNCTION public.goal_recording(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش این بررسی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  SELECT min(pg.month_start) INTO v_from FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of;
  v_from := coalesce(v_from, p_as_of - 30);
  IF v_from > p_as_of - 1 THEN RETURN NULL; END IF;
  RETURN app.recording_check(v_from, p_as_of - 1) || jsonb_build_object('of_goal', EXISTS (SELECT 1 FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of));
END
$function$;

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
 'coaches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(t.label,nullif(m.display_name,''),'پشتیبان '||left(m.user_id::text,6)))) FROM public.seller_members m
 LEFT JOIN app.kimia_team t ON t.user_id=m.user_id WHERE m.seller_id=sid AND m.role='support' AND app.growth_eligible(sid,m.user_id)), '[]'),
 'requests',coalesce((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.sent DESC) FROM (
 SELECT q.id,t.label AS name,q.question,q.sent,q.reply,q.revoked FROM app.growth_requests q LEFT JOIN app.kimia_team t ON q.coach=t.user_id
 WHERE q.seller=sid AND q.author=uid ORDER BY q.revoked,q.reply IS NOT NULL,q.sent DESC LIMIT 30) x),'[]'));
END $$;

CREATE OR REPLACE FUNCTION public.growth_team(p_person uuid DEFAULT NULL,p_enable boolean DEFAULT NULL) RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF public.support_role_live() IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF p_person IS NOT NULL OR p_enable IS NOT NULL THEN
   RAISE EXCEPTION 'مربی همان پشتیبان فعال فروشگاه است.' USING ERRCODE='42501';
 END IF;
 RETURN ARRAY(SELECT DISTINCT m.user_id FROM public.seller_members m WHERE m.role='support' AND app.growth_eligible(m.seller_id,m.user_id));
END $$;

CREATE OR REPLACE FUNCTION public.kimia_team_change(op text, p jsonb) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=app.current_user_id(); lvl text:=public.support_role_live(); person uuid:=(p->>'person')::uuid;
 store_id uuid:=(p->>'store')::uuid; mobile text:=app.normalize_phone(p->>'phone'); k text:=p->>'kind';
 target_lead uuid:=nullif(p->>'supervisor','')::uuid;
 roster uuid[]; expected uuid[];
 t app.kimia_team%ROWTYPE; a app.kimia_assignments%ROWTYPE;
BEGIN
 IF coalesce(lvl,'') NOT IN ('admin','lead') OR actor IS NULL THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF op='handoff' OR (op IN ('delete','pause') AND target_lead IS NOT NULL) THEN
   IF lvl<>'admin' THEN RAISE EXCEPTION 'واگذاری تیم فقط در اختیار مدیر اپ است.' USING ERRCODE='42501'; END IF;
   IF target_lead IS NULL OR target_lead=person THEN RAISE EXCEPTION 'سرپرست فعال دیگری انتخاب کنید.' USING ERRCODE='22023'; END IF;
   PERFORM 1 FROM app.support_leads l WHERE l.user_id=target_lead FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION 'سرپرست مقصد فعال نیست.' USING ERRCODE='22023'; END IF;
 END IF;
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
   IF NOT FOUND OR (t.removed_at IS NOT NULL AND op<>'handoff') OR person=actor OR (lvl='lead' AND (t.kind<>'agent' OR t.supervisor_id IS DISTINCT FROM actor)) OR EXISTS(SELECT FROM public.platform_operators WHERE user_id=person)
     THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
   IF op='handoff' OR (lvl='admin' AND op IN ('pause','delete') AND target_lead IS NOT NULL) THEN
     IF t.kind<>'lead' OR (op='handoff' AND t.enabled) OR (op='pause' AND NOT t.enabled) THEN
       RAISE EXCEPTION 'وضعیت سرپرست تغییر کرده است. صفحه را تازه کنید.' USING ERRCODE='22023';
     END IF;
     -- Close the old appointment first to serialize against new assignments. Any error rolls back all updates.
     DELETE FROM app.support_leads WHERE user_id=person;
     roster:=ARRAY(SELECT m.user_id FROM app.kimia_team m
        WHERE m.kind='agent' AND m.removed_at IS NULL AND (m.supervisor_id=person OR m.pending_from=person)
        ORDER BY m.user_id FOR UPDATE);
     expected:=ARRAY(SELECT id::uuid FROM jsonb_array_elements_text(p->'reports') AS ids(id) ORDER BY id::uuid);
     IF cardinality(roster)=0 OR roster<>expected THEN
       RAISE EXCEPTION 'فهرست پشتیبان‌ها تغییر کرده است. صفحه را تازه و تیم را دوباره بررسی کنید.' USING ERRCODE='22023';
     END IF;
     INSERT INTO public.operator_audit(user_id,action,detail)
       SELECT actor,'team.transfer',jsonb_build_object('person',m.user_id,'from_supervisor',person,'to_supervisor',target_lead)
       FROM app.kimia_team m WHERE m.user_id=ANY(roster);
     UPDATE app.kimia_team SET supervisor_id=target_lead,pending_from=NULL WHERE user_id=ANY(roster);
     IF op='handoff' THEN RETURN person; END IF;
   END IF;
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
       UPDATE app.kimia_team SET supervisor_id=NULL,pending_from=person WHERE supervisor_id=person AND removed_at IS NULL;
     END IF;
     UPDATE app.kimia_team SET enabled=false,removed_at=clock_timestamp(),supervisor_id=NULL,pending_from=NULL WHERE user_id=person;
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
     UPDATE app.kimia_team SET supervisor_id=target_lead,pending_from=NULL WHERE user_id=person;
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

CREATE OR REPLACE FUNCTION public.operator_create_store(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_key text := p ->> 'idempotency_key'; v_name text := regexp_replace(btrim(coalesce(p ->> 'name', '')), '\s+', ' ', 'g');
  v_industry text := nullif(btrim(coalesce(p ->> 'industry', '')), ''); v_city text := nullif(btrim(coalesce(p ->> 'city', '')), '');
  v_phone text := app.normalize_phone(nullif(btrim(coalesce(p ->> 'owner_phone', '')), ''));
  v_email text := lower(nullif(btrim(coalesce(p ->> 'owner_email', '')), ''));
  v_support text := app.normalize_phone(nullif(btrim(coalesce(p ->> 'support_phone', '')), ''));
  v_billing text := coalesce(p ->> 'billing', 'trial'); v_days integer; v_seller uuid; v_owner uuid; v_sup uuid;
  v_self boolean := coalesce(p->>'self_owner','false')='true';
  v_term int := (p->>'term_months')::int;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF v_key IS NULL OR length(v_key) NOT BETWEEN 8 AND 100 THEN RAISE EXCEPTION 'idempotency_key is required' USING ERRCODE = '22023'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_key, 9024));
  SELECT seller_id INTO v_seller FROM public.operator_store_creations WHERE idempotency_key = v_key;
  IF FOUND THEN RETURN jsonb_build_object('seller_id', v_seller, 'created', false); END IF;
  IF length(v_name) NOT BETWEEN 2 AND 80 THEN RAISE EXCEPTION 'نام فروشگاه باید ۲ تا ۸۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  IF v_industry IS NOT NULL AND v_industry !~ '^[a-z_]{2,40}$' THEN RAISE EXCEPTION 'صنف نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_city IS NOT NULL AND length(v_city) > 60 THEN RAISE EXCEPTION 'نام شهر طولانی است.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'owner_phone', '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_email IS NOT NULL AND v_email !~ '^[^[:space:]@]{1,64}@[^[:space:]@]{1,255}\.[^[:space:]@]{2,}$' THEN RAISE EXCEPTION 'ایمیل مالک درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_self THEN
    IF v_phone IS NOT NULL OR v_email IS NOT NULL OR p->>'owner_password_verifier' IS NOT NULL THEN
      RAISE EXCEPTION 'برای مالکیت خودتان اطلاعات حساب دیگری را وارد نکنید.' USING ERRCODE='22023';
    END IF;
    SELECT id,phone,email INTO v_owner,v_phone,v_email FROM public.local_users
      WHERE id=app.current_user_id() AND disabled_at IS NULL AND NOT self_registered_unverified;
    IF NOT FOUND THEN RAISE EXCEPTION 'حساب مدیر برای مالکیت فروشگاه تأیید نشده است.' USING ERRCODE='22023'; END IF;
  END IF;
  IF v_phone IS NULL AND v_email IS NULL THEN RAISE EXCEPTION 'شماره همراه یا ایمیل مالک را وارد کنید.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p ->> 'support_phone', '')), '') IS NOT NULL AND v_support IS NULL THEN RAISE EXCEPTION 'شماره همراه پشتیبان درست نیست.' USING ERRCODE = '22023'; END IF;
  IF v_support IS NOT NULL AND v_support = v_phone THEN RAISE EXCEPTION 'مالک نمی‌تواند پشتیبان فروشگاه خودش باشد.' USING ERRCODE = '22023'; END IF;
  IF v_billing NOT IN ('trial', 'managed') THEN RAISE EXCEPTION 'نوع اشتراک نامعتبر است.' USING ERRCODE = '22023'; END IF;
  v_days := CASE WHEN v_billing = 'trial' THEN coalesce((p ->> 'trial_days')::integer, extract(day FROM app.trial_length())::integer) END;
  IF v_billing = 'trial' AND v_days NOT BETWEEN 1 AND 90 THEN RAISE EXCEPTION 'دوره رایگان ۱ تا ۹۰ روز است.' USING ERRCODE = '22023'; END IF;

  INSERT INTO public.sellers (name, industry, city) VALUES (v_name, v_industry, v_city) RETURNING id INTO v_seller;
  IF NOT v_self THEN
    BEGIN
      v_owner := app.operator_login_for(v_phone, v_email);
    EXCEPTION WHEN invalid_parameter_value THEN
      RAISE EXCEPTION 'اطلاعات مالک با حساب قبلی یکسان نیست یا هویت او تأیید نشده است. برای حساب خودتان گزینه مالکیت مدیر را انتخاب کنید.' USING ERRCODE='22023';
    END;
  END IF;
  IF v_term IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_owner::text || lower(v_name), 9025));
    IF EXISTS(SELECT FROM public.seller_members m JOIN public.sellers s ON s.id=m.seller_id
        WHERE m.user_id=v_owner AND m.role='owner' AND m.status='active' AND lower(s.name)=lower(v_name) AND s.status='active') THEN
      RAISE EXCEPTION 'فروشگاهی با همین نام برای این مالک وجود دارد. برای تمدید از فهرست فروشگاه‌ها استفاده کنید.' USING ERRCODE='22023';
    END IF;
    IF v_billing<>'managed' THEN RAISE EXCEPTION 'دوره را مدیر تعیین می‌کند.' USING ERRCODE='22023'; END IF;
    PERFORM public.operator_apply_term(v_seller,v_term,NULL);
    IF p->>'owner_password_verifier' IS NOT NULL AND EXISTS (SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN
      RAISE EXCEPTION 'مالک حساب دارد. پس از بررسی شناسه، گزینه حساب دارای رمز را فعال کنید.' USING ERRCODE='22023';
    END IF;
  END IF;
  PERFORM app.password_provision(v_owner,p->>'owner_password_verifier');
  IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_owner) THEN RAISE EXCEPTION 'مالک هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
  IF v_self THEN
    IF v_term IS NULL THEN RAISE EXCEPTION 'دوره را انتخاب کنید.' USING ERRCODE='22023'; END IF;
    INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  ELSIF v_term IS NOT NULL AND EXISTS(SELECT FROM public.platform_operators WHERE user_id=v_owner) THEN
    RAISE EXCEPTION 'برای مالکیت مدیر از گزینه خودم مالک این کسب‌وکار هستم استفاده کنید.' USING ERRCODE='22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_owner, 'owner', 'active', NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_owner AND x.status = 'active' AND x.is_default));
  IF v_billing = 'trial' THEN
    INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES (v_seller, 'standard', now() + make_interval(days => v_days));
  END IF;
  IF v_term IS NOT NULL AND v_support IS NOT NULL AND EXISTS(SELECT FROM public.local_users WHERE phone=v_support AND self_registered_unverified) THEN
    RAISE EXCEPTION 'هویت حساب پشتیبان تأیید نشده است. پشتیبان را بعد از بررسی تخصیص دهید.' USING ERRCODE='22023';
  END IF;
  SELECT u.id INTO v_sup FROM public.local_users u JOIN app.kimia_team t ON u.id=t.user_id
    WHERE u.phone=v_support AND t.kind='agent' AND t.enabled AND u.disabled_at IS NULL;
  IF v_sup IS NOT NULL THEN
    PERFORM public.kimia_team_change('assign',jsonb_build_object('person',v_sup,'store',v_seller));
  ELSE
    v_sup := app.operator_support_member(v_seller, v_support);
  END IF;
  IF v_sup IS NOT NULL THEN
   IF v_term IS NOT NULL AND p->>'support_password_verifier' IS NOT NULL AND EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN
     RAISE EXCEPTION 'پشتیبان حساب دارد. پس از بررسی شماره، گزینه حساب دارای رمز پشتیبان را فعال کنید.' USING ERRCODE='22023';
   END IF;
   PERFORM app.password_provision(v_sup,p->>'support_password_verifier');
   IF p->>'password_only'='true' AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=v_sup) THEN RAISE EXCEPTION 'پشتیبان هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
  END IF;
  IF NOT v_self THEN
    INSERT INTO public.operator_store_creations (idempotency_key, seller_id, created_by, billing) VALUES (v_key, v_seller, app.current_user_id(), v_billing);
  END IF;
  PERFORM app.audit_append(v_seller, 'store.created_by_operator', 'seller', v_seller, NULL,
    jsonb_build_object('billing', v_billing, 'trial_days', v_days, 'industry', v_industry, 'support', v_sup IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.create', jsonb_build_object('seller_id', v_seller, 'name', v_name, 'billing', v_billing, 'trial_days', v_days, 'industry', v_industry));
  RETURN jsonb_build_object('seller_id', v_seller, 'created', true, 'owner_login', coalesce(v_phone, v_email));
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها نامعتبر است.' USING ERRCODE = '22023';
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_support(p_seller uuid, p_phone text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_phone text := app.normalize_phone(nullif(btrim(coalesce(p_phone, '')), '')); v_user uuid;
BEGIN
  IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر سرویس به این بخش دسترسی دارد.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.sellers WHERE id = p_seller) THEN RAISE EXCEPTION 'فروشگاه پیدا نشد.' USING ERRCODE = '22023'; END IF;
  IF nullif(btrim(coalesce(p_phone, '')), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه پشتیبان درست نیست.' USING ERRCODE = '22023'; END IF;
  v_user := app.operator_support_member(p_seller, v_phone);
  PERFORM app.audit_append(p_seller, 'store.support_set_by_operator', 'seller', p_seller, NULL, jsonb_build_object('support', v_user IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.support', jsonb_build_object('seller_id', p_seller, 'removed', v_user IS NULL));
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_set_support_password(p_seller uuid,p_phone text,p_verifier text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid;
BEGIN
 PERFORM public.operator_set_support(p_seller,p_phone);
 IF nullif(btrim(p_phone),'') IS NOT NULL THEN
  u:=app.local_user_by(app.normalize_phone(p_phone));
  PERFORM app.password_provision(u,p_verifier);
  IF NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=u) THEN RAISE EXCEPTION 'پشتیبان هنوز رمز ندارد. تیک حساب دارای رمز را بردارید' USING ERRCODE='22023'; END IF;
 END IF;
END $$;

CREATE OR REPLACE FUNCTION public.profit_leaks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_from date := p_as_of - 29; v_stale jsonb; v_loss jsonb; v_disc jsonb; v_credit jsonb;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه (و پشتیبانش) نشتی سود را می‌بیند.' USING ERRCODE = '42501'; END IF;

  WITH sold AS (
    SELECT it.product_id, sum(it.quantity) AS units FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
     WHERE i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
     GROUP BY 1
  ), s AS (
    SELECT l.product_name, l.sku, l.sale_price, l.cost_price, l.replacement_cost, l.below_cost, l.price_to_keep_margin, sold.units,
           round((l.replacement_cost - l.cost_price) * sold.units) AS amount
      FROM public.lagging_prices() l JOIN sold ON sold.product_id = l.product_id
     WHERE l.replacement_cost > l.cost_price AND sold.units > 0
  )
  SELECT jsonb_build_object('key', 'stale_prices', 'amount', coalesce(sum(amount), 0), 'count', count(*),
           'below_cost', count(*) FILTER (WHERE below_cost),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product_name, 'sku', x.sku, 'price', x.sale_price,
              'new_cost', x.replacement_cost, 'price_to_keep_margin', x.price_to_keep_margin, 'units', x.units, 'amount', x.amount, 'below_cost', x.below_cost)
              ORDER BY x.amount DESC) FROM (SELECT * FROM s ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', '(purchase price now − cost on the books) × units sold in 30 days', 'link', '/pricing#lag-h')
    INTO v_stale FROM s;

  WITH l AS (
    SELECT p.name AS product, it.net_profit, it.quantity FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     WHERE it.net_profit < 0 AND i.purchased_at >= app.day_start(v_from) AND i.purchased_at < app.day_start(p_as_of + 1)
  ), byp AS (SELECT product, sum(-net_profit) AS amount, sum(quantity) AS units, count(*) AS lines FROM l GROUP BY 1)
  SELECT jsonb_build_object('key', 'loss_lines', 'amount', coalesce(round(sum(amount)), 0), 'count', coalesce(sum(lines), 0),
           'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('product', x.product, 'units', x.units, 'amount', round(x.amount)) ORDER BY x.amount DESC)
             FROM (SELECT * FROM byp ORDER BY amount DESC LIMIT 3) x), '[]'),
           'rule', 'lines of valid invoices with net profit below zero, 30 days', 'link', '/products')
    INTO v_loss FROM byp;

  WITH b AS (SELECT * FROM public.team_scoreboard(v_from, p_as_of) WHERE user_id IS NOT NULL),
  st AS (SELECT sum(manual_discount) / nullif(sum(revenue + manual_discount), 0) AS share FROM b),
  hi AS (
    SELECT b.*, st.share AS store_share, round((b.discount_share - st.share) * (b.revenue + b.manual_discount)) AS excess
      FROM b CROSS JOIN st WHERE b.discount_share > 2 * coalesce(st.share, 0) AND b.discount_share > 0.03
  )
  SELECT jsonb_build_object('key', 'manual_discounts', 'amount', coalesce(sum(excess), 0), 'count', count(*),
           'store_share', (SELECT round(share, 4) FROM st),
           'examples', coalesce(jsonb_agg(jsonb_build_object('member', coalesce(display_name, CASE WHEN role = 'owner' THEN 'مالک' ELSE 'کارمند' END),
              'discount', manual_discount, 'share', discount_share, 'excess', excess) ORDER BY excess DESC), '[]'),
           'rule', 'members whose hand-given discounts are over twice the store''s share and over 3% of their gross: the part above the store''s share',
           'link', '/goal#team-h')
    INTO v_disc FROM hi;

  -- 0183: old credit comes from the books, which are the owner's: the supporter sees it empty, marked so
  IF app.current_seller_role() = 'owner' THEN
    WITH c AS (SELECT * FROM public.credit_cost(p_as_of, NULL) WHERE receivable > 0 AND receivable_age_days > 30)
    SELECT jsonb_build_object('key', 'credit', 'amount', coalesce(round(sum(receivable_value_lost)), 0), 'count', count(*),
             'cash', coalesce(round(sum(receivable)), 0),
             'examples', coalesce((SELECT jsonb_agg(jsonb_build_object('customer', x.customer_name, 'receivable', round(x.receivable), 'days', round(x.receivable_age_days)) ORDER BY x.receivable DESC)
               FROM (SELECT * FROM c ORDER BY receivable DESC LIMIT 3) x), '[]'),
             'rule', 'unpaid customer balances older than 30 days; amount = what the wait already cost at the store''s monthly rate',
             'link', '/accounting?tab=reports')
      INTO v_credit FROM c;
  ELSE
    v_credit := jsonb_build_object('key', 'credit', 'amount', 0, 'count', 0, 'cash', 0, 'examples', '[]'::jsonb, 'owner_only', true,
                                   'rule', 'from the books: the owner''s only', 'link', NULL);
  END IF;

  RETURN jsonb_build_object('as_of', p_as_of, 'from', v_from,
    'leaks', jsonb_build_array(v_stale, v_loss, v_disc, v_credit),
    'total', (v_stale ->> 'amount')::numeric + (v_loss ->> 'amount')::numeric + (v_disc ->> 'amount')::numeric + (v_credit ->> 'amount')::numeric);
END
$function$;

CREATE OR REPLACE FUNCTION public.purchase_savings(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_owner boolean := app.current_seller_role() = 'owner';
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش این فهرست را می‌بینند.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT jsonb_build_object('as_of', p_as_of, 'monthly', coalesce(sum(g.monthly), 0), 'products', count(*), 'owner_only_details', NOT v_owner,
      'rule', 'last purchase cost (posted, 180 days) over another supplier''s lowest by more than 3%: (last − lowest) × units sold a month (90 days ÷ 3)',
      'items', coalesce(jsonb_agg(jsonb_build_object('product', pr.name, 'monthly', g.monthly, 'units_month', g.units_month)
                 || CASE WHEN v_owner THEN jsonb_build_object('last_cost', g.last_cost, 'best_cost', g.best_cost, 'best_date', g.best_date,
                      'last_supplier', (SELECT s.name FROM public.suppliers s WHERE s.id = g.last_supplier),
                      'best_supplier', (SELECT s.name FROM public.suppliers s WHERE s.id = g.best_supplier)) ELSE '{}'::jsonb END
               ORDER BY g.monthly DESC), '[]'::jsonb))
    FROM app.purchase_gaps(p_as_of) g JOIN public.products pr ON pr.id = g.product_id);
END
$function$;

CREATE OR REPLACE FUNCTION public.stockout_report(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش این گزارش را می‌بینند.' USING ERRCODE = '42501'; END IF;
  RETURN (SELECT jsonb_build_object('as_of', p_as_of, 'lost_90', coalesce(sum(x.lost_profit), 0), 'products', count(*),
      'out_now', count(*) FILTER (WHERE x.out_now),
      'rule', 'products whose stock is tracked (a receipt recorded, never below zero in 90 days): days out all day × units a day on in-stock days × profit a unit (its own invoices, else price − cost)',
      'items', coalesce(jsonb_agg(jsonb_build_object('product', p.name, 'sku', p.sku, 'out_days', x.out_days, 'in_days', x.in_days,
                 'velocity', x.velocity, 'unit_profit', x.unit_profit, 'lost', x.lost_profit, 'out_now', x.out_now, 'last_out', x.last_out)
               ORDER BY x.lost_profit DESC), '[]'::jsonb))
    FROM app.stockout_losses(p_as_of) x JOIN public.products p ON p.id = x.product_id);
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

CREATE OR REPLACE FUNCTION public.support_tasks(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_week date := app.week_start(p_as_of); v_tasks jsonb := '[]'; v_full boolean;
  v_last timestamptz; v_before integer; g public.profit_goals%ROWTYPE; v_actual numeric; v_pace numeric;
  v_wait_c integer; v_wait_s integer; v_wait_b integer; v_stopped numeric; v_inq integer; v_cart integer; v_ends timestamptz;
  v_sold integer; v_nocost integer; v_cust integer; v_reach integer; v_late boolean; v_wait interval; v_rec jsonb;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش کارهای پشتیبانی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  -- «همراه» (or a store the operator runs): the supporter does the work
  v_full := coalesce(public.store_support_level() IN ('standard', 'dedicated'), true);

  -- daily: no sale recorded in 2 days, while there were sales in the 30 before
  SELECT max(i.purchased_at) INTO v_last FROM public.v_valid_invoices i WHERE i.purchased_at < app.day_start(p_as_of + 1);
  SELECT count(*) INTO v_before FROM public.v_valid_invoices i
   WHERE i.purchased_at >= app.day_start(p_as_of - 31) AND i.purchased_at < app.day_start(p_as_of - 1);
  IF v_before > 0 AND (v_last IS NULL OR v_last < app.day_start(p_as_of - 1)) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'no_sales', 'kind', 'daily', 'priority', 2, 'link', '/sell',
      'title', 'فروشی ثبت نشده است',
      'why', format('آخرین فروش ثبت‌شده %s روز پیش است، در حالی که در ۳۰ روز قبل از آن %s فروش ثبت شد.',
                    (p_as_of - (v_last AT TIME ZONE app.business_tz())::date), v_before),
      'action', CASE WHEN v_full THEN 'از مالک یا کارمند بپرسید؛ اگر فاکتور یا فایل فروش دادند، خودتان وارد کنید.' ELSE 'به مالک یادآوری کنید که فروش‌ها را ثبت کند.' END);
  END IF;

  -- 0196: daily: sales recorded in part in the last 14 days — busy days of the store without an invoice, or cash
  -- counted over the books (a sale without its invoice); the goal and the guarantee are judged on recorded sales
  v_rec := app.recording_check(p_as_of - 14, p_as_of - 1);
  IF coalesce((v_rec ->> 'silent_n')::integer, 0) > 0 OR coalesce((v_rec ->> 'cash_over_found')::boolean, false) THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'recording_gap', 'kind', 'daily', 'priority', 1, 'link', '/goal#recording-h',
      'title', 'فروش کامل ثبت نشده است',
      'why', concat_ws(' ',
        CASE WHEN (v_rec ->> 'silent_n')::integer > 0 THEN format('در ۱۴ روز اخیر %s روز که فروشگاه معمولاً دست‌کم ۳ فاکتور دارد، بی‌فاکتور مانده است.', (v_rec ->> 'silent_n')::integer) END,
        CASE WHEN (v_rec ->> 'cash_over_found')::boolean THEN 'شمارش صندوق بیشتر از دفتر بوده است؛ یعنی فروشی بی‌فاکتور مانده.' END,
        'هدف و ضمانت هدف فقط با فروش ثبت‌شده سنجیده می‌شوند.'),
      'action', CASE WHEN v_full THEN 'فاکتورهای آن روزها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'از مالک بخواهید فروش آن روزها را ثبت کند.' END);
  END IF;

  -- daily: behind the running goal
  SELECT pg.* INTO g FROM public.profit_goals pg WHERE pg.month_start <= p_as_of AND pg.month_end >= p_as_of ORDER BY pg.horizon_months, pg.month_start LIMIT 1;
  IF g.id IS NOT NULL THEN
    SELECT coalesce(sum(i.net_profit), 0) INTO v_actual FROM public.v_valid_invoices i
     WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start(p_as_of + 1);
    -- 0190: watched against an internal target 10% above the goal, so a slip shows long before the goal is at risk;
    -- the daily quota is what each remaining day must bring to get back on that line
    v_pace := g.target_profit * app.gs_line() * (p_as_of - g.month_start + 1) / (g.month_end - g.month_start + 1);
    IF v_pace > 0 AND v_actual < 0.97 * v_pace AND p_as_of - g.month_start >= app.gs_start_day() - 1 THEN
      v_late := NOT EXISTS (SELECT 1 FROM public.support_task_log l WHERE l.task_key = 'goal_behind' AND l.period BETWEEN p_as_of - app.gs_urgent_days() AND p_as_of);
      v_tasks := v_tasks || jsonb_build_object('key', 'goal_behind', 'kind', 'daily',
        'priority', CASE WHEN v_late AND p_as_of - g.month_start >= app.gs_start_day() + app.gs_urgent_days() - 1 THEN 0 ELSE 1 END, 'link', '/goal?tab=how',
        'title', CASE WHEN v_late AND p_as_of - g.month_start >= app.gs_start_day() + app.gs_urgent_days() - 1 THEN 'فوری: ' || app.gs_urgent_days() || ' روز بدون جبران؛ عقب‌تر از برنامه هدف' ELSE 'عقب‌تر از برنامه هدف سود (با حاشیه ' || app.gs_margin_pct() || '٪)' END,
        'why', format('سود تا امروز %s تومان؛ برای هدف به‌اضافه %s٪ حاشیه باید حدود %s تومان می‌بود (%s٪). از امروز روزی %s تومان لازم است؛ میانگین تا حالا روزی %s تومان بوده.',
                      to_char(round(v_actual), 'FM999,999,999,999'), app.gs_margin_pct(), to_char(round(v_pace), 'FM999,999,999,999'), round(v_actual / v_pace * 100),
                      to_char(round(greatest(g.target_profit * app.gs_line() - v_actual, 0) / greatest(g.month_end - p_as_of, 1)), 'FM999,999,999,999'),
                      to_char(round(v_actual / greatest(p_as_of - g.month_start + 1, 1)), 'FM999,999,999,999')),
        'action', CASE WHEN v_full THEN 'سهمیه امروز «نقشه جبران» در صفحه «هدف سود» را اجرا کنید و کارهای تأییدی را برای مالک بگذارید.'
                       ELSE 'سهمیه امروز «نقشه جبران» صفحه «هدف سود» را برای مالک بفرستید و پیگیری کنید.' END);
    END IF;
  END IF;

  -- daily: decisions waiting for the owner (0190: one day on «همراه», where the supporter prepares them; else 2)
  v_wait := CASE WHEN v_full THEN interval '1 day' ELSE interval '2 days' END;
  SELECT count(*) INTO v_wait_c FROM public.campaigns c WHERE c.status = 'pending_approval' AND c.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_s FROM public.smart_suggestions s WHERE s.status = 'pending_approval' AND s.created_at < now() - v_wait;
  SELECT count(*) INTO v_wait_b FROM public.bundle_offers b WHERE b.status = 'proposed' AND b.created_at < now() - v_wait;
  IF v_wait_c + v_wait_s + v_wait_b > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'waiting', 'kind', 'daily', 'priority', 1, 'link', '/',
      'title', 'تصمیم‌های منتظر مالک',
      'why', format('%s کمپین، %s پیشنهاد و %s بسته بیش از %s روز منتظر تأیید مالک است.', v_wait_c, v_wait_s, v_wait_b, extract(day FROM v_wait)),
      'action', 'به مالک یادآوری کنید (بله یا تماس)؛ تأیید فقط با خود مالک است.');
  END IF;

  -- daily: the scheduler stopped
  v_stopped := public.worker_stopped_minutes();
  IF v_stopped IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'system', 'kind', 'daily', 'priority', 1, 'link', '/status',
      'title', 'کارهای خودکار متوقف است',
      'why', format('زمان‌بند %s دقیقه است کار نکرده؛ تحلیل شبانه و پیام‌ها ساخته نمی‌شوند.', round(v_stopped)),
      'action', 'به مدیر سرویس خبر بدهید.');
  END IF;

  -- daily: follow-ups left open
  SELECT count(*) INTO v_inq FROM public.inquiries q WHERE q.status = 'open' AND q.created_at < now() - interval '2 days';
  SELECT count(*) INTO v_cart FROM public.abandoned_checkouts a WHERE a.status = 'open' AND a.created_at < now() - interval '2 days';
  IF v_inq + v_cart > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'followups', 'kind', 'daily', 'priority', 2, 'link', '/inquiries',
      'title', 'پیگیری‌های باز',
      'why', format('%s استعلام و %s سبد خرید سایت بیش از ۲ روز بی‌پاسخ مانده است.', v_inq, v_cart),
      'action', CASE WHEN v_full THEN 'خودتان پیگیری کنید و نتیجه را ثبت کنید.' ELSE 'به کارمند فروش یادآوری کنید.' END);
  END IF;

  -- daily: the subscription ends soon
  SELECT greatest(s.trial_ends_at, coalesce(s.paid_until, s.trial_ends_at)) INTO v_ends FROM public.subscriptions s;
  IF v_ends IS NOT NULL AND v_ends > now() AND v_ends < now() + interval '10 days' THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'renewal', 'kind', 'daily', 'priority', 3, 'link', '/billing',
      'title', 'اشتراک رو به پایان',
      'why', format('اشتراک %s روز دیگر تمام می‌شود.', ceil(extract(epoch FROM v_ends - now()) / 86400)),
      'action', 'به مالک خبر بدهید؛ پرداخت فقط با مالک است.');
  END IF;

  -- weekly
  IF g.id IS NOT NULL THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'goal_report', 'kind', 'weekly', 'priority', 2, 'link', '/goal',
      'title', 'گزارش یک‌خطی هدف برای مالک',
      'why', format('سود تا امروز %s تومان از هدف %s تومان.', to_char(round(v_actual), 'FM999,999,999,999'), to_char(round(g.target_profit), 'FM999,999,999,999')),
      'action', 'یک خط پیشرفت هدف و کار مهم هفته بعد را برای مالک بفرستید.');
  END IF;
  v_tasks := v_tasks || jsonb_build_object('key', 'tools_review', 'kind', 'weekly', 'priority', 3, 'link', '/goal?tab=history',
    'title', 'مرور کارنامه ابزارها',
    'why', 'کدام ابزار استفاده نشد یا کمتر از قولش آورد.',
    'action', CASE WHEN v_full THEN 'یک یا دو کار هفته بعد را آماده کنید و برای تأیید مالک بگذارید.' ELSE 'یک یا دو کار هفته بعد را به مالک پیشنهاد بدهید.' END);

  SELECT count(*), count(*) FILTER (WHERE p.cost_price = 0) INTO v_sold, v_nocost FROM public.products p
   WHERE p.id IN (SELECT it.product_id FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
                   WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p_as_of - 89) AND i.purchased_at < app.day_start(p_as_of + 1));
  SELECT count(*), count(*) FILTER (WHERE coalesce(c.phone, '') <> '' AND c.marketing_consent AND NOT c.archived_for_marketing)
    INTO v_cust, v_reach FROM public.customers c WHERE c.erased_at IS NULL;
  IF v_nocost > 0 OR v_cust - v_reach > 0 THEN
    v_tasks := v_tasks || jsonb_build_object('key', 'data_quality', 'kind', 'weekly', 'priority', 2, 'link', '/products',
      'title', 'کیفیت داده',
      'why', format('%s کالای فروخته‌شده بدون قیمت خرید؛ %s مشتری بدون شماره یا اجازه پیامک (از %s).', v_nocost, v_cust - v_reach, v_cust),
      'action', CASE WHEN v_full THEN 'قیمت‌های خرید و شماره‌ها را از مالک بگیرید و خودتان وارد کنید.' ELSE 'فهرست را برای مالک بفرستید.' END);
  END IF;
  IF v_full THEN
    v_tasks := v_tasks
      || jsonb_build_object('key', 'data_entry', 'kind', 'weekly', 'priority', 2, 'link', '/import',
           'title', 'ورود داده عقب‌مانده', 'why', 'فاکتورهای کاغذی، فایل‌های فروش و مشتری‌های تازه این هفته.',
           'action', 'از مالک بگیرید و وارد کنید (با اجازه مالک در «تیم»).')
      || jsonb_build_object('key', 'campaign_draft', 'kind', 'weekly', 'priority', 2, 'link', '/',
           'title', 'پیش‌نویس کمپین هفته', 'why', 'یک کمپین سودآور برای این هفته، از پیشنهادهای آپ.',
           'action', 'آماده کنید و برای تأیید مالک بگذارید؛ ارسال فقط با مالک است.')
      || jsonb_build_object('key', 'review_call', 'kind', 'weekly', 'priority', 1, 'link', '/goal',
           'title', 'بازبینی هفتگی با مالک', 'why', 'پیشرفت هدف، تصمیم‌های منتظر و کار هفته بعد.',
           'action', 'یک تماس یا پیام کوتاه با مالک.');
  END IF;

  -- done: weekly in this week; daily today, or within 3 days (no nagging about the same thing)
  RETURN jsonb_build_object('as_of', p_as_of, 'week', v_week, 'full', v_full, 'tasks', (
    SELECT coalesce(jsonb_agg(t || jsonb_build_object('period', CASE WHEN t ->> 'kind' = 'weekly' THEN v_week ELSE p_as_of END,
             'done', (SELECT jsonb_build_object('at', l.done_at, 'minutes', l.minutes, 'note', l.note, 'period', l.period)
                        FROM public.support_task_log l WHERE l.task_key = t ->> 'key'
                         AND CASE WHEN t ->> 'kind' = 'weekly' THEN l.period = v_week ELSE l.period BETWEEN p_as_of - 2 AND p_as_of END
                       ORDER BY l.period DESC LIMIT 1))
           ORDER BY (t ->> 'kind') = 'weekly', (t ->> 'priority')::integer, t ->> 'key'), '[]')
      FROM jsonb_array_elements(v_tasks) t),
    'rule', 'daily tasks appear only when their signal holds; weekly from Saturday; a daily task done in the last 3 days shows as done');
END
$function$;

CREATE OR REPLACE FUNCTION public.tax_invoice_lines(p_from date, p_to date)
 RETURNS TABLE (invoice_id uuid, order_number text, purchased_at timestamptz, buyer_type smallint, buyer_tax_id text, buyer_name text,
                product_name text, sstid text, quantity integer, unit_price numeric, line_discount numeric, line_net numeric,
                vat_rate numeric, invoice_tax_recorded numeric, invoice_total numeric, missing text[])
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_rate numeric;
BEGIN
  IF NOT app.sees_owner_views() THEN RAISE EXCEPTION 'فقط مالک فروشگاه و پشتیبانش گزارش مالیاتی را می‌بینند.' USING ERRCODE = '42501'; END IF;
  IF p_to < p_from OR p_to - p_from > 370 THEN RAISE EXCEPTION 'بازه حداکثر یک سال است.' USING ERRCODE = '22023'; END IF;
  SELECT t.vat_rate INTO v_rate FROM public.seller_tax_profiles t WHERE t.seller_id = v_seller;
  RETURN QUERY
  SELECT v.id, v.order_number, v.purchased_at,
         (CASE WHEN c.tax_id IS NOT NULL THEN 1 ELSE 2 END)::smallint,
         c.tax_id, nullif(btrim(concat_ws(' ', c.first_name, c.last_name)), ''),
         p.name, p.tax_sstid, ii.quantity, ii.unit_price, ii.discount_amount, ii.quantity * ii.unit_price - ii.discount_amount,
         coalesce(p.vat_rate, v_rate), v.tax_amount, v.total_amount,
         array_remove(ARRAY[CASE WHEN p.tax_sstid IS NULL THEN 'sstid' END, CASE WHEN v_rate IS NULL AND p.vat_rate IS NULL THEN 'vat_rate' END], NULL)
  FROM public.v_valid_invoices v
  JOIN public.invoice_items ii ON ii.seller_id = v.seller_id AND ii.invoice_id = v.id
  JOIN public.products p ON p.seller_id = ii.seller_id AND p.id = ii.product_id
  LEFT JOIN public.customers c ON c.seller_id = v.seller_id AND c.id = v.customer_id AND c.erased_at IS NULL
  WHERE v.seller_id = v_seller AND v.purchased_at >= app.day_start(p_from) AND v.purchased_at < app.day_start(p_to + 1)
  ORDER BY v.purchased_at, v.order_number, p.name;
END
$function$;

CREATE OR REPLACE FUNCTION public.team_invite(p_email text, p_role text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_email text := lower(btrim(p_email)); v_user uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN RAISE EXCEPTION 'فقط مالک فروشگاه اعضای تیم را مدیریت می‌کند.' USING ERRCODE = '42501'; END IF;
  IF p_role NOT IN ('owner', 'staff', 'support') THEN RAISE EXCEPTION 'نقش باید «مالک»، «کارمند» یا «پشتیبان» باشد.' USING ERRCODE = '22023'; END IF;
  -- an email or a mobile number (0120)
  IF position('@' IN coalesce(v_email, '')) > 0 THEN
    IF v_email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' OR length(v_email) > 254 THEN
      RAISE EXCEPTION 'نشانی ایمیل درست نیست.' USING ERRCODE = '22023';
    END IF;
    INSERT INTO public.local_users (email) VALUES (v_email) ON CONFLICT (email) DO NOTHING;
  ELSIF app.normalize_phone(v_email) IS NOT NULL THEN
    INSERT INTO public.local_users (phone) VALUES (app.normalize_phone(v_email)) ON CONFLICT (phone) DO NOTHING;
  ELSE
    RAISE EXCEPTION 'ایمیل یا شماره همراه درست نیست.' USING ERRCODE = '22023';
  END IF;
  v_user := app.local_user_by(v_email);
  IF EXISTS(SELECT FROM public.local_users WHERE id=v_user AND self_registered_unverified) THEN
    RAISE EXCEPTION 'حساب ثبت‌نام مستقل نیاز به احراز هویت توسط مدیر دارد' USING ERRCODE='22023';
  END IF;
  IF v_user = app.current_user_id() THEN
    RAISE EXCEPTION 'نقش خودتان را از اینجا نمی‌توانید تغییر دهید.' USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.seller_members (seller_id, user_id, role, status, is_default)
  VALUES (v_seller, v_user, p_role, 'active',
          NOT EXISTS (SELECT 1 FROM public.seller_members x WHERE x.user_id = v_user AND x.status = 'active' AND x.is_default))
  ON CONFLICT (seller_id, user_id) DO UPDATE SET role = EXCLUDED.role, status = 'active';
  PERFORM app.audit_append(v_seller, 'team.invited', 'team', v_user, NULL, jsonb_build_object('role', p_role));
  RETURN v_user;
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
