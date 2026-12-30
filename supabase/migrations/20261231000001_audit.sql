-- +migrate Up
ALTER TABLE public.inquiries ADD COLUMN entry_key uuid, ADD COLUMN intake jsonb,
 ADD COLUMN contact_label text, ADD COLUMN requested_on date;
CREATE UNIQUE INDEX inquiry_entry ON public.inquiries(seller_id,entry_key) WHERE entry_key IS NOT NULL;
UPDATE public.customers SET code='INQ-'||replace(gen_random_uuid()::text,'-','') WHERE code ~ '^INQ-09[0-9]{9}$';
INSERT INTO public.messaging_settings(seller_id,messaging_enabled)
 SELECT id,false FROM public.sellers ON CONFLICT(seller_id) DO NOTHING;
CREATE TABLE public.renewal_requests(
 seller_id uuid PRIMARY KEY REFERENCES public.sellers(id) ON DELETE CASCADE,
 requested_at timestamptz NOT NULL DEFAULT now(),months int NOT NULL CHECK(months IN (3,6,12)));
ALTER TABLE public.renewal_requests ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER renewal_guard BEFORE INSERT OR UPDATE OR DELETE ON public.renewal_requests FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE POLICY renewal_read ON public.renewal_requests FOR SELECT TO authenticated USING
 (app.is_operator() OR (seller_id=app.current_seller_id() AND app.current_seller_role()='owner'));
CREATE POLICY renewal_open ON public.renewal_requests FOR INSERT TO authenticated WITH CHECK
 (seller_id=app.current_seller_id() AND app.current_seller_role()='owner');
GRANT SELECT,INSERT(seller_id,months) ON public.renewal_requests TO authenticated;
ALTER POLICY reviews_scope ON public.coach_reviews USING(
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND
 (app.claimed_membership_role()='owner' OR (app.shop_guide() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND NOT(m.support_blocks && ARRAY['finance','goal','reports','sales'])))));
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
  -- Keep the operator identity but scope the tenant-enforcing insert to the NEW shop.
  DECLARE prev text:=current_setting('request.jwt.claim',true); target uuid;
  BEGIN
  PERFORM set_config('request.jwt.claim',(app.current_claims()||jsonb_build_object('seller_id',v_seller))::text,true);
  INSERT INTO public.messaging_settings(seller_id,messaging_enabled) VALUES(v_seller,false) RETURNING seller_id INTO target;
  PERFORM set_config('request.jwt.claim',coalesce(prev,''),true);
  IF target IS DISTINCT FROM v_seller THEN RAISE EXCEPTION 'تنظیمات فروشگاه ساخته نشد'; END IF;
  END;
  IF v_term IS NOT NULL THEN PERFORM public.operator_apply_term(v_seller,v_term,NULL); END IF;
  PERFORM app.audit_append(v_seller, 'store.created_by_operator', 'seller', v_seller, NULL,
    jsonb_build_object('billing', v_billing, 'trial_days', v_days, 'industry', v_industry, 'support', v_sup IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.create', jsonb_build_object('seller_id', v_seller, 'name', v_name, 'billing', v_billing, 'trial_days', v_days, 'industry', v_industry));
  RETURN jsonb_build_object('seller_id', v_seller, 'created', true, 'owner_login', coalesce(v_phone, v_email));
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'عددها نامعتبر است.' USING ERRCODE = '22023';
END
$function$;

CREATE OR REPLACE FUNCTION public.operator_apply_term(p_seller uuid,p_months integer,p_expected timestamptz)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE previous_end timestamptz; new_end timestamptz;
BEGIN
 IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر اپ می‌تواند اشتراک را ثبت کند.' USING ERRCODE='42501'; END IF;
 IF p_months IS NULL OR p_months NOT IN (3,6,12) THEN RAISE EXCEPTION 'مدت اشتراک نامعتبر است.' USING ERRCODE='22023'; END IF;
 PERFORM 1 FROM public.sellers WHERE id=p_seller AND status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال پیدا نشد.' USING ERRCODE='22023'; END IF;
 IF NOT EXISTS(SELECT FROM public.seller_members m JOIN public.local_users u ON u.id=m.user_id
   WHERE m.seller_id=p_seller AND m.role='support' AND m.status='active' AND u.disabled_at IS NULL FOR SHARE OF m,u)
 THEN RAISE EXCEPTION 'ابتدا مربی فعال فروشگاه را تعیین کنید.' USING ERRCODE='22023'; END IF;
 DELETE FROM public.renewal_requests WHERE seller_id=p_seller;
 SELECT greatest(trial_ends_at,paid_until) INTO previous_end FROM public.subscriptions WHERE seller_id=p_seller FOR UPDATE;
 IF previous_end IS DISTINCT FROM p_expected THEN
   RAISE EXCEPTION 'وضعیت اشتراک تغییر کرده است. صفحه را تازه کنید و تاریخ پایان را بررسی کنید.' USING ERRCODE='22023';
 END IF;
 new_end:=((greatest(now(),previous_end) AT TIME ZONE 'Asia/Tehran')+make_interval(months=>p_months)) AT TIME ZONE 'Asia/Tehran';
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at,paid_until,term_months,term_periods)
 VALUES(p_seller,'standard',now(),new_end,p_months,ARRAY[tstzrange(greatest(now(),previous_end),new_end,'[)')])
 ON CONFLICT(seller_id) DO UPDATE SET paid_until=new_end,term_months=p_months,
   term_periods=public.subscriptions.term_periods || excluded.term_periods,plan_key='standard',updated_at=now();
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(app.current_user_id(),'store.term',
   jsonb_build_object('seller_id',p_seller,'months',p_months,'starts_at',greatest(now(),previous_end),'previous_end',previous_end,'ends_at',new_end));
 IF nullif(current_setting('app.term_fee',true),'') IS NOT NULL THEN
   INSERT INTO public.store_term_costs(seller_id,starts,ends,fee)
   VALUES(p_seller,greatest(now(),previous_end),new_end,current_setting('app.term_fee')::bigint);
 END IF;
 RETURN new_end;
END $$;

CREATE OR REPLACE FUNCTION app.review_live(person uuid,authority text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT authority=app.review_authority() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id()
 AND m.role=authority AND m.user_id=person AND m.status='active' AND (authority='owner' OR (m.support_data AND NOT (m.support_blocks && ARRAY['tasks','assistant']) AND
 NOT (m.support_blocks && ARRAY['customers','marketing','products','settings','finance','goal','reports','sales']))))
$$;

CREATE OR REPLACE FUNCTION public.pos_sale(secret uuid, p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); primary_phone text; d uuid; r jsonb; inv uuid; cashier uuid:=(app.current_claims()->>'sub')::uuid;
BEGIN
 IF coalesce(app.current_seller_role(),'') NOT IN ('owner','staff') OR cashier IS NULL THEN RAISE EXCEPTION 'ورود صندوق‌دار لازم است.'; END IF;
 SELECT id INTO d FROM app.pos_devices WHERE credential=secret AND active AND seller_id=sid FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'این دستگاه برای فروشگاه فعال نیست.'; END IF;
 IF p->>'captured_at' IS NOT NULL THEN
  IF (p->>'captured_at')::timestamptz > now()+interval '5 minutes' THEN RAISE EXCEPTION 'ساعت ثبت فروش در آینده است.'; END IF;
  p:=p||jsonb_build_object('date',((p->>'captured_at')::timestamptz AT TIME ZONE app.business_tz())::date);
 END IF;
 SELECT c.phone_norm INTO primary_phone FROM app.pos_customer_phones a JOIN public.customers c ON c.id=a.customer_id AND c.seller_id=sid
 WHERE a.seller_id=sid AND a.phone=app.normalize_phone(p->>'phone') AND c.erased_at IS NULL;
 IF primary_phone IS NOT NULL THEN p:=p||jsonb_build_object('phone',primary_phone); END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text||app.normalize_phone(p->>'phone'),0));
 IF p->>'captured_at' IS NOT NULL AND EXISTS(SELECT 1 FROM public.customers c WHERE c.seller_id=sid AND c.erased_at IS NULL AND c.phone_norm=app.normalize_phone(p->>'phone')
 AND nullif(trim(concat_ws(' ',c.first_name,c.last_name)),'') IS NOT NULL AND trim(concat_ws(' ',c.first_name,c.last_name))<>trim(p->>'name')) THEN
 RAISE EXCEPTION 'نام و شماره با پرونده فعلی مشتری تطابق ندارد.'; END IF;
 IF (SELECT count(*) FROM public.customers WHERE seller_id=sid AND phone_norm=app.normalize_phone(p->>'phone') AND erased_at IS NULL)>1 THEN RAISE EXCEPTION 'شماره چند پرونده دارد و باید بررسی شود.'; END IF;
 IF nullif(btrim(p->>'phone'),'') IS NULL AND p->>'pay' IN ('cash','bank','pos')
   AND nullif(btrim(p->>'name'),'') IS NULL AND p->>'birthday_token' IS NULL
   AND NOT coalesce((p->>'consent_sms')::boolean,false) THEN NULL;
 ELSIF app.normalize_phone(p->>'phone') IS NULL OR (nullif(trim(p->>'name'),'') IS NULL AND NOT EXISTS(
 SELECT 1 FROM public.customers WHERE seller_id=sid AND erased_at IS NULL AND phone_norm=app.normalize_phone(p->>'phone')
 AND coalesce(nullif(trim(first_name),''),nullif(trim(last_name),'')) IS NOT NULL)) THEN RAISE EXCEPTION 'نام و شماره مشتری را تکمیل کنید.'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text || ':' || (p->>'idempotency_key'),0));
 IF p->>'birthday_token' IS NOT NULL THEN r:=public.birthday_sale(p,(p->>'birthday_token')::uuid);
 ELSE r:=public.quick_sale(p); END IF;
 inv:=(r->>'invoice_id')::uuid;
 IF coalesce((r->>'reused')::boolean,false) THEN
   IF NOT EXISTS(SELECT 1 FROM app.pos_sales WHERE invoice_id=inv AND seller_id=sid AND device_id=d AND cashier_id=cashier) THEN
     RAISE EXCEPTION 'این فاکتور پیش‌تر در مسیر دیگری ثبت شده است.'; END IF;
 ELSE
   IF p->>'expected_total' IS NOT NULL AND (r->>'total')::numeric IS DISTINCT FROM (p->>'expected_total')::numeric THEN RAISE EXCEPTION 'مبلغ نهایی با ثبت گوشی متفاوت است؛ فاکتور نیاز به بررسی دارد.'; END IF;
   INSERT INTO app.pos_sales(invoice_id,seller_id,device_id,cashier_id,captured_at) VALUES(inv,sid,d,cashier,coalesce((p->>'captured_at')::timestamptz,now()));
 END IF;
 RETURN r;
