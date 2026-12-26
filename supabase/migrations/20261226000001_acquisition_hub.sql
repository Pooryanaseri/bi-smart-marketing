-- +migrate Up
GRANT CREATE ON SCHEMA public,app TO app_definer;
CREATE TABLE public.hub_rules(
 seller_id uuid PRIMARY KEY DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 author uuid NOT NULL DEFAULT app.current_user_id(),
 quota int NOT NULL DEFAULT 0 CHECK(quota BETWEEN 0 AND 20),
 last_run date, coach uuid);
CREATE TABLE public.hub_pages(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 title text NOT NULL CHECK(length(title) BETWEEN 3 AND 90), detail text NOT NULL CHECK(length(detail) BETWEEN 3 AND 300),
 tool text NOT NULL CHECK(tool IN ('budget','gift','split','size','compare')),
 channel text NOT NULL CHECK(channel IN ('instagram','telegram','offline','direct','other','paid_search','organic_search','marketplace','referral')),
 category text NOT NULL DEFAULT '', theme text NOT NULL CHECK(theme IN ('jade','wine','indigo')),
 active boolean NOT NULL DEFAULT true,created_at timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.storefront_requests ADD COLUMN hub_page uuid REFERENCES public.hub_pages(id);
CREATE INDEX hub_source ON public.storefront_requests(seller_id,hub_page) WHERE hub_page IS NOT NULL;
CREATE TABLE public.hub_contacts(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 inquiry_id uuid NOT NULL REFERENCES public.inquiries(id) ON DELETE CASCADE,
 stage text NOT NULL CHECK(stage IN ('needs','compare','ready','later','lost')),
 due date, changed timestamptz NOT NULL DEFAULT now(), PRIMARY KEY(seller_id,inquiry_id));
CREATE TABLE public.hub_directory(
 seller_id uuid PRIMARY KEY DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 label text NOT NULL CHECK(length(label) BETWEEN 2 AND 80),city text NOT NULL CHECK(length(city) BETWEEN 2 AND 60),
 trade text NOT NULL CHECK(length(trade) BETWEEN 2 AND 50), wanted text NOT NULL CHECK(length(wanted) BETWEEN 2 AND 60),
 visible boolean NOT NULL DEFAULT false);
CREATE TABLE public.hub_deals(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 partner uuid NOT NULL REFERENCES public.sellers(id), pct integer NOT NULL CHECK(pct BETWEEN 1 AND 50),
 amount bigint NOT NULL CHECK(amount BETWEEN 1 AND 10000000000),
 state text NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','active','closed')),
 link uuid REFERENCES public.gift_links(id), code text, created_at timestamptz NOT NULL DEFAULT now(),
 CHECK (partner<>seller_id));
CREATE UNIQUE INDEX hub_pair ON public.hub_deals(seller_id,partner) WHERE state<>'closed';

ALTER TABLE public.hub_rules ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.hub_rules FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(author,quota,coach),UPDATE(author,quota,coach) ON public.hub_rules TO authenticated;
CREATE POLICY hub_rules_owner ON public.hub_rules FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND author=app.current_user_id());
CREATE TRIGGER hub_rules_guard BEFORE INSERT OR UPDATE OR DELETE ON public.hub_rules FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER hub_rules_tenant BEFORE INSERT OR UPDATE ON public.hub_rules FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER hub_rules_audit AFTER INSERT OR UPDATE ON public.hub_rules FOR EACH ROW EXECUTE FUNCTION app.audit_row('hub_rules','seller_id','quota,coach,author');
ALTER TABLE public.hub_pages ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.hub_pages FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(title,detail,tool,channel,category,theme),UPDATE(active) ON public.hub_pages TO authenticated;
CREATE POLICY hub_pages_owner ON public.hub_pages FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE TRIGGER hub_pages_guard BEFORE INSERT OR UPDATE OR DELETE ON public.hub_pages FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER hub_pages_tenant BEFORE INSERT OR UPDATE ON public.hub_pages FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER hub_pages_audit AFTER INSERT OR UPDATE ON public.hub_pages FOR EACH ROW EXECUTE FUNCTION app.audit_row('hub_pages','seller_id','id,title,active,channel');
ALTER TABLE public.hub_contacts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.hub_contacts FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(inquiry_id,stage,due),UPDATE(stage,due,changed) ON public.hub_contacts TO authenticated;
CREATE POLICY hub_contacts_owner ON public.hub_contacts FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND EXISTS(SELECT FROM public.inquiries q WHERE q.id=inquiry_id AND q.seller_id=app.current_seller_id()));
CREATE TRIGGER hub_contacts_guard BEFORE INSERT OR UPDATE OR DELETE ON public.hub_contacts FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER hub_contacts_tenant BEFORE INSERT OR UPDATE ON public.hub_contacts FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER hub_contacts_audit AFTER INSERT OR UPDATE ON public.hub_contacts FOR EACH ROW EXECUTE FUNCTION app.audit_row('hub_contacts','seller_id','inquiry_id,stage,due');
ALTER TABLE public.hub_directory ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.hub_directory FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(label,city,trade,wanted,visible),UPDATE(label,city,trade,wanted,visible) ON public.hub_directory TO authenticated;
CREATE POLICY hub_directory_owner ON public.hub_directory FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE TRIGGER hub_directory_guard BEFORE INSERT OR UPDATE OR DELETE ON public.hub_directory FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER hub_directory_tenant BEFORE INSERT OR UPDATE ON public.hub_directory FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER hub_directory_audit AFTER INSERT OR UPDATE ON public.hub_directory FOR EACH ROW EXECUTE FUNCTION app.audit_row('hub_directory','seller_id','city,trade,visible');
ALTER TABLE public.hub_deals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.hub_deals FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(partner,pct,amount) ON public.hub_deals TO authenticated;
CREATE POLICY hub_deals_owner ON public.hub_deals FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND EXISTS(SELECT FROM public.hub_directory d WHERE d.seller_id=partner AND visible) AND EXISTS(SELECT FROM public.hub_directory d WHERE d.seller_id=app.current_seller_id() AND visible));
CREATE TRIGGER hub_deals_guard BEFORE INSERT OR UPDATE OR DELETE ON public.hub_deals FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER hub_deals_tenant BEFORE INSERT OR UPDATE ON public.hub_deals FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER hub_deals_audit AFTER INSERT OR UPDATE ON public.hub_deals FOR EACH ROW EXECUTE FUNCTION app.audit_row('hub_deals','seller_id','id,partner,state,pct,amount');
GRANT SELECT ON public.hub_contacts TO app_definer;
CREATE POLICY hub_contacts_worker ON public.hub_contacts FOR SELECT TO app_definer USING(seller_id=app.current_seller_id());
GRANT SELECT,UPDATE(last_run) ON public.hub_rules TO app_definer;
CREATE POLICY hub_work ON public.hub_rules TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
CREATE POLICY hub_coach ON public.hub_rules FOR SELECT TO authenticated USING(seller_id=app.current_seller_id() AND coach=app.current_user_id());
CREATE POLICY hub_list ON public.hub_directory FOR SELECT TO authenticated,app_definer USING
 (visible AND app.claimed_membership_role()='owner' AND app.current_seller_id() IS NOT NULL);
