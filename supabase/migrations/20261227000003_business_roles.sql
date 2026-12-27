-- +migrate Up
-- Read only the chosen mode in the current tenant. Never expose the owner's budget or referral settings.
GRANT CREATE ON SCHEMA app TO app_definer;
CREATE FUNCTION app.selected_growth_mode() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT growth_mode FROM public.hub_rules WHERE seller_id=app.current_seller_id()
$$;
ALTER FUNCTION app.selected_growth_mode() OWNER TO app_definer;
REVOKE CREATE ON SCHEMA app FROM app_definer;
REVOKE ALL ON FUNCTION app.selected_growth_mode() FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.selected_growth_mode() TO authenticated;

CREATE OR REPLACE FUNCTION app.store_sales_model(d date,sid uuid) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
WITH cfg AS (
 SELECT coalesce(b.industry_key,s.industry,'other') trade,b.purchase_cycle cycle_name,coalesce(h.growth_mode,CASE WHEN sid=app.current_seller_id() THEN app.selected_growth_mode() END) manual
 FROM public.sellers s LEFT JOIN public.business_profiles b ON b.seller_id=s.id
 LEFT JOIN public.hub_rules h ON h.seller_id=s.id WHERE s.id=sid
), sales AS MATERIALIZED (
 SELECT i.customer_id,(i.purchased_at AT TIME ZONE app.business_tz())::date dt,i.subtotal-i.discount_amount amt
 FROM public.v_valid_invoices i WHERE i.seller_id=sid AND i.status='completed'
 AND i.purchased_at>=app.day_start(d-364) AND i.purchased_at<app.day_start(d+1) AND i.purchased_at<=now()
), visits AS (
 SELECT DISTINCT s.customer_id,s.dt FROM sales s JOIN public.customers c ON c.id=s.customer_id AND c.seller_id=sid AND c.erased_at IS NULL
), spaced AS (
 SELECT customer_id,dt,dt-lag(dt) OVER(PARTITION BY customer_id ORDER BY dt) gap FROM visits
), buyers AS (
 SELECT customer_id,min(dt) first_day,min(dt) FILTER(WHERE gap IS NOT NULL) second_day,percentile_disc(.5) WITHIN GROUP (ORDER BY gap) typical FROM spaced GROUP BY customer_id
), stats AS (
 SELECT count(*) buyers,count(*) FILTER(WHERE first_day<=d-90) eligible,
 count(*) FILTER(WHERE first_day<=d-90 AND second_day<=first_day+90) repeats,
 count(*) FILTER(WHERE first_day<=d-180) seasoned,
 count(*) FILTER(WHERE first_day<=d-180 AND second_day<=first_day+180) twice,
 percentile_disc(.5) WITHIN GROUP(ORDER BY typical) gap FROM buyers
), volume AS (
 SELECT count(*) orders,count(customer_id) linked,coalesce(d-min(dt)+1,0) span,round(avg(amt)) ticket FROM sales
), evaluated AS (
 SELECT *,case
 when trade IN ('project','construction','real_estate','املاک','کابینت‌سازی','پیمانکاری') then 'project'
 when trade IN ('wedding','آتلیه عروسی') then 'once'
 when linked*2>=orders and eligible>=20 and repeats*2>=eligible and gap<=45 then 'frequent'
 when linked*2>=orders and seasoned>=20 and twice*10<=seasoned then 'rare'
 when cycle_name IN ('yearly','half_yearly') or trade in ('jewelry','furniture','home','electronics','طلافروشی','مبلمان','لوازم خانگی') then 'rare'
 when buyers<10 or eligible<10 or linked*2<orders then 'cold'
 else 'regular' end suggested FROM cfg CROSS JOIN stats CROSS JOIN volume
)
SELECT to_jsonb(e)||jsonb_build_object('mode',coalesce(manual,suggested),'cycle',greatest(90,coalesce(gap,0),case when cycle_name='yearly' then 365 else 180 end),
 'thin',buyers<10 or eligible<10 or linked*2<orders) FROM evaluated e