END $$;

CREATE OR REPLACE FUNCTION public.record_inquiry(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  v_channel text := p ->> 'channel';
  v_product uuid;
  v_text    text := nullif(btrim(coalesce(p ->> 'product_text', '')), '');
  v_phone   text := app.normalize_phone(p ->> 'phone');
  v_handle  text := nullif(lower(ltrim(btrim(coalesce(p ->> 'handle', '')), '@')), '');
  v_name    text := nullif(btrim(coalesce(p ->> 'name', '')), '');
  v_cust    uuid;
  v_created boolean := false;
  v_stock   boolean;
  v_consent text := 'none';
  v_id      uuid;
  v_key uuid := nullif(p->>'entry_key','')::uuid;
  v_again public.inquiries%ROWTYPE;
BEGIN
  IF v_key IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text||v_key::text,34));
    SELECT * INTO v_again FROM public.inquiries WHERE seller_id=v_seller AND entry_key=v_key;
    IF FOUND THEN RETURN jsonb_build_object('inquiry_id',v_again.id,'customer_id',v_again.customer_id,'customer_created',false,'consent',v_again.consent_request,'in_stock',v_again.in_stock); END IF;
  END IF;
  IF v_channel IS NULL OR v_channel NOT IN ('in_store', 'instagram_dm', 'phone', 'website', 'other') THEN
    RAISE EXCEPTION 'unknown channel' USING ERRCODE = '22023';
  END IF;
  IF nullif(p ->> 'product_id', '') IS NOT NULL THEN
    SELECT id INTO v_product FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
    IF v_product IS NULL THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = '22023'; END IF;
  ELSIF v_text IS NULL THEN
    RAISE EXCEPTION 'which product was asked about?' USING ERRCODE = '22023';
  END IF;
  IF btrim(coalesce(p ->> 'phone', '')) <> '' AND v_phone IS NULL THEN
    RAISE EXCEPTION 'not a mobile number' USING ERRCODE = '22023';
  END IF;
  IF v_handle IS NOT NULL AND v_handle !~ '^[a-z0-9._]{1,30}$' THEN
    RAISE EXCEPTION 'not an Instagram username' USING ERRCODE = '22023';
  END IF;
  IF length(v_name) > 80 THEN RAISE EXCEPTION 'name too long' USING ERRCODE = '22023'; END IF;

  IF v_phone IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(v_seller::text||v_phone,0));
    SELECT id INTO v_cust FROM public.customers
     WHERE seller_id = v_seller AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
    IF v_cust IS NULL THEN
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel)
      VALUES (v_seller, 'INQ-' || replace(gen_random_uuid()::text,'-',''), v_name, '0' || substr(v_phone, 4),
              CASE WHEN p->>'source' LIKE '%اینستاگرام%' THEN 'instagram'
              WHEN p->>'source' LIKE '%سایت%' THEN 'direct' ELSE CASE v_channel WHEN 'in_store' THEN 'offline' WHEN 'phone' THEN 'offline' WHEN 'instagram_dm' THEN 'instagram'
                             WHEN 'website' THEN 'direct' ELSE 'other' END END)
      ON CONFLICT (seller_id, code) DO NOTHING
      RETURNING id INTO v_cust;
      v_created := v_cust IS NOT NULL;
      IF v_cust IS NULL THEN
        SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm=v_phone AND erased_at IS NULL;
      END IF;
    END IF;
  END IF;

  IF v_product IS NOT NULL THEN
    v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = v_product), 0) > 0;
  END IF;

  INSERT INTO public.inquiries (seller_id, customer_id, contact_handle, channel, product_id, product_text, asked, quoted_price,
                                in_stock, outcome, note, status, created_by,entry_key,contact_label,requested_on,intake)
  VALUES (v_seller, v_cust, v_handle, v_channel, v_product, CASE WHEN v_product IS NULL THEN left(v_text, 120) END,
          coalesce(nullif(p ->> 'asked', ''), 'availability'), app.parse_amount(p ->> 'quoted_price'), v_stock,
          coalesce(nullif(p ->> 'outcome', ''), 'thinking'), left(nullif(btrim(coalesce(p ->> 'note', '')), ''), 200),
          CASE WHEN p ->> 'outcome' = 'bought' THEN 'converted' ELSE 'open' END, app.current_user_id(),v_key,CASE WHEN v_phone IS NULL THEN v_name END,nullif(p->>'requested_on','')::date,
          jsonb_strip_nulls(jsonb_build_object('need',left(p->>'need',100),'barrier',left(p->>'barrier',100),
          'payment',left(p->>'payment',80),'capacity',left(p->>'capacity',50),'timing',left(p->>'timing',32),
          'source',left(p->>'source',100),'assignee',left(p->>'assignee',32))))
  RETURNING id INTO v_id;

  IF coalesce((p ->> 'sms_permission')::boolean, false) AND v_cust IS NOT NULL THEN
    IF app.current_seller_role() = 'owner' THEN
      BEGIN
        PERFORM public.set_channel_consent(v_cust, 'sms', true, format('اجازه شفاهی در استعلام %s', v_id));
        v_consent := 'confirmed';
      EXCEPTION WHEN sqlstate 'P0002' THEN v_consent := 'declined';     -- archived for marketing: never re-granted here
      END;
    ELSE
      v_consent := 'pending';
    END IF;
    UPDATE public.inquiries SET consent_request = v_consent WHERE seller_id = v_seller AND id = v_id;
  END IF;
  RETURN jsonb_build_object('inquiry_id', v_id, 'customer_id', v_cust, 'customer_created', v_created, 'consent', v_consent, 'in_stock', v_stock);
END
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
  v_model jsonb;