CREATE POLICY hub_recipient ON public.hub_deals FOR SELECT TO authenticated USING(partner=app.current_seller_id() AND app.claimed_membership_role()='owner');
GRANT SELECT ON public.hub_directory TO app_definer;
GRANT SELECT,UPDATE(state,code,link) ON public.hub_deals TO app_definer;
CREATE POLICY hub_both ON public.hub_deals TO app_definer USING(app.current_seller_id() IN (seller_id,partner)) WITH CHECK(app.current_seller_id() IN (seller_id,partner));

CREATE OR REPLACE FUNCTION app.suggestion_message_base(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام! از خریدت توی %s راضی بودی؟ اگه دوستی داری که دنبال همین چیزاست، کد {referral_code} رو براش بفرست. ممنون که ما رو معرفی می‌کنی!', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام! یه خبر خوب، %s که از %s سراغش رو گرفتی موجود شده. اگه هنوز دنبالش هستی بهمون خبر بده.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام! هنوز به %s فکر می‌کنی؟ اگه بین چند تا گزینه موندی، بهمون بگو چی برات مهم‌تره تا توی %s کمکت کنیم.', p_product, p_store)
    -- 0102: a birthday greeting; no gift, no offer, no deadline (GR-05, GR-06)
    WHEN p_type = 'birthday'
      THEN format('سلام، تولدتان مبارک! همه ما در %s برایتان سالی پر از شادی و سلامتی آرزو می‌کنیم.', p_store)
    -- 0100: the post-purchase question; the link (opinion or opt-out) follows on its own line
    WHEN p_type = 'feedback'
      THEN format('سلام، از خرید شما از %s سپاسگزاریم. اگر فرصت دارید، با یک کلیک بگویید چقدر راضی بودید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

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

CREATE OR REPLACE FUNCTION app.hub_invite(p_customer_id uuid, p_as_of date, approver uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_as_of  date := coalesce(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  pg       public.referral_programs%ROWTYPE;
  v_why    jsonb;
  v_code   text;
  v_sid    uuid;
BEGIN
  IF approver IS NULL THEN
    RAISE EXCEPTION 'only the owner approves referral invitations' USING ERRCODE = '42501';
  END IF;
  pg := app.referral_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the referral program is disabled' USING ERRCODE = '55000'; END IF;
  v_why := app.referral_ineligibility(v_seller, p_customer_id, v_as_of);
  IF v_why ? 'customer_not_found' THEN RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002'; END IF;
  IF jsonb_array_length(v_why) > 0 THEN
    RETURN jsonb_build_object('invited', false, 'reasons', v_why);
  END IF;
  SELECT referral_code INTO v_code FROM public.customers WHERE seller_id = v_seller AND id = p_customer_id FOR UPDATE;
  IF v_code IS NULL THEN
    v_code := 'R' || upper(substr(md5(v_seller::text || p_customer_id::text), 1, 7));
    UPDATE public.customers SET referral_code = v_code WHERE seller_id = v_seller AND id = p_customer_id;
  END IF;
  INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
    reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
    recommended_channel, recommended_tone, recommended_incentive, status, approved_at, approved_by, decision_note, idempotency_key, expires_at)
  VALUES (v_seller, p_customer_id, 'customer', 'referral_invite', 'دعوت به معرفی دوستان',
          'مشتری راضی با دست‌کم دو خرید؛ دعوت تأییدشده مالک برای معرفی دوستان.', 'referral_eligible',
          jsonb_build_object('referral_code', v_code, 'referee_reward', pg.referee_reward, 'referrer_reward', pg.referrer_reward,
                             'referrer_reward_type', pg.referrer_reward_type, 'min_order_amount', pg.min_order_amount,
                             'eligibility', jsonb_build_object('min_orders', pg.min_referrer_orders, 'min_satisfaction', pg.min_satisfaction)),
          1, 0, 0, 0, 'low', 'sms', 'encouraging', 'none', 'approved', now(), approver, 'owner invite',
          format('referral_invite:%s', p_customer_id), now() + interval '7 days')
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_sid;
  RETURN jsonb_build_object('invited', v_sid IS NOT NULL, 'referral_code', v_code, 'suggestion_id', v_sid,
                            'reason', CASE WHEN v_sid IS NULL THEN 'already_invited' END);
END
$$;

REVOKE ALL ON FUNCTION app.hub_invite(uuid,date,uuid) FROM PUBLIC,authenticated,anon,app_public_actions,app_worker;
GRANT EXECUTE ON FUNCTION app.hub_invite(uuid,date,uuid) TO app_definer;

CREATE OR REPLACE FUNCTION public.invite_referral(p_customer_id uuid,p_as_of date DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF app.current_seller_role() IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 RETURN app.hub_invite(p_customer_id,p_as_of,app.current_user_id());
END $$;
CREATE FUNCTION public.hub_referrals(manual boolean) RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); d date:=(now() AT TIME ZONE app.business_tz())::date; h public.hub_rules; pg public.referral_programs; c record; n int:=0; inv jsonb;
BEGIN
 IF (manual IS TRUE AND app.current_seller_role() IS DISTINCT FROM 'owner') OR (manual IS NOT TRUE AND NOT app.is_trusted_server_role()) THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO h FROM public.hub_rules WHERE seller_id=s FOR UPDATE;
 IF NOT FOUND OR h.quota=0 OR h.last_run>=d OR NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=s AND role='owner' AND status='active' AND user_id=h.author)
 OR NOT EXISTS(SELECT FROM public.messaging_settings WHERE seller_id=s AND messaging_enabled) THEN RETURN 0; END IF;
 SELECT * INTO pg FROM public.referral_programs WHERE seller_id=s AND enabled;
 IF NOT FOUND OR pg.referrer_reward_type<>'wallet' OR pg.referee_reward<=0 OR
 NOT coalesce((app.gift_gate(s,pg.referee_reward+pg.referrer_reward)->>'ok')::boolean,false) THEN RETURN 0; END IF;
 UPDATE public.hub_rules SET last_run=d WHERE seller_id=s;
 FOR c IN SELECT u.id FROM public.customers u JOIN public.v_valid_invoices i ON i.customer_id=u.id AND i.seller_id=s AND i.status='completed' AND i.purchased_at<app.day_start(d)
 WHERE u.seller_id=s AND u.erased_at IS NULL AND u.consent_sms AND u.phone IS NOT NULL AND NOT u.archived_for_marketing AND NOT app.in_global_holdout(s,u.id) AND NOT app.sms_undeliverable(s,u.id) AND NOT app.is_fatigued(s,u.id,now())
 AND NOT EXISTS (SELECT FROM public.smart_suggestions x WHERE x.seller_id=s AND x.customer_id=u.id AND x.suggestion_type='referral_invite')
 GROUP BY u.id HAVING count(*)>=pg.min_referrer_orders ORDER BY max(i.purchased_at) DESC,count(*) DESC,u.id LIMIT 80 LOOP
 inv:=app.hub_invite(c.id,d,h.author);
 IF (inv->>'invited')::boolean THEN
 PERFORM app.ensure_friend_link(s,c.id); n:=n+1; EXIT WHEN n>=h.quota;
 END IF;
 END LOOP;
 RETURN n;
END $$;
ALTER FUNCTION public.hub_referrals(boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.hub_referrals(boolean) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.hub_referrals(boolean) TO authenticated;

CREATE OR REPLACE FUNCTION public.job_growth_pulse() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); n int;
BEGIN
 DELETE FROM app.growth_pulses p WHERE p.seller=s AND NOT EXISTS
 (SELECT 1 FROM public.seller_members m WHERE m.seller_id=s AND m.user_id=p.author AND m.role='owner' AND m.status='active');
 INSERT INTO app.growth_pulses(seller,author,stamp,revision,facts)
 SELECT s,m.user_id,now(),coalesce(j.revision,0),app.growth_scan(s,m.user_id)
 FROM public.seller_members m LEFT JOIN app.growth_journal j ON j.seller=s AND j.author=m.user_id
 WHERE m.seller_id=s AND m.role='owner' AND m.status='active'
 ON CONFLICT(seller,author) DO UPDATE SET stamp=excluded.stamp,revision=excluded.revision,facts=excluded.facts,
 slots=(app.growth_pulses.slots << least(337,excluded.first_slot-floor(extract(epoch FROM app.growth_pulses.stamp)/1800)::bigint)::int) | 1::bit(337)
 WHERE app.growth_pulses.stamp<excluded.stamp;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF EXISTS (SELECT FROM public.hub_rules WHERE seller_id=s AND quota>0 AND (last_run IS NULL OR last_run<(now() AT TIME ZONE app.business_tz())::date)) THEN
 PERFORM public.hub_referrals(false);
 END IF;
 RETURN n;
END $$;

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  -- Do not send an inquiry campaign the owner has declined or deferred, even when it was already queued.
  UPDATE public.campaign_logs l SET status='suppressed',suppression_reason='inquiry_paused'
  WHERE l.seller_id=v_seller AND l.status='queued' AND EXISTS(
    SELECT FROM public.smart_suggestions x JOIN public.hub_contacts h
    ON h.seller_id=x.seller_id AND h.inquiry_id::text=(x.reason_metadata_json#>>'{inquiry,id}')
    WHERE x.seller_id=v_seller AND x.customer_id=l.customer_id AND x.campaign_id=l.campaign_id
    AND x.suggestion_type IN ('inquiry_followup','inquiry_offer','back_in_stock')
    AND (h.stage='lost' OR h.due>v_local::date));
  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key, l.variant
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(CASE WHEN cl.variant = 'b' THEN c.message_b ELSE c.message END,   -- 0082: the customer's text (A/B)
                 '{referral_code}', coalesce(cu.referral_code, '') ||
                 coalesce((SELECT E'\n'||current_setting('app.hub_origin',true)||'/g/'||g.code FROM public.gift_links g
                 WHERE g.seller_id=v_seller AND g.customer_id=cu.id AND g.kind='friend' AND g.active
                 AND current_setting('app.hub_origin',true) ~ '^https://[a-zA-Z0-9.-]+$' AND (app.gift_offer(g)->>'open')::boolean LIMIT 1),'')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;

CREATE FUNCTION public.hub_decide(deal uuid,accept boolean) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); d public.hub_deals; result jsonb; other_name text;
BEGIN
 IF app.current_seller_role() IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO d FROM public.hub_deals WHERE id=deal AND s IN (seller_id,partner) FOR UPDATE;
 IF NOT FOUND OR d.state='closed' THEN RETURN 'stale'; END IF;
 IF accept THEN
 IF d.partner<>s OR d.state<>'pending' THEN RETURN 'stale'; END IF;
 SELECT label INTO other_name FROM public.hub_directory WHERE seller_id=d.seller_id AND visible;
 IF other_name IS NULL OR NOT EXISTS(SELECT FROM public.hub_directory WHERE seller_id=s AND visible) THEN RETURN 'stale'; END IF;
 result:=public.create_partner_link(other_name,NULL,d.pct,d.amount,14,90);
 IF NOT (result->>'created')::boolean THEN RETURN 'margin'; END IF;
 UPDATE public.hub_deals SET state='active',link=(result->>'id')::uuid,code=result->>'code' WHERE id=deal;
 RETURN 'active';
 END IF;
 IF d.state='active' THEN
 IF d.partner<>s THEN RETURN 'stale'; END IF;
 PERFORM public.set_gift_link_active(d.link,false);
 END IF;
 UPDATE public.hub_deals SET state='closed' WHERE id=deal;
 RETURN 'closed';
END $$;
ALTER FUNCTION public.hub_decide(uuid,boolean) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.hub_decide(uuid,boolean) FROM PUBLIC,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.hub_decide(uuid,boolean) TO authenticated;
REVOKE CREATE ON SCHEMA public,app FROM app_definer;

CREATE OR REPLACE FUNCTION public.storefront_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('landing',(SELECT jsonb_build_object('id',h.id,'title',h.title,'detail',h.detail,'category',h.category,'tool',h.tool,'theme',h.theme,'channel',h.channel)
 FROM public.hub_pages h WHERE h.seller_id=s.id AND h.active AND h.id::text=current_setting('app.hub_page',true)), 'store', s.name, 'bale', f.bale_username, 'ref', s.ref_code,   -- ref: the store's own invite code (0138), for the footer
    'products', coalesce((SELECT jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'price', p.sale_price, 'category', pc.name,
                                  'in_stock', coalesce(st.qty, 0) > 0) ORDER BY pc.name NULLS LAST, p.name)
                            FROM (SELECT * FROM public.products WHERE seller_id = s.id AND is_active AND sale_price > 0 ORDER BY name LIMIT 300) p
                            LEFT JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
                            LEFT JOIN LATERAL (SELECT sum(e.quantity) AS qty FROM public.inventory_events e
                                                WHERE e.seller_id = p.seller_id AND e.product_id = p.id) st ON true), '[]'))
    FROM public.storefront_settings f JOIN public.sellers s ON s.id = f.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.enabled AND s.status = 'active'