$$;

REVOKE ALL ON FUNCTION app.store_sales_model(date,uuid) FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.store_sales_model(date,uuid) TO authenticated,app_definer;
CREATE OR REPLACE FUNCTION app.growth_model(d date) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT app.store_sales_model(d,app.current_seller_id())
$$;
CREATE OR REPLACE FUNCTION app.growth_eligible(p_store uuid,p_person uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM public.seller_members m
 LEFT JOIN app.kimia_team t ON t.user_id=m.user_id
 LEFT JOIN app.kimia_assignments a ON a.person=m.user_id AND a.store=m.seller_id
 WHERE m.user_id=p_person AND m.seller_id=p_store AND m.role='support' AND m.status='active'
 AND ((t.user_id IS NULL AND a.person IS NULL) OR (t.enabled AND t.kind='agent' AND a.assigned AND NOT a.paused))
 AND NOT (coalesce(m.support_blocks,'{}') && ARRAY['goal','tasks','assistant','reports','finance','sales']))
$$;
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
 FROM app.growth_links l JOIN app.growth_requests q ON q.id=l.request LEFT JOIN app.kimia_team t ON t.user_id=q.coach
 JOIN public.seller_members m ON m.user_id=q.author AND m.seller_id=q.seller AND m.role='owner' AND m.status='active'
 WHERE NOT q.revoked AND (
 (mode='owner' AND r='owner' AND q.author=u AND q.seller=sid)
 OR (app.growth_eligible(q.seller,q.coach) AND (
 (mode='agent' AND r='support' AND q.seller=sid AND q.coach=u)
 OR (mode='team' AND (lvl='admin' OR (lvl='lead' AND t.supervisor_id=u))))))),'[]');
END $$;
CREATE OR REPLACE FUNCTION public.set_message_template(p_type text, p_step integer, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_body text := nullif(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), '');
  v_why text; v_bad text;
BEGIN
  IF NOT coalesce((app.can_prepare() AND NOT EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=v_seller AND m.user_id=app.current_user_id() AND m.role='support' AND m.support_blocks && ARRAY['settings','marketing']::text[])),false) THEN RAISE EXCEPTION 'مجوز ویرایش این پیام را ندارید.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM app.message_template_keys() k WHERE k.msg_type = p_type AND k.step = coalesce(p_step, 0)) THEN
    RAISE EXCEPTION 'این نوع پیام وجود ندارد.' USING ERRCODE = '22023';
  END IF;
  IF v_body IS NULL THEN                                        -- back to the app's wording
    DELETE FROM public.message_templates WHERE msg_type = p_type AND step = coalesce(p_step, 0);
    RETURN NULL;
  END IF;
  IF length(v_body) NOT BETWEEN 10 AND 400 THEN RAISE EXCEPTION 'متن پیام باید بین ۱۰ تا ۴۰۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT string_agg(DISTINCT m[1], '، ') INTO v_bad FROM regexp_matches(v_body, '(\{[^}]*\})', 'g') AS m
   WHERE m[1] NOT IN ('{فروشگاه}', '{کالا}', '{رده}', '{نام}', '{referral_code}');
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'این جای‌خالی‌ها شناخته نیستند: %. فقط {فروشگاه}، {کالا}، {رده} و {نام} را به کار ببرید.', v_bad USING ERRCODE = '22023'; END IF;
  IF p_type = 'referral_invite' AND position('{referral_code}' IN v_body) = 0 THEN
    RAISE EXCEPTION 'پیام معرفی باید {referral_code} را داشته باشد تا کد معرفی هر مشتری جایش بنشیند.' USING ERRCODE = '22023';
  END IF;
  v_why := public.validate_campaign_message(v_body, false);
  -- the owner writes free text: also the looser forms («فقط ۲ عدد از این کالا مانده»، «زود بیایید»)
  IF v_why IS NULL AND app.normalize_message(v_body) ~ '(فقط.{0,30}(مونده|مانده|باقی)|زود (بیایید|بیاید|باشید|بجنبید)|تا تموم نشده|تا تمام نشده)' THEN
    v_why := CASE WHEN app.normalize_message(v_body) ~ '(مونده|مانده|باقی|تموم|تمام)' THEN 'unverifiable_scarcity_claim' ELSE 'deadline_without_calendar_event' END;
  END IF;
  IF v_why IS NOT NULL THEN
    RAISE EXCEPTION '%', CASE v_why
      WHEN 'fake_social_proof_or_timer' THEN 'متن ادعایی دارد که نمی‌شود ثابتش کرد (مثل «همه دارند می‌خرند» یا شمارش معکوس). آن را بردارید.'
      WHEN 'unverifiable_scarcity_claim' THEN 'متن ادعای کمبود دارد (مثل «فقط چند عدد مانده»). پیام‌های خودکار نباید کمبود ساختگی بگویند.'
      WHEN 'deadline_without_calendar_event' THEN 'متن مهلت دارد (مثل «فقط تا امروز»). پیام‌های خودکار نباید مهلت ساختگی بگذارند.'
      ELSE 'متن پیام پذیرفته نشد.' END USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.message_templates (seller_id, msg_type, step, body, updated_by)
  VALUES (v_seller, p_type, coalesce(p_step, 0), v_body, app.current_user_id())
  ON CONFLICT (seller_id, msg_type, step) DO UPDATE SET body = EXCLUDED.body, updated_by = EXCLUDED.updated_by;
  RETURN v_body;