BEGIN
  v_model := app.growth_model(p_as_of);
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, a.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  UPDATE public.inquiries iq SET status = 'converted', converted_invoice_id = b.inv,
         bought_asked_product = EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = b.inv
                                          AND it.product_id = iq.product_id)
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.created_at
                          AND i.purchased_at < greatest(o.created_at + interval '14 days',
                          (select app.day_start(least((o.created_at at time zone app.business_tz())::date+400,greatest(h.due,h.decision_on)+15))
                          from public.hub_contacts h where h.inquiry_id=o.id and h.seller_id=v_seller and h.stage<>'lost' and greatest(h.due,h.decision_on) is not null)) AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.inquiries o WHERE o.seller_id = v_seller AND o.status = 'open' AND o.customer_id IS NOT NULL) b
   WHERE iq.seller_id = v_seller AND iq.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND (requested_on IS NULL OR requested_on+14<p_as_of) AND created_at < app.day_start(p_as_of) - interval '30 days'
   AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=inquiries.id AND h.stage<>'lost'
    AND greatest(h.due,h.decision_on)+14>=p_as_of AND inquiries.created_at>=app.day_start(p_as_of-400));
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL, contact_label=NULL,intake=NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL OR iq.contact_label IS NOT NULL OR iq.intake IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=iq.id
        AND (h.stage='lost' OR h.due>p_as_of OR h.barrier IN ('time','budget','payment','trust','consult')))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1,
             coalesce(psb.band, 'unknown') AS ps_band
      FROM public.inquiries iq
      -- 0143 margin guardrail: a price-insensitive customer gets no discount offer
      LEFT JOIN public.price_sensitivity(p_as_of) psb ON psb.customer_id = iq.customer_id
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             WHEN b.ps_band = 'low' THEN 'این مشتری به قیمت حساس نیست؛ تخفیف سود را کم می‌کند و پیشنهاد تخفیف فرستاده نمی‌شود. پیگیری بدون تخفیف و معرفی کالای مکمل کافی است.'
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.ps_band = 'low' THEN 'price_sensitivity_low' WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object('price_sensitivity', jsonb_build_object('band', b.ps_band,
            'rule', 'no automated discount for a price-insensitive customer (0143, GR-06); the follow-up without discount still goes'),
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN NULL WHEN b.ps_band = 'low' THEN 'no action: price_sensitivity_low' ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id)
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
       AND (r.segment IN ('At Risk','Churned') OR (r.lifetime_orders=1 AND r.segment NOT IN ('New','VIP'))) THEN NULL
      WHEN NOT (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
        AND r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1 OR (p.ps_band = 'low' AND p.step <= 3)) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE CASE WHEN sh.step >= 2 AND sh.ps_band = 'low'
                      THEN 'پیام ارزش‌افزوده بدون تخفیف (مشتری به قیمت حساس نیست): خدمت ویژه، خبر کالای تازه یا کالای مکمل خرید قبلی.'
                      ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable,
          'margin_guardrail', CASE WHEN sh.ps_band = 'low' THEN 'price-insensitive: no discount or credit; a value-add message instead (0143)' END) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, lb.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*, x.id AS sale, x.purchased_at<i.created_at+interval '14 days' AS conv,
      i.created_at+interval '14 days' <= app.day_start(p_as_of) mature,
      EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=x.id AND it.product_id=i.product_id) exact_item
    FROM public.inquiries i
    LEFT JOIN LATERAL (
     SELECT v.id,v.purchased_at FROM public.v_valid_invoices v
     WHERE v.seller_id=i.seller_id AND v.customer_id=i.customer_id AND v.status='completed'
       AND v.purchased_at>=i.created_at AND v.purchased_at<app.day_start(p_as_of)
       AND (v.purchased_at<i.created_at+interval '14 days' OR v.id=i.converted_invoice_id)
     ORDER BY v.purchased_at,v.id LIMIT 1
    ) x ON true
    WHERE i.created_at >= app.day_start(p_as_of - p_days) AND i.created_at < app.day_start(p_as_of)
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(*)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q WHERE mature GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(*)::int, count(*) FILTER (WHERE conv)::int FROM q WHERE mature GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.mature AND q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv AND mature),
    'eligible',(SELECT count(*) FROM q WHERE mature),
    'buyers',(SELECT count(distinct customer_id) FROM q WHERE conv AND mature),
    'orders',(SELECT count(distinct sale) FROM q WHERE conv AND mature),
    'same_item',(SELECT count(*) FROM q WHERE conv AND mature AND exact_item),
    'alternative',(SELECT count(*) FROM q WHERE conv AND mature AND product_id IS NOT NULL AND NOT exact_item),
    'late',(SELECT count(*) FROM q WHERE sale IS NOT NULL AND NOT conv),
    'declared',(SELECT count(*) FROM q WHERE outcome='bought' AND sale IS NULL),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / n, 4), 'lo', round(app.wilson_lo(x, n), 4), 'hi', round(app.wilson_hi(x, n), 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a valid completed invoice of the person within 14 days after a mature inquiry; '
            'lost demand = asked while out of stock')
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
  IF v_phone IS NULL AND EXISTS(SELECT FROM public.subscriptions WHERE seller_id=p_seller AND paid_until>now()) THEN
    RAISE EXCEPTION 'ابتدا مربی جایگزین را مشخص کنید.' USING ERRCODE='22023';
  END IF;
  v_user := app.operator_support_member(p_seller, v_phone);
  PERFORM app.audit_append(p_seller, 'store.support_set_by_operator', 'seller', p_seller, NULL, jsonb_build_object('support', v_user IS NOT NULL));
  INSERT INTO public.operator_audit (user_id, action, detail)
  VALUES (app.current_user_id(), 'store.support', jsonb_build_object('seller_id', p_seller, 'removed', v_user IS NULL));
END
$function$;