$function$;

CREATE OR REPLACE FUNCTION public.storefront_request(p_code text, p_product uuid, p_phone text, p_name text, p_consent boolean, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.storefront_settings%ROWTYPE; v_phone text := app.normalize_phone(p_phone); v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), '');
  v_product uuid; v_cust uuid; v_stock boolean; v_inq uuid; v_consents boolean; landing public.hub_pages;
BEGIN
  IF v_phone IS NULL OR p_product IS NULL OR (p_ip_hash IS NOT NULL AND p_ip_hash !~ '^[0-9a-f]{64}$') THEN RETURN 'invalid'; END IF;
  SELECT x.* INTO f FROM public.storefront_settings x JOIN public.sellers s ON s.id = x.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND x.code = p_code AND x.enabled AND s.status = 'active';
  IF NOT FOUND THEN RETURN 'closed'; END IF;
  IF nullif(current_setting('app.hub_page',true),'') IS NOT NULL THEN
    SELECT * INTO landing FROM public.hub_pages WHERE seller_id=f.seller_id AND active AND id::text=current_setting('app.hub_page',true) FOR SHARE;
    IF NOT FOUND OR NOT EXISTS(SELECT FROM public.products p LEFT JOIN public.product_categories pc ON pc.id=p.category_id AND pc.seller_id=f.seller_id
      WHERE p.seller_id=f.seller_id AND p.id=p_product AND p.sale_price>0 AND (landing.category='' OR pc.name=landing.category)) THEN RETURN 'closed'; END IF;
    PERFORM set_config('app.storefront_channel',landing.channel,true);
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(f.seller_id::text||v_phone,0));
  SELECT id INTO v_product FROM public.products WHERE seller_id = f.seller_id AND id = p_product AND is_active;
  IF v_product IS NULL THEN RETURN 'invalid'; END IF;
  IF p_ip_hash IS NOT NULL
     AND (SELECT count(*) FROM public.storefront_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 10 THEN
    RETURN 'rate';
  END IF;

  SELECT id, consent_sms INTO v_cust, v_consents FROM public.customers
   WHERE seller_id = f.seller_id AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
  -- the same number for the same product within a day: one inquiry
  IF v_cust IS NOT NULL AND EXISTS (SELECT 1 FROM public.inquiries i JOIN public.storefront_requests r ON r.inquiry_id = i.id
                                     WHERE i.seller_id = f.seller_id AND i.customer_id = v_cust AND i.product_id = v_product
                                       AND i.created_at > now() - interval '1 day') THEN
    RETURN 'sent';
  END IF;
  IF v_cust IS NULL THEN
    INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, acquisition_source)
    VALUES (f.seller_id, 'W-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone,
    CASE WHEN current_setting('app.storefront_channel',true) IN ('instagram','telegram','paid_search','organic_search','marketplace','offline','other','direct','referral')
         THEN current_setting('app.storefront_channel',true) ELSE 'direct' END, 'ویترین آنلاین')
    RETURNING id, consent_sms INTO v_cust, v_consents;
  END IF;
  v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = f.seller_id AND e.product_id = v_product), 0) > 0;
  INSERT INTO public.inquiries (seller_id, customer_id, channel, product_id, asked, in_stock, outcome, note, status, consent_request)
  VALUES (f.seller_id, v_cust, 'website', v_product, 'availability', v_stock, 'thinking', coalesce('صفحه جذب · '||landing.title,'از ویترین آنلاین'), 'open',
          CASE WHEN coalesce(p_consent, false) AND NOT coalesce(v_consents, false) THEN 'pending' ELSE 'none' END)
  RETURNING id INTO v_inq;
  INSERT INTO public.storefront_requests (seller_id, inquiry_id, ip_hash,hub_page) VALUES (f.seller_id, v_inq, p_ip_hash,landing.id);
  RETURN 'sent';
