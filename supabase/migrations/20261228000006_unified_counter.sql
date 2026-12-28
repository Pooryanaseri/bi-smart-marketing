-- +migrate Up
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
 IF nullif(btrim(p->>'phone'),'') IS NULL THEN
   IF nullif(btrim(p->>'name'),'') IS NOT NULL OR p->>'birthday_token' IS NOT NULL OR coalesce((p->>'consent_sms')::boolean,false)
   THEN RAISE EXCEPTION 'برای ثبت مشخصات یا رضایت، شماره لازم است. برای خرید ناشناس مشخصات را خالی بگذارید.'; END IF;
 ELSE
 SELECT c.phone_norm INTO primary_phone FROM app.pos_customer_phones a JOIN public.customers c ON c.id=a.customer_id AND c.seller_id=sid
 WHERE a.seller_id=sid AND a.phone=app.normalize_phone(p->>'phone') AND c.erased_at IS NULL;
 IF primary_phone IS NOT NULL THEN p:=p||jsonb_build_object('phone',primary_phone); END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text||app.normalize_phone(p->>'phone'),0));
 IF p->>'captured_at' IS NOT NULL AND nullif(trim(p->>'name'),'') IS NOT NULL AND EXISTS(SELECT 1 FROM public.customers c WHERE c.seller_id=sid AND c.erased_at IS NULL AND c.phone_norm=app.normalize_phone(p->>'phone')
 AND nullif(trim(concat_ws(' ',c.first_name,c.last_name)),'') IS NOT NULL AND trim(concat_ws(' ',c.first_name,c.last_name))<>trim(p->>'name')) THEN
 RAISE EXCEPTION 'نام و شماره با پرونده فعلی مشتری تطابق ندارد.'; END IF;
 IF (SELECT count(*) FROM public.customers WHERE seller_id=sid AND phone_norm=app.normalize_phone(p->>'phone') AND erased_at IS NULL)>1 THEN RAISE EXCEPTION 'شماره چند پرونده دارد و باید بررسی شود.'; END IF;
 IF app.normalize_phone(p->>'phone') IS NULL THEN RAISE EXCEPTION 'شماره همراه نامعتبر است.'; END IF;
 END IF;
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
-- +migrate Down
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