CREATE OR REPLACE FUNCTION app.check_review() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
DECLARE who text:=app.claimed_membership_role(); actor uuid:=app.current_user_id();
BEGIN
 IF TG_OP='UPDATE' THEN
  NEW.version:=OLD.version+1;
  IF NEW.kind='profile' THEN
   IF who='support' AND ((OLD.body->>'noContact'='true' AND NEW.body->>'noContact' IS DISTINCT FROM 'true')
   OR (OLD.body->>'noDiscount'='true' AND NEW.body->>'noDiscount' IS DISTINCT FROM 'true')
   OR (nullif(OLD.body->>'budget','') IS NOT NULL AND (nullif(NEW.body->>'budget','') IS NULL OR (NEW.body->>'budget')::numeric>(OLD.body->>'budget')::numeric))) THEN RAISE EXCEPTION 'افزایش سقف هزینه و برداشتن محدودیت فقط با مالک است.' USING ERRCODE='42501'; END IF;
  ELSIF NEW.state='pending' AND OLD.state NOT IN ('done','cancelled') THEN
    NEW.authority:=NULL;NEW.reviewer:=NULL;NEW.decided:=NULL;
  ELSIF NEW.state='cancelled' AND OLD.state NOT IN ('done','cancelled') THEN NULL;
  ELSIF OLD.state='consent' AND NEW.state='ready' AND who='owner' AND NEW.body=OLD.body AND app.review_live(OLD.reviewer,OLD.authority) THEN NULL;
  ELSIF OLD.state='ready' AND NEW.state='done' AND who='owner' AND NEW.kind='plan' AND NEW.body-'result'=OLD.body-'result'
    AND length(btrim(NEW.body#>>'{result,note}'))>0 THEN NULL;
  ELSIF OLD.state IN ('pending','info') AND NEW.state IN ('ready','rejected','info','consent') AND app.review_live(actor,who) THEN
    IF NEW.state IN ('rejected','info') AND coalesce(length(btrim(NEW.body->>'note')),0)=0 THEN RAISE EXCEPTION 'دلیل تصمیم را ثبت کنید.'; END IF;
    IF NEW.state IN ('ready','consent') AND NEW.kind='plan' AND who='support' AND NEW.state='ready' AND
     (NEW.body->>'risk' IS DISTINCT FROM 'observe' OR NEW.body->>'cost' IS DISTINCT FROM '0') THEN RAISE EXCEPTION 'مجوز مالک لازم است.'; END IF;
    NEW.reviewer:=actor;NEW.authority:=who;NEW.decided:=now();
  ELSE RAISE EXCEPTION 'این تصمیم مجاز نیست.' USING ERRCODE='42501'; END IF;
 END IF;
 NEW.modified:=clock_timestamp();
 NEW.history:=NEW.history||jsonb_build_object('actor',actor,'role',who,'at',NEW.modified,'state',NEW.state,'note',NEW.body->>'note','action',NEW.body->>'action','version',NEW.version,
 'snapshot',CASE WHEN NEW.kind='plan' THEN jsonb_build_object('issue',NEW.body->>'issue','person',NEW.body->>'person','end',NEW.body->>'end','result',NEW.body->'result') END);
 RETURN NEW;
END $$;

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
 'coaches',coalesce((SELECT jsonb_agg(jsonb_build_object('id',m.user_id,'name',coalesce(t.label,nullif(m.display_name,''),'مربی فروشگاه · برای تأیید نام با سرپرست تماس بگیرید'))) FROM public.seller_members m
 LEFT JOIN app.kimia_team t ON t.user_id=m.user_id WHERE m.seller_id=sid AND m.role='support' AND app.growth_eligible(sid,m.user_id)), '[]'),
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

CREATE OR REPLACE FUNCTION app.check_review() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
DECLARE who text:=app.claimed_membership_role(); actor uuid:=app.current_user_id();
BEGIN
 IF TG_OP='UPDATE' THEN
  NEW.version:=OLD.version+1;
  IF NEW.kind='profile' THEN
   IF who='support' AND ((OLD.body->>'noContact'='true' AND NEW.body->>'noContact' IS DISTINCT FROM 'true')
   OR (OLD.body->>'noDiscount'='true' AND NEW.body->>'noDiscount' IS DISTINCT FROM 'true')
   OR (nullif(OLD.body->>'budget','') IS NOT NULL AND (nullif(NEW.body->>'budget','') IS NULL OR (NEW.body->>'budget')::numeric>(OLD.body->>'budget')::numeric))) THEN RAISE EXCEPTION 'افزایش سقف هزینه و برداشتن محدودیت فقط با مالک است.' USING ERRCODE='42501'; END IF;
  ELSIF NEW.state='pending' AND OLD.state NOT IN ('done','cancelled') THEN
    NEW.authority:=NULL;NEW.reviewer:=NULL;NEW.decided:=NULL;
  ELSIF NEW.state='cancelled' AND OLD.state NOT IN ('done','cancelled') THEN NULL;
  ELSIF OLD.state='consent' AND NEW.state='ready' AND who='owner' AND NEW.body=OLD.body AND app.review_live(OLD.reviewer,OLD.authority) THEN NULL;
  ELSIF OLD.state='ready' AND NEW.state='done' AND who='owner' AND NEW.kind='plan' AND NEW.body-'result'=OLD.body-'result'
    AND length(btrim(NEW.body#>>'{result,note}'))>0 THEN NULL;
  ELSIF OLD.state IN ('pending','info') AND NEW.state IN ('ready','rejected','info','consent') AND app.review_live(actor,who) THEN
    IF NEW.state IN ('rejected','info') AND coalesce(length(btrim(NEW.body->>'note')),0)=0 THEN RAISE EXCEPTION 'دلیل تصمیم را ثبت کنید.'; END IF;
    IF NEW.state IN ('ready','consent') AND NEW.kind='plan' AND who='support' AND NEW.state='ready' AND
     (NEW.body->>'risk' IS DISTINCT FROM 'observe' OR NEW.body->>'cost' IS DISTINCT FROM '0') THEN RAISE EXCEPTION 'مجوز مالک لازم است.'; END IF;
    NEW.reviewer:=actor;NEW.authority:=who;NEW.decided:=now();
  ELSE RAISE EXCEPTION 'این تصمیم مجاز نیست.' USING ERRCODE='42501'; END IF;
 END IF;
 NEW.modified:=clock_timestamp();
 NEW.history:=NEW.history||jsonb_build_object('actor',actor,'role',who,'at',NEW.modified,'state',NEW.state,'note',NEW.body->>'note','action',NEW.body->>'action','version',NEW.version);
 RETURN NEW;
END $$;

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

CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*, i.status = 'converted' AS conv
    FROM public.inquiries i
    WHERE i.created_at >= app.day_start(p_as_of - p_days) AND i.created_at < app.day_start(p_as_of)
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(*)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(*)::int, count(*) FILTER (WHERE conv)::int FROM q GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / n, 4), 'lo', round(app.wilson_lo(x, n), 4), 'hi', round(app.wilson_hi(x, n), 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a valid completed invoice of the person within 14 days of the inquiry, or recorded as bought; '
            'lost demand = asked while out of stock')
$function$;

CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_gap     jsonb;  v_upl_on jsonb;  v_upl_rp jsonb;  v_upl_cr jsonb;  v_upl_iq jsonb;  v_off_d numeric;  v_off_p0 jsonb;
  v_expired integer;  v_new integer := 0;  v_n integer;
  v_model jsonb;
BEGIN
  v_model := app.growth_model(p_as_of);
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)), (app.suggestion_message('second_purchase', 0, st.name)), (app.suggestion_message('abandoned_cart', 0, st.name)),
                      (app.suggestion_message('back_in_stock', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('inquiry_followup', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.suggestion_message('replenishment', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);
  -- 0083 first -> second purchase journey: this store's typical gap; the reminder's uplift is learnt from measured
  -- onboarding campaigns (welcome and reminder), else the configured unproven message uplift
  v_gap := app.second_purchase_gap(v_seller, p_as_of);
  v_upl_on := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'onboarding', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0084: replenishment reminders learn from measured replenishment campaigns, else the unproven default
  v_upl_rp := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'replenishment', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0086: cart reminders learn from measured cart_recovery campaigns, else the unproven default
  v_upl_cr := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'cart_recovery', coalesce(s.unproven_message_uplift_pp, 2)), 7);
  -- 0087: inquiry messages learn from measured inquiry_conversion campaigns, else the unproven default
  v_upl_iq := app.uplift_for_window(app.message_uplift_evidence(v_seller, 'inquiry_conversion', coalesce(s.unproven_message_uplift_pp, 2)), 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- abandoned checkouts (0086) ---------------------------------------------
  -- first the state: recovered when the customer bought after starting it (within 7 days), expired after 7 days;
  -- rows older than 60 days are deleted (no buyer data is kept longer than needed)
  UPDATE public.abandoned_checkouts a SET status = 'recovered', recovered_invoice_id = b.inv
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.started_at AND i.purchased_at < o.started_at + interval '7 days'
                          AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.abandoned_checkouts o WHERE o.seller_id = v_seller AND o.status = 'open') b
   WHERE a.seller_id = v_seller AND a.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.abandoned_checkouts SET status = 'expired'
   WHERE seller_id = v_seller AND status = 'open' AND started_at < app.day_start(p_as_of) - interval '7 days';
  DELETE FROM public.abandoned_checkouts WHERE seller_id = v_seller AND started_at < app.day_start(p_as_of) - interval '60 days';

  -- a reminder the morning after: started in the 3 days before as_of, still open, every item active and in stock (the
  -- message says the order can still be finished), the customer contactable and without another open SMS suggestion;
  -- once per checkout; no incentive; only with expected Δ net profit > 0 (uplift x the cart's margin - message cost)
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT a.*,
           (SELECT bool_and(pr.is_active AND coalesce(st.on_hand, 0) >= (e ->> 'quantity')::int)
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid
              LEFT JOIN stock st ON st.product_id = pr.id) AS available,
           (SELECT count(*) FROM jsonb_array_elements(a.items) e) AS n_items,
           (SELECT sum((e ->> 'quantity')::int * ((e ->> 'unit_price')::numeric - pr.decision_cost))
              FROM jsonb_array_elements(a.items) e
              JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = (e ->> 'product_id')::uuid) AS margin
    FROM public.abandoned_checkouts a
    WHERE a.seller_id = v_seller AND a.status = 'open'
      AND a.started_at >= app.day_start(p_as_of) - interval '3 days' AND a.started_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = a.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, a.customer_id) AND NOT app.is_fatigued(v_seller, a.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, a.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = a.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (   -- one per customer: the latest checkout
    SELECT DISTINCT ON (c.customer_id) c.*,
           round(pp.p * c.total_amount, 0) AS rev, round(pp.p * coalesce(c.margin, 0), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_cr ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.available
    ORDER BY c.customer_id, c.started_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, 'customer',
      CASE WHEN b.np > 0 THEN 'abandoned_cart' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری سبد خرید نیمه‌کاره' ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('سفارشی با %s قلم به ارزش %s تومان شروع شد و %s؛ همه اقلام موجود است. یادآوری بدون مشوق.',
                                    app.fa_number(b.n_items), app.fa_number(b.total_amount),
                                    CASE WHEN b.payment_failed THEN 'پرداختش ناموفق بود' ELSE 'پرداخت نشد' END)
           ELSE 'سود خالص مورد انتظار یادآوری سبد خرید مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'abandoned_checkout' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'checkout', jsonb_build_object('id', b.id, 'source', b.source, 'started_at', b.started_at, 'items', b.n_items,
          'total_amount', b.total_amount, 'margin', b.margin, 'payment_failed', b.payment_failed,
          'rule', 'started in the 3 days before as_of and not paid; every item active and in stock; a known customer with SMS '
                  'consent (never taken from the shop); no other open SMS suggestion; once per checkout'),
        'message_cost', v_cost, 'uplift', v_upl_cr, 'formula', 'uplift x cart margin - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'transparent' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      'abandoned_cart:' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inquiries (0087) ---------------------------------------------------------
  -- converted when the person completes a valid order within 14 days (or was recorded as bought), closed after 30 days;
  -- usernames and notes cleared 90 days after an inquiry is settled, at once for an erased customer
  UPDATE public.inquiries iq SET status = 'converted', converted_invoice_id = b.inv,
         bought_asked_product = EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.seller_id = v_seller AND it.invoice_id = b.inv
                                          AND it.product_id = iq.product_id)
    FROM (SELECT o.id, (SELECT i.id FROM public.v_valid_invoices i WHERE i.seller_id = v_seller AND i.customer_id = o.customer_id
                          AND i.status = 'completed' AND i.purchased_at >= o.created_at - interval '1 hour'
                          AND i.purchased_at < greatest(o.created_at + interval '14 days',
                          (select app.day_start(least((o.created_at at time zone app.business_tz())::date+400,greatest(h.due,h.decision_on)+15))
                          from public.hub_contacts h where h.inquiry_id=o.id and h.seller_id=v_seller and h.stage<>'lost' and greatest(h.due,h.decision_on) is not null)) AND i.purchased_at < app.day_start(p_as_of)
                        ORDER BY i.purchased_at LIMIT 1) AS inv
          FROM public.inquiries o WHERE o.seller_id = v_seller AND o.status = 'open' AND o.customer_id IS NOT NULL) b
   WHERE iq.seller_id = v_seller AND iq.id = b.id AND b.inv IS NOT NULL;
  UPDATE public.inquiries SET status = 'closed'
   WHERE seller_id = v_seller AND status = 'open' AND created_at < app.day_start(p_as_of) - interval '30 days'
   AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=inquiries.id AND h.stage<>'lost'
    AND greatest(h.due,h.decision_on)+14>=p_as_of AND inquiries.created_at>=app.day_start(p_as_of-400));
  UPDATE public.inquiries iq SET contact_handle = NULL, note = NULL
   WHERE iq.seller_id = v_seller AND (iq.contact_handle IS NOT NULL OR iq.note IS NOT NULL)
     AND ((iq.status <> 'open' AND iq.created_at < app.day_start(p_as_of) - interval '90 days')
          OR EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.erased_at IS NOT NULL));

  -- 'back_in_stock': asked while it was out of stock (in the last 60 days), not bought, and now it is active and in
  -- stock; 'inquiry_followup': still thinking 2 to 7 days after asking about an available product (never for "too
  -- expensive": no discount, GR-06). Contactable customers only (consent, holdout, fatigue, no other open SMS
  -- suggestion); once per inquiry; one per customer; only with expected Δ net profit > 0 (uplift x the product's
  -- margin - message cost; uplift from measured 'inquiry_conversion' campaigns, else the unproven default).
  WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  cand AS (
    SELECT iq.*, pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand,
           CASE WHEN (iq.outcome = 'out_of_stock' OR iq.in_stock IS FALSE) AND iq.created_at >= app.day_start(p_as_of) - interval '60 days'
                  THEN 'back_in_stock'
                WHEN iq.status = 'open' AND iq.outcome IN ('thinking', 'other') AND coalesce(iq.in_stock, true)
                     AND iq.created_at >= app.day_start(p_as_of) - interval '7 days' AND iq.created_at < app.day_start(p_as_of) - interval '2 days'
                  THEN 'inquiry_followup' END AS stype
    FROM public.inquiries iq
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
    JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
    WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.customer_id IS NOT NULL AND iq.created_at < app.day_start(p_as_of)
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
      AND NOT EXISTS (SELECT FROM public.hub_contacts h WHERE h.seller_id=v_seller AND h.inquiry_id=iq.id
        AND (h.stage='lost' OR h.due>p_as_of OR h.barrier IN ('time','budget','payment','trust','consult')))
      -- what the person bought since the inquiry is no reason to remind them of it
      AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                       WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                         AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
  ),
  best AS (
    SELECT DISTINCT ON (c.customer_id) c.*, round(pp.p * c.sale_price, 0) AS rev, round(pp.p * (c.sale_price - c.cost_price), 0) - v_cost AS np
    FROM cand c CROSS JOIN LATERAL (SELECT (v_upl_iq ->> 'used_uplift_pp')::numeric / 100 AS p) pp
    WHERE c.stype IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = c.stype || ':' || c.id)
    ORDER BY c.customer_id, (c.stype = 'back_in_stock') DESC, c.created_at DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'customer',
      CASE WHEN b.np > 0 THEN b.stype ELSE 'no_action' END,
      CASE WHEN b.np <= 0 THEN 'بدون اقدام'
           WHEN b.stype = 'back_in_stock' THEN 'خبر موجود شدن: ' || b.product_name ELSE 'پیگیری استعلام: ' || b.product_name END,
      CASE WHEN b.np <= 0 THEN 'سود خالص مورد انتظار پیگیری این استعلام مثبت نیست.'
           WHEN b.stype = 'back_in_stock' THEN format('%s روز پیش سراغ این کالا را گرفت و موجود نبود؛ اکنون %s عدد موجود است. پیام بدون مشوق.',
                                                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(b.on_hand))
           ELSE format('%s روز پیش درباره این کالا پرسید و هنوز نخریده است؛ یک پیام تشکر و راهنما بدون مشوق.',
                       app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date)) END,
      CASE WHEN b.np <= 0 THEN 'expected_net_profit_not_positive' WHEN b.stype = 'back_in_stock' THEN 'inquiry_back_in_stock' ELSE 'inquiry_open' END,
      jsonb_build_object(
        'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
          'in_stock_then', b.in_stock, 'on_hand_now', b.on_hand, 'quoted_price', b.quoted_price,
          'rule', 'back_in_stock: asked while out of stock within 60 days, in stock now; follow-up: still thinking 2-7 days later; '
                  'never for too expensive; consent required; once per inquiry'),
        'unit_profit', b.sale_price - b.cost_price, 'message_cost', v_cost, 'uplift', v_upl_iq,
        'formula', 'uplift x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      b.stype || ':' || b.id, v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- 0088 the owner's discount offer: N days (setting) after asking about an available product, still not bought,
  -- any outcome but 'bought'; contactable, no other open SMS suggestion, once per inquiry. GR-06: the depth is the
  -- owner's, but it is offered only when the expected Δ net profit is positive with organic buyers taking it too:
  --   p0 = inquiry_organic_p0, p1 = min(1, p0 + measured discount uplift), price P, cost C, depth d
  --   Δ = p1·(P·(1−d) − C) − p0·(P − C) − message cost
  -- otherwise an explicit no action that shows the numbers. GR-07: always waits for the owner's approval.
  IF coalesce(s.inquiry_offer_enabled, false) AND s.inquiry_offer_discount_pct IS NOT NULL THEN
    v_off_d := least(s.inquiry_offer_discount_pct, coalesce(s.max_discount_pct, 30)) / 100;
    v_off_p0 := app.inquiry_organic_p0(v_seller, p_as_of, s.inquiry_offer_after_days);
    WITH stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
    cand AS (
      SELECT iq.*, pr.name AS product_name, pr.sale_price AS price, pr.decision_cost AS cost, st.on_hand,
             (v_off_p0 ->> 'p0')::numeric AS p0,
             least(1, (v_off_p0 ->> 'p0')::numeric + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1,
             coalesce(psb.band, 'unknown') AS ps_band
      FROM public.inquiries iq
      -- 0143 margin guardrail: a price-insensitive customer gets no discount offer
      LEFT JOIN public.price_sensitivity(p_as_of) psb ON psb.customer_id = iq.customer_id
      JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = iq.product_id AND pr.is_active AND pr.sale_price > pr.decision_cost
      JOIN stock st ON st.product_id = iq.product_id AND st.on_hand > 0
      WHERE iq.seller_id = v_seller AND iq.status <> 'converted' AND iq.outcome <> 'bought' AND iq.customer_id IS NOT NULL
        AND iq.created_at < app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days)
        AND iq.created_at >= app.day_start(p_as_of) - make_interval(days => s.inquiry_offer_after_days + 7)
        AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = iq.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
        AND NOT app.in_global_holdout(v_seller, iq.customer_id) AND NOT app.is_fatigued(v_seller, iq.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, iq.customer_id)
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = iq.customer_id
                          AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
        AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions d WHERE d.seller_id = v_seller AND d.idempotency_key = 'inquiry_offer:' || iq.id)
        AND NOT EXISTS (SELECT 1 FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
                         WHERE i.seller_id = v_seller AND i.customer_id = iq.customer_id AND i.status = 'completed'
                           AND i.purchased_at >= iq.created_at AND it.product_id = iq.product_id)
    ),
    best AS (
      SELECT DISTINCT ON (c.customer_id) c.*,
             round(c.p1 * c.price * (1 - v_off_d) - c.p0 * c.price, 0) AS rev,
             round(c.p1 * c.price * v_off_d, 0) + v_cost AS cost_total,
             round(c.p1 * (c.price * (1 - v_off_d) - c.cost) - c.p0 * (c.price - c.cost), 0) - v_cost AS np
      FROM cand c ORDER BY c.customer_id, c.created_at DESC
    ),
    ins AS (
      INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
        reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
        recommended_channel, recommended_tone, recommended_incentive, status, decision_note, idempotency_key, expires_at)
      SELECT v_seller, b.customer_id, b.product_id, 'customer',
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'inquiry_offer' ELSE 'no_action' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN format('پیشنهاد تخفیف %s٪ برای استعلام: %s', app.fa_number(v_off_d * 100), b.product_name) ELSE 'بدون اقدام' END,
        CASE WHEN b.np > 0
             THEN format('%s روز پس از استعلام هنوز نخریده است؛ تخفیف %s٪ تعیین‌شده توسط مالک با سود خالص افزایشی مورد انتظار %s تومان. منتظر تأیید مالک.',
                         app.fa_number(p_as_of - (b.created_at AT TIME ZONE app.business_tz())::date), app.fa_number(v_off_d * 100), app.fa_number(b.np))
             WHEN b.ps_band = 'low' THEN 'این مشتری به قیمت حساس نیست؛ تخفیف سود را کم می‌کند و پیشنهاد تخفیف فرستاده نمی‌شود. پیگیری بدون تخفیف و معرفی کالای مکمل کافی است.'
             ELSE format('تخفیف %s٪ برای این استعلام سود خالص افزایشی ندارد (مورد انتظار %s تومان): بخشی از خریداران بدون تخفیف هم می‌خریدند. پیشنهادی فرستاده نمی‌شود.',
                         app.fa_number(v_off_d * 100), app.fa_number(b.np)) END,
        CASE WHEN b.ps_band = 'low' THEN 'price_sensitivity_low' WHEN b.np > 0 THEN 'inquiry_offer' ELSE 'discount_not_profitable' END,
        jsonb_build_object('price_sensitivity', jsonb_build_object('band', b.ps_band,
            'rule', 'no automated discount for a price-insensitive customer (0143, GR-06); the follow-up without discount still goes'),
          'inquiry', jsonb_build_object('id', b.id, 'channel', b.channel, 'asked', b.asked, 'outcome', b.outcome, 'created_at', b.created_at,
            'quoted_price', b.quoted_price, 'on_hand_now', b.on_hand, 'offer_after_days', s.inquiry_offer_after_days,
            'rule', 'N days after asking (owner''s setting), still not bought, product available, consent; once per inquiry'),
          'discount', jsonb_build_object('discount_pct', v_off_d * 100, 'set_by', 'owner', 'valid_days', 7,
            'price', b.price, 'unit_cost', b.cost, 'organic_purchase_probability', round(b.p0, 4), 'organic_probability_source', v_off_p0,
            'purchase_probability_with_discount', round(b.p1, 4), 'uplift', v_upl_dc,
            'rule', 'every buyer in the window takes the discount, organic buyers included (GR-06)'),
          'message_cost', v_cost, 'uplift', v_upl_dc,
          'formula', 'p1 x (P x (1 - d) - C) - p0 x (P - C) - message cost'),
        0.3, b.rev, b.cost_total, b.np, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'high' ELSE 'low' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'encouraging' ELSE 'neutral' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'discount' ELSE 'none' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN 'pending_approval' ELSE 'cancelled' END,
        CASE WHEN b.np > 0 AND b.ps_band <> 'low' THEN NULL WHEN b.ps_band = 'low' THEN 'no action: price_sensitivity_low' ELSE 'no action: discount_not_profitable' END,
        'inquiry_offer:' || b.id, v_exp
      FROM best b
      ON CONFLICT (seller_id, idempotency_key) DO NOTHING
      RETURNING 1
    )
    SELECT count(*) INTO v_n FROM ins;
    v_new := v_new + v_n;
  END IF;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*,
           -- 0081: the contribution margin (after shipping, fees, returns and messages, 0078), else the gross one
           coalesce((x.evidence -> 'values' ->> 'contribution_margin')::numeric, (x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin,
           x.lifetime_orders >= 2 AND (x.evidence #>> '{values,cost_to_serve,contribution}')::numeric < 0 AS unprofitable
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id)
      AND (x.segment IN ('At Risk', 'Churned', 'VIP', 'New') OR x.lifetime_orders = 1)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions ac WHERE ac.seller_id = v_seller AND ac.customer_id = x.customer_id
                        AND ac.suggestion_type IN ('abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND ac.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n, array_agg(DISTINCT ss.recommended_incentive) AS tried
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  journey AS (                 -- 0083: journey and cadence messages already sent (either arm of their experiment)
    SELECT ss.customer_id,
           bool_or(ss.suggestion_type = 'welcome') AS welcomed,
           bool_or(ss.suggestion_type = 'second_purchase') AS reminded,
           max(ss.executed_at) FILTER (WHERE ss.suggestion_type = 'vip_care') AS last_vip
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.suggestion_type IN ('welcome', 'second_purchase', 'vip_care')
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed, coalesce(f.tried, '{}') AS tried,
           coalesce(j.welcomed, false) AS welcomed, coalesce(j.reminded, false) AS reminded, j.last_vip, st.stype,
           CASE st.stype WHEN 'winback' THEN v_upl_wb WHEN 'reactivation' THEN v_upl_re WHEN 'second_purchase' THEN v_upl_on END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN journey j ON j.customer_id = r.customer_id
    -- 0083: a first-time buyer gets one reminder once the store's typical gap to a second purchase has passed (up to
    -- three gaps; later the message would not fit), before any winback; the welcome goes once; VIP care at most every 90 days
    CROSS JOIN LATERAL (SELECT CASE
      WHEN (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
       AND (r.segment IN ('At Risk','Churned') OR (r.lifetime_orders=1 AND r.segment NOT IN ('New','VIP'))) THEN NULL
      WHEN NOT (v_model->>'mode' IN ('project','once') OR (v_model->>'mode'='rare' AND r.recency_days < (v_model->>'cycle')::int))
        AND r.lifetime_orders = 1 AND r.segment NOT IN ('Churned', 'VIP') AND NOT coalesce(j.reminded, false)
           AND r.recency_days >= (v_gap ->> 'days')::int AND r.recency_days < 3 * (v_gap ->> 'days')::int THEN 'second_purchase'
      WHEN r.segment = 'At Risk' THEN 'winback'
      WHEN r.segment = 'Churned' THEN 'reactivation'
      WHEN r.segment = 'VIP' THEN CASE WHEN j.last_vip > v_now - interval '90 days' THEN NULL ELSE 'vip_care' END
      WHEN r.segment = 'New' AND NOT coalesce(j.welcomed, false) THEN 'welcome' END AS stype) st
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
    WHERE p.stype IS NOT NULL
  ),
  priced AS (                  -- 0081: every action priced for every customer; organic buyers take an incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_wal,
      CASE WHEN v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost END AS np_dis,
      CASE WHEN v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0) END AS rev_wal,
      CASE WHEN v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0) END AS rev_dis,
      round(w.p1 * w.credit, 0) + v_cost AS cost_wal,
      round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost AS cost_dis,
      app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) AS unresp
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  -- 0081 next best action: failures unlock costlier actions (the ladder: a message at steps 0-1, wallet credit from 2, a
  -- discount from 3, stop at 4); among the unlocked ones not already failed for the customer and allowed (price
  -- sensitivity, category response, a customer who loses money gets no incentive), the largest expected Δ net profit
  allowed AS (
    SELECT p.*,
      (p.step <= 1 OR (p.ps_band = 'low' AND p.step <= 3)) AS ok_msg,
      (p.step BETWEEN 2 AND 3 AND p.ps_band <> 'low' AND NOT p.unprofitable AND NOT 'wallet_credit' = ANY (p.tried)) AS ok_wal,
      (p.step = 3 AND p.ps_band NOT IN ('low', 'medium') AND NOT p.unresp AND NOT p.unprofitable AND NOT 'discount' = ANY (p.tried)) AS ok_dis
    FROM priced p
  ),
  chosen AS (
    SELECT a.*,
      CASE WHEN a.stype NOT IN ('winback', 'reactivation') THEN 'none'
           ELSE (SELECT c.act FROM (VALUES ('none', a.e_np, 0, a.ok_msg), ('wallet_credit', a.np_wal, 1, a.ok_wal), ('discount', a.np_dis, 2, a.ok_dis)) c(act, np, rk, ok)
                  WHERE c.ok ORDER BY c.np DESC NULLS LAST, c.rk LIMIT 1) END AS pick
    FROM allowed a
  ),
  picked AS (
    SELECT c.*,
      CASE c.pick WHEN 'wallet_credit' THEN c.np_wal WHEN 'discount' THEN c.np_dis ELSE c.e_np END AS e_np_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.rev_wal WHEN 'discount' THEN c.rev_dis ELSE c.e_rev END AS e_rev_f,
      CASE c.pick WHEN 'wallet_credit' THEN c.cost_wal WHEN 'discount' THEN c.cost_dis ELSE v_cost END AS e_cost_f
    FROM chosen c
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND (v.pick IS NULL OR v.e_np_f <= 0) THEN 'no_action'
        WHEN v.stype = 'second_purchase' AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.pick IS NULL THEN CASE
          WHEN v.step >= 4 THEN 'escalation_exhausted'
          -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
          WHEN v.ps_band = 'low' OR (v.step = 3 AND v.ps_band = 'medium') THEN 'price_sensitivity_' || v.ps_band
          WHEN v.unprofitable THEN 'unprofitable_customer'
          WHEN v.step = 3 AND v.unresp THEN 'category_unresponsive_to_discount'
          ELSE 'escalation_exhausted' END                -- every unlocked action already failed for this customer
        WHEN v.stype IN ('winback', 'reactivation', 'second_purchase') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'second_purchase' THEN 'journey_second_purchase'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      coalesce(v.pick, 'none') AS incentive
    FROM picked v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        WHEN 'second_purchase' THEN 'یادآوری خرید دوم به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'unprofitable_customer'
          THEN 'این مشتری با هزینه‌های خدمت‌رسانی (ارسال، کارمزد، مرجوعی، پیام) زیان‌ده است؛ مشوق پولی به او داده نمی‌شود (GR-06).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'category_unresponsive_to_discount'
          THEN 'فروش دسته محبوب این مشتری با تخفیف بالا نمی‌رود؛ تخفیف پیشنهاد نمی‌شود.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          CASE sh.incentive
            WHEN 'wallet_credit' THEN format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                                             app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14)))
            WHEN 'discount' THEN format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))
            ELSE CASE WHEN sh.step >= 2 AND sh.ps_band = 'low'
                      THEN 'پیام ارزش‌افزوده بدون تخفیف (مشتری به قیمت حساس نیست): خدمت ویژه، خبر کالای تازه یا کالای مکمل خرید قبلی.'
                      ELSE (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟'])[least(sh.step, 1) + 1] END END
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        WHEN sh.final_type = 'second_purchase'
          THEN format('مرحله دوم سفر مشتری تازه: %s روز از اولین خرید گذشته (فاصله معمول خرید دوم در این فروشگاه %s روز است) و خرید دومی نکرده؛ یک پیام راهنما بدون مشوق.',
                      app.fa_number(sh.recency_days), app.fa_number((v_gap ->> 'days')::int))
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'margin_basis', 'contribution margin after the cost to serve (0078), else gross',
        'next_best_action', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object(
          'chosen', sh.pick, 'already_failed', to_jsonb(sh.tried),
          'rule', 'failures unlock costlier actions (message at 0-1, wallet credit from 2, discount at 3, stop at 4); among unlocked, '
                  'allowed actions not already failed for the customer, the largest expected Δ net profit; none if it is not positive',
          'candidates', jsonb_build_array(
            jsonb_build_object('action', 'none', 'allowed', sh.ok_msg, 'expected_net_profit', sh.e_np),
            jsonb_build_object('action', 'wallet_credit', 'allowed', sh.ok_wal, 'expected_net_profit', sh.np_wal, 'credit', sh.credit),
            jsonb_build_object('action', 'discount', 'allowed', sh.ok_dis, 'expected_net_profit', sh.np_dis, 'discount_pct', v_d * 100)),
          'unprofitable_customer', sh.unprofitable,
          'margin_guardrail', CASE WHEN sh.ps_band = 'low' THEN 'price-insensitive: no discount or credit; a value-add message instead (0143)' END) END,
        'journey', CASE WHEN sh.stype IN ('welcome', 'second_purchase') THEN jsonb_build_object(
          'name', 'first_to_second_purchase', 'step', CASE sh.stype WHEN 'welcome' THEN 0 ELSE 1 END,
          'steps', jsonb_build_array('welcome', 'second_purchase_reminder', 'stop'),
          'welcomed_before', sh.welcomed, 'lifetime_orders', sh.lifetime_orders, 'days_since_first_purchase', sh.recency_days,
          'typical_gap', v_gap,
          'rule', 'welcome once; one reminder to a first-time buyer when the typical gap has passed (up to three gaps), only with '
                  'expected Δ net profit > 0; then stop (later the at-risk ladder applies)')
          WHEN sh.stype = 'vip_care' THEN jsonb_build_object('cadence_days', 90, 'last_vip_care', sh.last_vip) END,
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', CASE WHEN sh.stype IN ('winback', 'reactivation') THEN jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')) END,
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit'
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount'
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'wallet_credit' THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.incentive = 'discount' THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming' WHEN 'second_purchase' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: replenishment reminders (0084) ---------------------------
  -- a customer whose last purchase of a product with a replenishment cycle is one cycle old (up to 1.5 cycles) and who
  -- has not bought it since; the product is active, in stock and sold at a profit; one message per customer at a time
  -- (none while another SMS suggestion is open); one evaluation per purchase (the key carries its date)
  WITH cyc AS (SELECT c.* FROM app.replenishment_cycles(v_seller, p_as_of) c WHERE c.cycle_days IS NOT NULL),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  per_day AS (
    SELECT i.customer_id, it.product_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS d, sum(it.quantity) AS qty
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.customer_id IS NOT NULL
      AND i.purchased_at < app.day_start(p_as_of) AND it.product_id IN (SELECT cyc.product_id FROM cyc)
    GROUP BY 1, 2, 3
  ),
  last_buy AS (SELECT DISTINCT ON (pd.customer_id, pd.product_id) pd.* FROM per_day pd ORDER BY pd.customer_id, pd.product_id, pd.d DESC),
  due AS (
    SELECT lb.customer_id, lb.product_id, lb.d AS last_d, lb.qty, p_as_of - lb.d AS days_since,
           cyc.cycle_days, cyc.source, cyc.median_days, cyc.cv, cyc.intervals, cyc.buyers, cyc.repeat_buyers,
           pr.name AS product_name, pr.sale_price, pr.decision_cost AS cost_price, st.on_hand
    FROM last_buy lb
    JOIN cyc ON cyc.product_id = lb.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = lb.product_id AND pr.is_active
    JOIN stock st ON st.product_id = lb.product_id AND st.on_hand > 0      -- never remind of what is not there
    WHERE p_as_of - lb.d >= cyc.cycle_days AND p_as_of - lb.d < 1.5 * cyc.cycle_days
      AND pr.sale_price > pr.decision_cost
      AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = v_seller AND cu.id = lb.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing)
      AND NOT app.in_global_holdout(v_seller, lb.customer_id) AND NOT app.is_fatigued(v_seller, lb.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, lb.customer_id)
      AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = lb.customer_id
                        AND o.recommended_channel = 'sms' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  valued AS (
    SELECT d.*, round(pp.p * d.qty * d.sale_price, 0) AS rev, round(pp.p * d.qty * (d.sale_price - d.cost_price), 0) - v_cost AS np
    FROM due d CROSS JOIN LATERAL (SELECT (v_upl_rp ->> 'used_uplift_pp')::numeric / 100 AS p) pp
  ),
  best AS (SELECT DISTINCT ON (v.customer_id) v.* FROM valued v ORDER BY v.customer_id, v.np DESC, v.product_id),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.product_id, 'recommender',
      CASE WHEN b.np > 0 THEN 'replenishment' ELSE 'no_action' END,
      CASE WHEN b.np > 0 THEN 'یادآوری خرید دوباره: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN b.np > 0 THEN format('آخرین خرید این کالا %s روز پیش بوده و دوره معمول خرید دوباره آن %s روز است (%s)؛ کالا موجود است. پیام بدون مشوق.',
                                    app.fa_number(b.days_since), app.fa_number(b.cycle_days),
                                    CASE b.source WHEN 'owner' THEN 'تعیین‌شده توسط مالک' ELSE 'از داده فروش' END)
           ELSE 'سود خالص مورد انتظار یادآوری خرید دوباره مثبت نیست.' END,
      CASE WHEN b.np > 0 THEN 'replenishment_cycle' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object(
        'replenishment', jsonb_build_object('last_purchase_date', b.last_d, 'days_since', b.days_since, 'quantity', b.qty,
          'cycle', jsonb_build_object('days', b.cycle_days, 'source', b.source, 'median_days', b.median_days, 'cv', b.cv,
                                      'intervals', b.intervals, 'buyers', b.buyers, 'repeat_buyers', b.repeat_buyers),
          'window_days', jsonb_build_array(b.cycle_days, round(1.5 * b.cycle_days)),
          'rule', 'cycle = owner''s days, else the median repurchase interval when >= 20 intervals, >= 15% repeat buyers and CV <= 0.5; '
                  'remind once per purchase between 1 and 1.5 cycles after it, in stock, without another open SMS suggestion'),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_rp,
        'formula', 'uplift x quantity x unit profit - message cost'),
      0.5, b.rev, v_cost, b.np, 'low',
      CASE WHEN b.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN b.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN b.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN b.np > 0 THEN v_now END,
      CASE WHEN b.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('replenishment:%s:%s:%s', b.customer_id, b.product_id, b.last_d), v_exp
    FROM best b
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND NOT app.sms_undeliverable(v_seller, x.customer_id) AND x.segment = 'Opportunity'
       AND NOT EXISTS (SELECT 1 FROM public.smart_suggestions j WHERE j.seller_id = v_seller AND j.customer_id = x.customer_id
                         AND j.suggestion_type IN ('second_purchase', 'replenishment', 'abandoned_cart', 'back_in_stock', 'inquiry_followup', 'inquiry_offer') AND j.status IN ('pending_approval', 'approved', 'scheduled'))
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.decision_cost AS cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  plan AS MATERIALIZED (SELECT * FROM public.markdown_plan(p_as_of)),   -- 0080: the staged markdown, as evidence
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds')
        || CASE WHEN i.is_dead_stock THEN jsonb_build_object('markdown_plan',
             (SELECT jsonb_build_object('verdict', pl.verdict, 'stages', pl.stages, 'expected_units', pl.expected_units,
                                        'expected_delta_net_profit', pl.expected_delta_np, 'source', pl.source)
                FROM plan pl WHERE pl.product_id = i.product_id)) ELSE '{}'::jsonb END,
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs, 'onboarding', v_upl_on, 'replenishment', v_upl_rp, 'cart_recovery', v_upl_cr, 'inquiry_conversion', v_upl_iq),
    'second_purchase_gap', v_gap);