END
$function$;

-- +migrate Down
DO $$ BEGIN IF current_setting('migrate.allow_data_loss',true) IS DISTINCT FROM 'on' AND
 (EXISTS(SELECT FROM public.hub_rules) OR EXISTS(SELECT FROM public.hub_pages) OR EXISTS(SELECT FROM public.hub_contacts) OR EXISTS(SELECT FROM public.hub_directory) OR EXISTS(SELECT FROM public.hub_deals))
 THEN RAISE EXCEPTION 'acquisition data exists'; END IF; END $$;
CREATE OR REPLACE FUNCTION public.storefront_request(p_code text, p_product uuid, p_phone text, p_name text, p_consent boolean, p_ip_hash text DEFAULT NULL)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE f public.storefront_settings%ROWTYPE; v_phone text := app.normalize_phone(p_phone); v_name text := nullif(left(btrim(coalesce(p_name, '')), 80), '');
  v_product uuid; v_cust uuid; v_stock boolean; v_inq uuid; v_consents boolean;
BEGIN
  IF v_phone IS NULL OR p_product IS NULL OR (p_ip_hash IS NOT NULL AND p_ip_hash !~ '^[0-9a-f]{64}$') THEN RETURN 'invalid'; END IF;
  SELECT x.* INTO f FROM public.storefront_settings x JOIN public.sellers s ON s.id = x.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND x.code = p_code AND x.enabled AND s.status = 'active';
  IF NOT FOUND THEN RETURN 'closed'; END IF;
  SELECT id INTO v_product FROM public.products WHERE seller_id = f.seller_id AND id = p_product AND is_active;
  IF v_product IS NULL THEN RETURN 'invalid'; END IF;
  IF p_ip_hash IS NOT NULL
     AND (SELECT count(*) FROM public.storefront_requests WHERE ip_hash = p_ip_hash AND created_at > now() - interval '1 hour') >= 10 THEN
    RETURN 'rate';
  END IF;

  SELECT id, consent_sms INTO v_cust, v_consents FROM public.customers
   WHERE seller_id = f.seller_id AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
  -- the same number for the same product within a day: one inquiry
  IF v_cust IS NOT NULL AND EXISTS (SELECT 1 FROM public.inquiries i JOIN public.storefront_requests r ON r.inquiry_id = i.id
                                     WHERE i.seller_id = f.seller_id AND i.customer_id = v_cust AND i.product_id = v_product
                                       AND i.created_at > now() - interval '1 day') THEN
    RETURN 'sent';
  END IF;
  IF v_cust IS NULL THEN
    INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, acquisition_source)
    VALUES (f.seller_id, 'W-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone,
    CASE WHEN current_setting('app.storefront_channel',true) IN ('instagram','telegram','paid_search','organic_search','marketplace','offline','other','direct','referral')
         THEN current_setting('app.storefront_channel',true) ELSE 'direct' END, 'ویترین آنلاین')
    RETURNING id, consent_sms INTO v_cust, v_consents;
  END IF;
  v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = f.seller_id AND e.product_id = v_product), 0) > 0;
  INSERT INTO public.inquiries (seller_id, customer_id, channel, product_id, asked, in_stock, outcome, note, status, consent_request)
  VALUES (f.seller_id, v_cust, 'website', v_product, 'availability', v_stock, 'thinking', 'از ویترین آنلاین', 'open',
          CASE WHEN coalesce(p_consent, false) AND NOT coalesce(v_consents, false) THEN 'pending' ELSE 'none' END)
  RETURNING id INTO v_inq;
  INSERT INTO public.storefront_requests (seller_id, inquiry_id, ip_hash) VALUES (f.seller_id, v_inq, p_ip_hash);
  RETURN 'sent';