END
$function$;
CREATE OR REPLACE FUNCTION public.growth_team(p_person uuid DEFAULT NULL,p_enable boolean DEFAULT NULL) RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF public.support_role_live() IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'دسترسی ندارید' USING ERRCODE='42501'; END IF;
 IF p_person IS NOT NULL OR p_enable IS NOT NULL THEN
   RAISE EXCEPTION 'مربی همان پشتیبان فعال فروشگاه است.' USING ERRCODE='42501';
 END IF;
 RETURN ARRAY(SELECT DISTINCT m.user_id FROM public.seller_members m WHERE m.role='support' AND app.growth_eligible(m.seller_id,m.user_id));
END $$;

DROP POLICY hub_coach ON public.hub_rules;
REVOKE INSERT(coach),UPDATE(coach) ON public.hub_rules FROM authenticated;

-- The only cross-store operation here is for a live operator. No customer rows leave the function.
CREATE FUNCTION public.store_classification(sid uuid, change_set jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE
 admin_ok boolean:=app.is_operator();
 uid uuid:=app.current_user_id();
 can_edit boolean;
 rec jsonb;
 shop text;
 d date:=(now() AT TIME ZONE app.business_tz())::date;
 trade text;
 choice text;
 old_trade text;
 rev text;
BEGIN
 IF uid IS NULL OR sid IS NULL OR app.current_claims() ? 'monitor_visit' THEN RAISE insufficient_privilege; END IF;
 IF NOT admin_ok THEN
   IF sid IS DISTINCT FROM app.current_seller_id() OR NOT app.growth_eligible(sid,uid)
     OR NOT EXISTS(SELECT FROM public.seller_members m WHERE m.user_id=uid AND m.seller_id=sid
       AND NOT (coalesce(m.support_blocks,'{}') && ARRAY['settings','marketing','customers']))
     THEN RAISE insufficient_privilege; END IF;
 END IF;
 can_edit:=admin_ok OR app.support_may_enter_data();
 IF change_set IS NOT NULL THEN
    IF NOT can_edit OR (app.raw_claimed_seller_id() IS NOT NULL AND sid<>app.raw_claimed_seller_id())
    THEN RAISE insufficient_privilege; END IF;
    PERFORM 1 FROM public.sellers WHERE id=sid FOR UPDATE;
    PERFORM 1 FROM public.business_profiles WHERE seller_id=sid FOR UPDATE;
    PERFORM 1 FROM public.hub_rules WHERE seller_id=sid FOR UPDATE;
 END IF;
 SELECT s.name,coalesce(b.industry_key,s.industry,'other'),
 jsonb_build_array(s.industry,b.industry_key,b.purchase_cycle,h.growth_mode)::text
 INTO shop,old_trade,rev FROM public.sellers s LEFT JOIN public.business_profiles b ON b.seller_id=s.id
 LEFT JOIN public.hub_rules h ON h.seller_id=s.id WHERE s.id=sid;
 IF NOT FOUND THEN RAISE insufficient_privilege; END IF;
 IF change_set IS NOT NULL THEN
    IF change_set->>'revision' IS DISTINCT FROM rev THEN RAISE EXCEPTION 'اطلاعات تغییر کرده است' USING ERRCODE='40001'; END IF;
    trade:=nullif(btrim(change_set->>'industry'),'');
    choice:=nullif(change_set->>'mode','');
    IF trade IS NULL OR NOT (change_set ? 'mode') OR choice NOT IN ('frequent','regular','rare','once','project') THEN RAISE invalid_parameter_value; END IF;
    IF trade<>old_trade THEN
      INSERT INTO public.business_profiles(seller_id,industry_key,purchase_cycle) VALUES(sid,trade,app.industry_default_cycle(trade))
      ON CONFLICT(seller_id) DO UPDATE SET industry_key=excluded.industry_key,
       purchase_cycle=CASE WHEN business_profiles.purchase_cycle=app.industry_default_cycle(business_profiles.industry_key)
       THEN excluded.purchase_cycle ELSE business_profiles.purchase_cycle END,preset_applied_at=NULL;
    END IF;
    UPDATE public.sellers SET industry=trade WHERE id=sid AND industry IS DISTINCT FROM trade;
    IF choice IS DISTINCT FROM (SELECT growth_mode FROM public.hub_rules WHERE seller_id=sid) THEN
      INSERT INTO public.hub_rules(seller_id,author,growth_mode) VALUES(sid,uid,choice)
      ON CONFLICT(seller_id) DO UPDATE SET growth_mode=excluded.growth_mode,author=uid,allow_single=false,single_author=NULL;
    END IF;
    RETURN jsonb_build_object('saved',true);
 END IF;
 rec:=app.store_sales_model(d,sid);
 RETURN rec||jsonb_build_object('shop',shop,'revision',rev,'editable',can_edit);
END $$;
REVOKE ALL ON FUNCTION public.store_classification(uuid,jsonb) FROM PUBLIC,anon,app_worker,app_definer,app_public_actions;
GRANT EXECUTE ON FUNCTION public.store_classification(uuid,jsonb) TO authenticated;

-- +migrate Down
DROP FUNCTION public.store_classification(uuid,jsonb);
CREATE POLICY hub_coach ON public.hub_rules FOR SELECT TO authenticated USING(seller_id=app.current_seller_id() AND coach=app.current_user_id());
GRANT INSERT(coach),UPDATE(coach) ON public.hub_rules TO authenticated;
CREATE OR REPLACE FUNCTION app.growth_model(d date) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
WITH cfg AS (
 SELECT coalesce(b.industry_key,s.industry,'other') trade,b.purchase_cycle cycle_name,h.growth_mode manual
 FROM public.sellers s LEFT JOIN public.business_profiles b ON b.seller_id=s.id
 LEFT JOIN public.hub_rules h ON h.seller_id=s.id WHERE s.id=app.current_seller_id()
), sales AS MATERIALIZED (
 SELECT i.customer_id,(i.purchased_at AT TIME ZONE app.business_tz())::date dt,i.subtotal-i.discount_amount amt
 FROM public.v_valid_invoices i WHERE i.seller_id=app.current_seller_id() AND i.status='completed'
 AND i.purchased_at>=app.day_start(d-364) AND i.purchased_at<app.day_start(d+1) AND i.purchased_at<=now()
), visits AS (
 SELECT DISTINCT s.customer_id,s.dt FROM sales s JOIN public.customers c ON c.id=s.customer_id AND c.erased_at IS NULL
), spaced AS (
 SELECT customer_id,dt,dt-lag(dt) OVER(PARTITION BY customer_id ORDER BY dt) gap FROM visits
), buyers AS (
 SELECT customer_id,min(dt) first_day,min(dt) FILTER(WHERE gap IS NOT NULL) second_day,percentile_disc(.5) WITHIN GROUP (ORDER BY gap) typical FROM spaced GROUP BY customer_id
), stats AS (
 SELECT count(*) buyers,count(*) FILTER(WHERE first_day<=d-90) eligible,
 count(*) FILTER(WHERE first_day<=d-90 AND second_day<=first_day+90) repeats,
 count(*) FILTER(WHERE first_day<=d-180) seasoned,
 count(*) FILTER(WHERE first_day<=d-180 AND second_day<=first_day+180) twice,
 percentile_disc(.5) WITHIN GROUP(ORDER BY typical) gap FROM buyers
), volume AS (
 SELECT count(*) orders,count(customer_id) linked,coalesce(d-min(dt)+1,0) span,round(avg(amt)) ticket FROM sales
), evaluated AS (
 SELECT *,case when manual is not null then manual
 when trade IN ('project','construction','real_estate','املاک','کابینت‌سازی','پیمانکاری') then 'project'
 when trade IN ('wedding','آتلیه عروسی') then 'once'
 when linked*2>=orders and eligible>=20 and repeats*2>=eligible and gap<=45 then 'frequent'
 when linked*2>=orders and seasoned>=20 and twice*10<=seasoned then 'rare'
 when cycle_name IN ('yearly','half_yearly') or trade in ('jewelry','furniture','home','electronics','طلافروشی','مبلمان','لوازم خانگی') then 'rare'
 when buyers<10 or eligible<10 or linked*2<orders then 'cold'
 else 'regular' end mode FROM cfg CROSS JOIN stats CROSS JOIN volume
)
SELECT to_jsonb(e)||jsonb_build_object('cycle',greatest(90,coalesce(gap,0),case when cycle_name='yearly' then 365 else 180 end),
 'thin',buyers<10 or eligible<10 or linked*2<orders) FROM evaluated e
$$;

CREATE OR REPLACE FUNCTION app.growth_eligible(p_store uuid,p_person uuid) RETURNS boolean
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT EXISTS(SELECT FROM app.growth_coaches c JOIN app.kimia_team t ON t.user_id=c.person
 JOIN app.kimia_assignments a ON a.person=c.person AND a.store=p_store
 JOIN public.seller_members m ON m.user_id=c.person AND m.seller_id=p_store
 WHERE c.person=p_person AND t.enabled AND t.kind='agent' AND a.assigned AND NOT a.paused
 AND m.role='support' AND m.status='active' AND NOT (coalesce(m.support_blocks,'{}') && ARRAY['goal','tasks','assistant','reports','finance','sales']))
$$;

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

CREATE OR REPLACE FUNCTION public.set_message_template(p_type text, p_step integer, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_body text := nullif(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), '');
  v_why text; v_bad text;
BEGIN
  IF NOT coalesce((app.can_prepare() AND NOT EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=v_seller AND m.user_id=app.current_user_id() AND m.role='support' AND m.support_blocks && ARRAY['settings','marketing']::text[]))
 OR (app.current_seller_role()='staff' AND p_type IN ('referral_invite','inquiry_followup','back_in_stock') AND EXISTS(
 SELECT FROM public.hub_rules h JOIN public.seller_members m ON m.seller_id=h.seller_id AND m.user_id=h.coach
 WHERE h.seller_id=v_seller AND h.coach=app.current_user_id() AND m.status='active' AND NOT m.pos_only)),false) THEN RAISE EXCEPTION 'مجوز ویرایش این پیام را ندارید.' USING ERRCODE = '42501'; END IF;
  IF NOT EXISTS (SELECT 1 FROM app.message_template_keys() k WHERE k.msg_type = p_type AND k.step = coalesce(p_step, 0)) THEN
    RAISE EXCEPTION 'این نوع پیام وجود ندارد.' USING ERRCODE = '22023';
  END IF;
  IF v_body IS NULL THEN                                        -- back to the app's wording
    DELETE FROM public.message_templates WHERE msg_type = p_type AND step = coalesce(p_step, 0);
    RETURN NULL;
  END IF;
  IF length(v_body) NOT BETWEEN 10 AND 400 THEN RAISE EXCEPTION 'متن پیام باید بین ۱۰ تا ۴۰۰ نویسه باشد.' USING ERRCODE = '22023'; END IF;
  SELECT string_agg(DISTINCT m[1], '، ') INTO v_bad FROM regexp_matches(v_body, '(\{[^}]*\})', 'g') AS m
   WHERE m[1] NOT IN ('{فروشگاه}', '{کالا}', '{رده}', '{نام}', '{referral_code}');
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'این جای‌خالی‌ها شناخته نیستند: %. فقط {فروشگاه}، {کالا}، {رده} و {نام} را به کار ببرید.', v_bad USING ERRCODE = '22023'; END IF;
  IF p_type = 'referral_invite' AND position('{referral_code}' IN v_body) = 0 THEN
    RAISE EXCEPTION 'پیام معرفی باید {referral_code} را داشته باشد تا کد معرفی هر مشتری جایش بنشیند.' USING ERRCODE = '22023';
  END IF;
  v_why := public.validate_campaign_message(v_body, false);
  -- the owner writes free text: also the looser forms («فقط ۲ عدد از این کالا مانده»، «زود بیایید»)
  IF v_why IS NULL AND app.normalize_message(v_body) ~ '(فقط.{0,30}(مونده|مانده|باقی)|زود (بیایید|بیاید|باشید|بجنبید)|تا تموم نشده|تا تمام نشده)' THEN
    v_why := CASE WHEN app.normalize_message(v_body) ~ '(مونده|مانده|باقی|تموم|تمام)' THEN 'unverifiable_scarcity_claim' ELSE 'deadline_without_calendar_event' END;
  END IF;
  IF v_why IS NOT NULL THEN
    RAISE EXCEPTION '%', CASE v_why
      WHEN 'fake_social_proof_or_timer' THEN 'متن ادعایی دارد که نمی‌شود ثابتش کرد (مثل «همه دارند می‌خرند» یا شمارش معکوس). آن را بردارید.'
      WHEN 'unverifiable_scarcity_claim' THEN 'متن ادعای کمبود دارد (مثل «فقط چند عدد مانده»). پیام‌های خودکار نباید کمبود ساختگی بگویند.'
      WHEN 'deadline_without_calendar_event' THEN 'متن مهلت دارد (مثل «فقط تا امروز»). پیام‌های خودکار نباید مهلت ساختگی بگذارند.'
      ELSE 'متن پیام پذیرفته نشد.' END USING ERRCODE = '22023';
  END IF;
  INSERT INTO public.message_templates (seller_id, msg_type, step, body, updated_by)
  VALUES (v_seller, p_type, coalesce(p_step, 0), v_body, app.current_user_id())
  ON CONFLICT (seller_id, msg_type, step) DO UPDATE SET body = EXCLUDED.body, updated_by = EXCLUDED.updated_by;
  RETURN v_body;
END
$function$;

CREATE OR REPLACE FUNCTION public.growth_team(p_person uuid DEFAULT NULL,p_enable boolean DEFAULT NULL) RETURNS uuid[]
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

DROP FUNCTION app.store_sales_model(date,uuid);
DROP FUNCTION app.selected_growth_mode();