END
$function$;

CREATE OR REPLACE FUNCTION public.record_inquiry(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  v_channel text := p ->> 'channel';
  v_product uuid;
  v_text    text := nullif(btrim(coalesce(p ->> 'product_text', '')), '');
  v_phone   text := app.normalize_phone(p ->> 'phone');
  v_handle  text := nullif(lower(ltrim(btrim(coalesce(p ->> 'handle', '')), '@')), '');
  v_name    text := nullif(btrim(coalesce(p ->> 'name', '')), '');
  v_cust    uuid;
  v_created boolean := false;
  v_stock   boolean;
  v_consent text := 'none';
  v_id      uuid;
BEGIN
  IF v_channel IS NULL OR v_channel NOT IN ('in_store', 'instagram_dm', 'phone', 'website', 'other') THEN
    RAISE EXCEPTION 'unknown channel' USING ERRCODE = '22023';
  END IF;
  IF nullif(p ->> 'product_id', '') IS NOT NULL THEN
    SELECT id INTO v_product FROM public.products WHERE seller_id = v_seller AND id = (p ->> 'product_id')::uuid;
    IF v_product IS NULL THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = '22023'; END IF;
  ELSIF v_text IS NULL THEN
    RAISE EXCEPTION 'which product was asked about?' USING ERRCODE = '22023';
  END IF;
  IF btrim(coalesce(p ->> 'phone', '')) <> '' AND v_phone IS NULL THEN
    RAISE EXCEPTION 'not a mobile number' USING ERRCODE = '22023';
  END IF;
  IF v_handle IS NOT NULL AND v_handle !~ '^[a-z0-9._]{1,30}$' THEN
    RAISE EXCEPTION 'not an Instagram username' USING ERRCODE = '22023';
  END IF;
  IF length(v_name) > 80 THEN RAISE EXCEPTION 'name too long' USING ERRCODE = '22023'; END IF;

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers
     WHERE seller_id = v_seller AND erased_at IS NULL AND phone_norm = v_phone ORDER BY created_at LIMIT 1;
    IF v_cust IS NULL THEN
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel)
      VALUES (v_seller, 'INQ-0' || substr(v_phone, 4), v_name, '0' || substr(v_phone, 4),
              CASE v_channel WHEN 'in_store' THEN 'offline' WHEN 'phone' THEN 'offline' WHEN 'instagram_dm' THEN 'instagram'
                             WHEN 'website' THEN 'direct' ELSE 'other' END)
      ON CONFLICT (seller_id, code) DO NOTHING
      RETURNING id INTO v_cust;
      v_created := v_cust IS NOT NULL;
      IF v_cust IS NULL THEN
        SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND code = 'INQ-0' || substr(v_phone, 4);
      END IF;
    END IF;
  END IF;

  IF v_product IS NOT NULL THEN
    v_stock := coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id = v_seller AND e.product_id = v_product), 0) > 0;
  END IF;

  INSERT INTO public.inquiries (seller_id, customer_id, contact_handle, channel, product_id, product_text, asked, quoted_price,
                                in_stock, outcome, note, status, created_by)
  VALUES (v_seller, v_cust, v_handle, v_channel, v_product, CASE WHEN v_product IS NULL THEN left(v_text, 120) END,
          coalesce(nullif(p ->> 'asked', ''), 'availability'), app.parse_amount(p ->> 'quoted_price'), v_stock,
          coalesce(nullif(p ->> 'outcome', ''), 'thinking'), left(nullif(btrim(coalesce(p ->> 'note', '')), ''), 200),
          CASE WHEN p ->> 'outcome' = 'bought' THEN 'converted' ELSE 'open' END, app.current_user_id())
  RETURNING id INTO v_id;

  IF coalesce((p ->> 'sms_permission')::boolean, false) AND v_cust IS NOT NULL THEN
    IF app.current_seller_role() = 'owner' THEN
      BEGIN
        PERFORM public.set_channel_consent(v_cust, 'sms', true, format('اجازه شفاهی در استعلام %s', v_id));
        v_consent := 'confirmed';
      EXCEPTION WHEN sqlstate 'P0002' THEN v_consent := 'declined';     -- archived for marketing: never re-granted here
      END;
    ELSE
      v_consent := 'pending';
    END IF;
    UPDATE public.inquiries SET consent_request = v_consent WHERE seller_id = v_seller AND id = v_id;
  END IF;
  RETURN jsonb_build_object('inquiry_id', v_id, 'customer_id', v_cust, 'customer_created', v_created, 'consent', v_consent, 'in_stock', v_stock);