END
$function$;

CREATE OR REPLACE FUNCTION public.storefront_page(p_code text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object('store', s.name, 'bale', f.bale_username, 'ref', s.ref_code,   -- ref: the store's own invite code (0138), for the footer
    'products', coalesce((SELECT jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'price', p.sale_price, 'category', pc.name,
                                  'in_stock', coalesce(st.qty, 0) > 0) ORDER BY pc.name NULLS LAST, p.name)
                            FROM (SELECT * FROM public.products WHERE seller_id = s.id AND is_active AND sale_price > 0 ORDER BY name LIMIT 300) p
                            LEFT JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
                            LEFT JOIN LATERAL (SELECT sum(e.quantity) AS qty FROM public.inventory_events e
                                                WHERE e.seller_id = p.seller_id AND e.product_id = p.id) st ON true), '[]'))
    FROM public.storefront_settings f JOIN public.sellers s ON s.id = f.seller_id
   WHERE p_code ~ '^[0-9A-Za-z]{10}$' AND f.code = p_code AND f.enabled AND s.status = 'active'
$function$;

CREATE OR REPLACE FUNCTION public.claim_outbox_batch(p_limit integer DEFAULT 50, p_now timestamp with time zone DEFAULT now(), p_lease_seconds integer DEFAULT 300)
 RETURNS TABLE(log_id uuid, campaign_id uuid, customer_id uuid, channel text, phone text, email text, message text, attempt integer, idempotency_key text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
#variable_conflict use_column
DECLARE
  v_seller uuid := app.require_seller();
  s        public.messaging_settings%ROWTYPE;
  v_local  timestamp;
  v_quiet  boolean;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500 THEN
    RAISE EXCEPTION 'p_limit must be between 1 and 500' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND OR NOT s.messaging_enabled THEN
    RETURN;                                  -- per-seller kill switch
  END IF;
  v_local := p_now AT TIME ZONE s.timezone;
  v_quiet := CASE WHEN s.quiet_hours_start > s.quiet_hours_end
                  THEN v_local::time >= s.quiet_hours_start OR v_local::time < s.quiet_hours_end
                  ELSE v_local::time >= s.quiet_hours_start AND v_local::time < s.quiet_hours_end END;
  IF v_quiet THEN
    RETURN;                                  -- quiet hours: try again later
  END IF;

  -- A lease that expired on the last allowed attempt is dead-lettered, never re-sent.
  UPDATE public.campaign_logs l
     SET status = 'failed', failed_at = p_now, next_attempt_at = NULL,
         last_error = concat_ws(' | ', l.last_error, 'lease expired after max attempts')
   WHERE l.seller_id = v_seller AND l.status = 'sending' AND l.next_attempt_at <= p_now AND l.attempts >= 3;

  -- Consent may have changed since dispatch: suppress instead of sending.
  UPDATE public.campaign_logs l
     SET status = 'suppressed', suppression_reason = 'consent_withdrawn'
    FROM public.customers cu, public.campaigns cp
   WHERE l.seller_id = v_seller AND cu.seller_id = l.seller_id AND cu.id = l.customer_id
     AND cp.seller_id = l.seller_id AND cp.id = l.campaign_id
     AND l.status IN ('queued', 'sending')
     AND (NOT app.channel_consent(cu.consent_sms, cu.consent_email, cp.channel) OR cu.archived_for_marketing);

  RETURN QUERY
  WITH due AS (
    SELECT l.id
    FROM public.campaign_logs l
    JOIN public.campaigns c ON c.seller_id = l.seller_id AND c.id = l.campaign_id
    WHERE l.seller_id = v_seller
      AND c.status = 'running'
      AND ((l.status = 'queued' AND (l.next_attempt_at IS NULL OR l.next_attempt_at <= p_now))
        OR (l.status = 'sending' AND l.next_attempt_at <= p_now))     -- expired lease
    ORDER BY l.queued_at, l.id
    LIMIT p_limit
    FOR UPDATE OF l SKIP LOCKED
  ), claimed AS (
    UPDATE public.campaign_logs l
       SET status = 'sending', attempts = l.attempts + 1,
           next_attempt_at = p_now + make_interval(secs => p_lease_seconds)
      FROM due
     WHERE l.id = due.id
    RETURNING l.id, l.campaign_id, l.customer_id, l.attempts, l.idempotency_key, l.variant
  )
  SELECT cl.id, cl.campaign_id, cl.customer_id, c.channel, cu.phone, cu.email,
         replace(CASE WHEN cl.variant = 'b' THEN c.message_b ELSE c.message END,   -- 0082: the customer's text (A/B)
                 '{referral_code}', coalesce(cu.referral_code, '')),   -- per-recipient code (referral invites)
         cl.attempts, cl.idempotency_key
  FROM claimed cl
  JOIN public.campaigns c ON c.seller_id = v_seller AND c.id = cl.campaign_id
  JOIN public.customers cu ON cu.seller_id = v_seller AND cu.id = cl.customer_id;
END
$function$;

CREATE OR REPLACE FUNCTION public.job_growth_pulse() RETURNS int
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); n int;
BEGIN
 DELETE FROM app.growth_pulses p WHERE p.seller=s AND NOT EXISTS
 (SELECT 1 FROM public.seller_members m WHERE m.seller_id=s AND m.user_id=p.author AND m.role='owner' AND m.status='active');
 INSERT INTO app.growth_pulses(seller,author,stamp,revision,facts)
 SELECT s,m.user_id,now(),coalesce(j.revision,0),app.growth_scan(s,m.user_id)
 FROM public.seller_members m LEFT JOIN app.growth_journal j ON j.seller=s AND j.author=m.user_id
 WHERE m.seller_id=s AND m.role='owner' AND m.status='active'
 ON CONFLICT(seller,author) DO UPDATE SET stamp=excluded.stamp,revision=excluded.revision,facts=excluded.facts,
 slots=(app.growth_pulses.slots << least(337,excluded.first_slot-floor(extract(epoch FROM app.growth_pulses.stamp)/1800)::bigint)::int) | 1::bit(337)
 WHERE app.growth_pulses.stamp<excluded.stamp;
 GET DIAGNOSTICS n=ROW_COUNT;
 RETURN n;
END $$;

CREATE OR REPLACE FUNCTION public.invite_referral(p_customer_id uuid, p_as_of date DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_seller uuid := app.require_seller();
  v_as_of  date := coalesce(p_as_of, (now() AT TIME ZONE app.business_tz())::date);
  pg       public.referral_programs%ROWTYPE;
  v_why    jsonb;
  v_code   text;
  v_sid    uuid;
BEGIN
  IF coalesce(app.current_seller_role(), '') <> 'owner' THEN
    RAISE EXCEPTION 'only the owner approves referral invitations' USING ERRCODE = '42501';
  END IF;
  pg := app.referral_program(v_seller);
  IF NOT pg.enabled THEN RAISE EXCEPTION 'the referral program is disabled' USING ERRCODE = '55000'; END IF;
  v_why := app.referral_ineligibility(v_seller, p_customer_id, v_as_of);
  IF v_why ? 'customer_not_found' THEN RAISE EXCEPTION 'customer not found' USING ERRCODE = 'P0002'; END IF;
  IF jsonb_array_length(v_why) > 0 THEN
    RETURN jsonb_build_object('invited', false, 'reasons', v_why);
  END IF;
  SELECT referral_code INTO v_code FROM public.customers WHERE seller_id = v_seller AND id = p_customer_id FOR UPDATE;
  IF v_code IS NULL THEN
    v_code := 'R' || upper(substr(md5(v_seller::text || p_customer_id::text), 1, 7));
    UPDATE public.customers SET referral_code = v_code WHERE seller_id = v_seller AND id = p_customer_id;
  END IF;
  INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
    reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
    recommended_channel, recommended_tone, recommended_incentive, status, approved_at, approved_by, decision_note, idempotency_key, expires_at)
  VALUES (v_seller, p_customer_id, 'customer', 'referral_invite', 'دعوت به معرفی دوستان',
          'مشتری راضی با دست‌کم دو خرید؛ دعوت تأییدشده مالک برای معرفی دوستان.', 'referral_eligible',
          jsonb_build_object('referral_code', v_code, 'referee_reward', pg.referee_reward, 'referrer_reward', pg.referrer_reward,
                             'referrer_reward_type', pg.referrer_reward_type, 'min_order_amount', pg.min_order_amount,
                             'eligibility', jsonb_build_object('min_orders', pg.min_referrer_orders, 'min_satisfaction', pg.min_satisfaction)),
          1, 0, 0, 0, 'low', 'sms', 'encouraging', 'none', 'approved', now(), app.current_user_id(), 'owner invite',
          format('referral_invite:%s', p_customer_id), now() + interval '7 days')
  ON CONFLICT (seller_id, idempotency_key) DO NOTHING
  RETURNING id INTO v_sid;
  RETURN jsonb_build_object('invited', v_sid IS NOT NULL, 'referral_code', v_code, 'suggestion_id', v_sid,
                            'reason', CASE WHEN v_sid IS NULL THEN 'already_invited' END);