END
$function$;

CREATE OR REPLACE FUNCTION public.pos_sale(secret uuid, p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); primary_phone text; d uuid; r jsonb; inv uuid; cashier uuid:=(app.current_claims()->>'sub')::uuid;
BEGIN
 IF coalesce(app.current_seller_role(),'') NOT IN ('owner','staff') OR cashier IS NULL THEN RAISE EXCEPTION 'ورود صندوق‌دار لازم است.'; END IF;
 SELECT id INTO d FROM app.pos_devices WHERE credential=secret AND active AND seller_id=sid FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'این دستگاه برای فروشگاه فعال نیست.'; END IF;
 IF p->>'captured_at' IS NOT NULL THEN
  IF (p->>'captured_at')::timestamptz > now()+interval '5 minutes' THEN RAISE EXCEPTION 'ساعت ثبت فروش در آینده است.'; END IF;
  p:=p||jsonb_build_object('date',((p->>'captured_at')::timestamptz AT TIME ZONE app.business_tz())::date);
 END IF;
 SELECT c.phone_norm INTO primary_phone FROM app.pos_customer_phones a JOIN public.customers c ON c.id=a.customer_id AND c.seller_id=sid
 WHERE a.seller_id=sid AND a.phone=app.normalize_phone(p->>'phone') AND c.erased_at IS NULL;
 IF primary_phone IS NOT NULL THEN p:=p||jsonb_build_object('phone',primary_phone); END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text||app.normalize_phone(p->>'phone'),0));
 IF p->>'captured_at' IS NOT NULL AND EXISTS(SELECT 1 FROM public.customers c WHERE c.seller_id=sid AND c.erased_at IS NULL AND c.phone_norm=app.normalize_phone(p->>'phone')
 AND nullif(trim(concat_ws(' ',c.first_name,c.last_name)),'') IS NOT NULL AND trim(concat_ws(' ',c.first_name,c.last_name))<>trim(p->>'name')) THEN
 RAISE EXCEPTION 'نام و شماره با پرونده فعلی مشتری تطابق ندارد.'; END IF;
 IF (SELECT count(*) FROM public.customers WHERE seller_id=sid AND phone_norm=app.normalize_phone(p->>'phone') AND erased_at IS NULL)>1 THEN RAISE EXCEPTION 'شماره چند پرونده دارد و باید بررسی شود.'; END IF;
 IF app.normalize_phone(p->>'phone') IS NULL OR (nullif(trim(p->>'name'),'') IS NULL AND NOT EXISTS(
 SELECT 1 FROM public.customers WHERE seller_id=sid AND erased_at IS NULL AND phone_norm=app.normalize_phone(p->>'phone')
 AND coalesce(nullif(trim(first_name),''),nullif(trim(last_name),'')) IS NOT NULL)) THEN RAISE EXCEPTION 'نام و شماره مشتری را تکمیل کنید.'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text || ':' || (p->>'idempotency_key'),0));
 IF p->>'birthday_token' IS NOT NULL THEN r:=public.birthday_sale(p,(p->>'birthday_token')::uuid);
 ELSE r:=public.quick_sale(p); END IF;
 inv:=(r->>'invoice_id')::uuid;
 IF coalesce((r->>'reused')::boolean,false) THEN
   IF NOT EXISTS(SELECT 1 FROM app.pos_sales WHERE invoice_id=inv AND seller_id=sid AND device_id=d AND cashier_id=cashier) THEN
     RAISE EXCEPTION 'این فاکتور پیش‌تر در مسیر دیگری ثبت شده است.'; END IF;
 ELSE
   IF p->>'expected_total' IS NOT NULL AND (r->>'total')::numeric IS DISTINCT FROM (p->>'expected_total')::numeric THEN RAISE EXCEPTION 'مبلغ نهایی با ثبت گوشی متفاوت است؛ فاکتور نیاز به بررسی دارد.'; END IF;
   INSERT INTO app.pos_sales(invoice_id,seller_id,device_id,cashier_id,captured_at) VALUES(inv,sid,d,cashier,coalesce((p->>'captured_at')::timestamptz,now()));
 END IF;
 RETURN r;