END
$$;

CREATE OR REPLACE FUNCTION public.set_message_template(p_type text, p_step integer, p_body text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_seller uuid := app.require_seller(); v_body text := nullif(btrim(regexp_replace(coalesce(p_body, ''), '\s+', ' ', 'g')), '');
  v_why text; v_bad text;
BEGIN
  IF NOT app.can_prepare() THEN RAISE EXCEPTION 'فقط مالک فروشگاه متن پیام‌ها را تغییر می‌دهد.' USING ERRCODE = '42501'; END IF;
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

CREATE OR REPLACE FUNCTION app.suggestion_message_base(p_type text, p_step integer, p_store text, p_product text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  SELECT CASE
    WHEN p_type IN ('winback', 'reactivation') AND coalesce(p_step, 0) = 0
      THEN format('سلام، مدتی است از شما در %s خبری نداریم. اگر سؤالی دارید یا کمکی از ما برمی‌آید، کافی است پاسخ دهید.', p_store)
    WHEN p_type IN ('winback', 'reactivation') AND p_step = 1
      THEN format('سلام، نظر شما برای %s مهم است. اگر از خرید قبلی‌تان نکته‌ای دارید، با پاسخ به همین پیام بگویید.', p_store)
    WHEN p_type = 'vip_care'
      THEN format('سلام، از اینکه همراه %s هستید سپاسگزاریم. اگر برای انتخاب یا سفارش بعدی کمکی خواستید، در خدمتیم.', p_store)
    WHEN p_type = 'welcome'
      THEN format('سلام، به جمع مشتریان %s خوش آمدید. اگر برای انتخاب بعدی راهنمایی خواستید، کافی است پاسخ دهید.', p_store)
    -- 0083: the journey's second step; no incentive, no deadline (GR-05)
    WHEN p_type = 'second_purchase'
      THEN format('سلام، امیدواریم از اولین خریدتان از %s راضی باشید. اگر برای خرید بعدی راهنمایی یا پیشنهادی خواستید، کافی است پاسخ دهید.', p_store)
    -- loyalty: p_product carries the tier name; benefits are real, no claim of scarcity
    WHEN p_type = 'loyalty_upgrade' AND p_product IS NOT NULL
      THEN format('سلام، با خریدهای اخیرتان در %s به رده %s باشگاه مشتریان رسیدید. مزایای این رده برای شما فعال است؛ از همراهی‌تان سپاسگزاریم.', p_store, p_product)
    -- referral: {referral_code} is filled per recipient when the message is sent (claim_outbox_batch)
    WHEN p_type = 'referral_invite'
      THEN format('سلام، خوشحالیم که از خرید در %s راضی بوده‌اید. اگر دوستی را معرفی کنید، او با کد {referral_code} در اولین خرید اعتبار خرید هدیه می‌گیرد و پس از خرید او شما هم اعتبار خرید می‌گیرید.', p_store)
    -- 0084: a reminder at the product's replenishment cycle; no number, no deadline, no "running out" (GR-05)
    WHEN p_type = 'replenishment' AND p_product IS NOT NULL
      THEN format('سلام، اگر وقت خرید دوباره %s از %s رسیده، کافی است پاسخ دهید تا برایتان آماده کنیم.', p_product, p_store)
    -- 0086: an unfinished checkout; no number, no deadline, no scarcity (GR-05)
    WHEN p_type = 'abandoned_cart'
      THEN format('سلام، سفارشی که در %s شروع کرده بودید هنوز نهایی نشده است. اگر در پرداخت یا انتخاب کمکی لازم دارید، کافی است پاسخ دهید.', p_store)
    -- 0087: someone asked about a product; only true facts (it is in stock now), no number, no deadline (GR-05)
    WHEN p_type = 'back_in_stock' AND p_product IS NOT NULL
      THEN format('سلام، %s که در %s سراغش را گرفته بودید اکنون موجود است. اگر خواستید، کافی است پاسخ دهید تا برایتان کنار بگذاریم.', p_product, p_store)
    WHEN p_type = 'inquiry_followup' AND p_product IS NOT NULL
      THEN format('سلام، ممنون که درباره %s از %s پرسیدید. اگر سؤال دیگری دارید یا خواستید برایتان کنار بگذاریم، کافی است پاسخ دهید.', p_product, p_store)
    -- 0102: a birthday greeting; no gift, no offer, no deadline (GR-05, GR-06)
    WHEN p_type = 'birthday'
      THEN format('سلام، تولدتان مبارک! همه ما در %s برایتان سالی پر از شادی و سلامتی آرزو می‌کنیم.', p_store)
    -- 0100: the post-purchase question; the link (opinion or opt-out) follows on its own line
    WHEN p_type = 'feedback'
      THEN format('سلام، از خرید شما از %s سپاسگزاریم. اگر فرصت دارید، با یک کلیک بگویید چقدر راضی بودید.', p_store)
    WHEN p_type = 'cross_sell' AND p_product IS NOT NULL
      THEN format('سلام، %s در %s موجود است و کنار خرید قبلی‌تان کاربرد دارد. اگر خواستید، برایتان کنار می‌گذاریم.', p_product, p_store)
  END
$function$;

DROP FUNCTION public.hub_referrals(boolean), public.hub_decide(uuid,boolean), app.hub_invite(uuid,date,uuid);
ALTER TABLE public.storefront_requests DROP COLUMN hub_page;
DROP TABLE public.hub_deals,public.hub_directory,public.hub_contacts,public.hub_pages,public.hub_rules;