END $$;

CREATE OR REPLACE FUNCTION app.review_live(person uuid,authority text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT authority=app.review_authority() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id()
 AND m.role=authority AND m.user_id=person AND m.status='active' AND (authority='owner' OR (m.support_data AND NOT (m.support_blocks && ARRAY['tasks','assistant']) AND
 NOT (m.support_blocks && ARRAY['customers','marketing','products','settings','finance','accounting','goal','reports','sales']))))
$$;

CREATE OR REPLACE FUNCTION public.operator_apply_term(p_seller uuid,p_months integer,p_expected timestamptz)
RETURNS timestamptz LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE previous_end timestamptz; new_end timestamptz;
BEGIN
 IF NOT app.is_operator() THEN RAISE EXCEPTION 'فقط مدیر اپ می‌تواند اشتراک را ثبت کند.' USING ERRCODE='42501'; END IF;
 IF p_months IS NULL OR p_months NOT IN (3,6,12) THEN RAISE EXCEPTION 'مدت اشتراک نامعتبر است.' USING ERRCODE='22023'; END IF;
 PERFORM 1 FROM public.sellers WHERE id=p_seller AND status='active' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'فروشگاه فعال پیدا نشد.' USING ERRCODE='22023'; END IF;
 SELECT greatest(trial_ends_at,paid_until) INTO previous_end FROM public.subscriptions WHERE seller_id=p_seller FOR UPDATE;
 IF previous_end IS DISTINCT FROM p_expected THEN
   RAISE EXCEPTION 'وضعیت اشتراک تغییر کرده است. صفحه را تازه کنید و تاریخ پایان را بررسی کنید.' USING ERRCODE='22023';
 END IF;
 new_end:=((greatest(now(),previous_end) AT TIME ZONE 'Asia/Tehran')+make_interval(months=>p_months)) AT TIME ZONE 'Asia/Tehran';
 INSERT INTO public.subscriptions(seller_id,plan_key,trial_ends_at,paid_until,term_months,term_periods)
 VALUES(p_seller,'standard',now(),new_end,p_months,ARRAY[tstzrange(greatest(now(),previous_end),new_end,'[)')])
 ON CONFLICT(seller_id) DO UPDATE SET paid_until=new_end,term_months=p_months,
   term_periods=public.subscriptions.term_periods || excluded.term_periods,plan_key='standard',updated_at=now();
 INSERT INTO public.operator_audit(user_id,action,detail) VALUES(app.current_user_id(),'store.term',
   jsonb_build_object('seller_id',p_seller,'months',p_months,'starts_at',greatest(now(),previous_end),'previous_end',previous_end,'ends_at',new_end));
 IF nullif(current_setting('app.term_fee',true),'') IS NOT NULL THEN
   INSERT INTO public.store_term_costs(seller_id,starts,ends,fee)
   VALUES(p_seller,greatest(now(),previous_end),new_end,current_setting('app.term_fee')::bigint);
 END IF;
 RETURN new_end;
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
ALTER POLICY reviews_scope ON public.coach_reviews USING(
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND
 (app.claimed_membership_role()='owner' OR (app.shop_guide() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND NOT(m.support_blocks && ARRAY['finance','accounting','goal','reports','sales'])))));
DROP TABLE public.renewal_requests;
ALTER TABLE public.inquiries DROP COLUMN entry_key,DROP COLUMN intake,DROP COLUMN contact_label,DROP COLUMN requested_on;
-- Keep opaque customer identifiers and initialized settings on downgrade.
