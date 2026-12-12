-- +migrate Up
ALTER TABLE app.pos_sales ADD COLUMN captured_at timestamptz;
CREATE TABLE app.pos_customer_phones (
 seller_id uuid NOT NULL, customer_id uuid NOT NULL, phone text NOT NULL,
 PRIMARY KEY(seller_id,phone), FOREIGN KEY(seller_id,customer_id) REFERENCES public.customers(seller_id,id) ON DELETE CASCADE
);
ALTER TABLE app.pos_customer_phones ENABLE ROW LEVEL SECURITY;
CREATE POLICY pos_phones_tenant ON app.pos_customer_phones TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
GRANT SELECT,INSERT ON app.pos_customer_phones TO app_definer;

CREATE FUNCTION app.pos_guard_phone() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE n text:=app.normalize_phone(NEW.phone);
BEGIN
 IF n IS NULL OR NEW.erased_at IS NOT NULL THEN RETURN NEW; END IF;
 IF TG_OP='UPDATE' AND NEW.seller_id=OLD.seller_id AND OLD.erased_at IS NULL AND app.normalize_phone(OLD.phone)=n THEN RETURN NEW; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(NEW.seller_id::text||n,0));
 IF EXISTS(SELECT 1 FROM app.pos_customer_phones WHERE seller_id=NEW.seller_id AND phone=n AND customer_id<>NEW.id) THEN
 RAISE EXCEPTION 'این شماره به مشتری دیگری تعلق دارد.'; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.pos_guard_phone() FROM PUBLIC,authenticated,anon;
CREATE TRIGGER pos_guard_phone BEFORE INSERT OR UPDATE OF phone,erased_at ON public.customers FOR EACH ROW EXECUTE FUNCTION app.pos_guard_phone();

CREATE FUNCTION public.pos_add_phone(secret uuid, customer uuid, mobile text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); n text:=app.normalize_phone(mobile);
BEGIN
 IF public.pos_station(secret) IS NULL OR coalesce(app.current_seller_role(),'') NOT IN ('owner','staff') OR n IS NULL THEN RAISE EXCEPTION 'شماره یا دستگاه معتبر نیست.'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(sid::text||n,0));
 IF NOT EXISTS(SELECT 1 FROM public.customers WHERE seller_id=sid AND id=customer AND phone_norm IS NOT NULL AND erased_at IS NULL)
 OR EXISTS(SELECT 1 FROM public.customers WHERE seller_id=sid AND id<>customer AND phone_norm=n AND erased_at IS NULL)
 OR EXISTS(SELECT 1 FROM app.pos_customer_phones WHERE seller_id=sid AND customer_id<>customer AND phone=n) THEN RAISE EXCEPTION 'پرونده نامعتبر است یا شماره به مشتری دیگری تعلق دارد.'; END IF;
 INSERT INTO app.pos_customer_phones VALUES(sid,customer,n) ON CONFLICT DO NOTHING;
END $$;
CREATE FUNCTION public.pos_find_customers(secret uuid,term text) RETURNS TABLE(id uuid,name text,phone text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT c.id,concat_ws(' ',c.first_name,c.last_name),c.phone_norm FROM public.customers c
 WHERE public.pos_station(secret) IS NOT NULL AND app.current_seller_role() IN ('owner','staff') AND c.seller_id=app.require_seller() AND c.erased_at IS NULL AND c.phone_norm IS NOT NULL
 AND length(trim(term)) BETWEEN 2 AND 80 AND (
 strpos(concat_ws(' ',c.first_name,c.last_name),trim(term))>0 OR right(c.phone_norm,length(app.normalize_digits(term)))=app.normalize_digits(term)
 OR c.phone_norm=app.normalize_phone(term) OR EXISTS(SELECT 1 FROM app.pos_customer_phones a WHERE a.seller_id=c.seller_id AND a.customer_id=c.id AND (right(a.phone,length(app.normalize_digits(term)))=app.normalize_digits(term) OR a.phone=app.normalize_phone(term))))
 ORDER BY c.id LIMIT 12
$$;
CREATE OR REPLACE FUNCTION public.quick_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_phone text := app.normalize_phone(nullif(btrim(p ->> 'phone'), ''));
  v_name text := nullif(btrim(p ->> 'name'), ''); v_channel text := nullif(p ->> 'channel', ''); v_pay text := coalesce(p ->> 'pay', 'cash');
  v_cust uuid; v_new boolean := false; v_total numeric := 0; v_disc numeric := coalesce(app.parse_amount(p ->> 'discount_amount'), 0);
  v_consent boolean := coalesce((p ->> 'consent_sms')::boolean, false); v_consent_pending boolean := false;
  x jsonb; pr public.products%ROWTYPE; v_q integer; r jsonb;
  v_items jsonb := '[]'::jsonb; v_price numeric; v_off record; v_line_disc numeric; v_redeem jsonb := '[]'::jsonb;
BEGIN
  IF v_pay NOT IN ('cash', 'pos', 'bank', 'credit') THEN RAISE EXCEPTION 'روش پرداخت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_channel IS NOT NULL AND v_channel NOT IN ('instagram', 'telegram', 'marketplace', 'referral', 'direct', 'offline', 'other') THEN
    RAISE EXCEPTION 'کانال نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(p ->> 'phone'), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).' USING ERRCODE = '22023'; END IF;
  IF v_pay = 'credit' AND v_phone IS NULL THEN RAISE EXCEPTION 'برای فروش نسیه شماره مشتری لازم است.' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm = v_phone AND erased_at IS NULL
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
      -- a new customer's consent is what they said now (the consent history records it); default no
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, marketing_consent, consent_sms)
      VALUES (v_seller, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), left(v_name, 80), v_phone, v_channel, v_consent, v_consent)
      RETURNING id INTO v_cust;
      v_new := true;
    ELSE
      IF v_name IS NOT NULL THEN
        UPDATE public.customers SET first_name = left(v_name, 80) WHERE seller_id = v_seller AND id = v_cust AND first_name IS NULL;
      END IF;
      -- an existing customer without consent (never asked, or opted out): only the owner, with evidence, on the
      -- customer's page (record_consent_opt_in, 0009) — a tick at the till is not enough; say so
      v_consent_pending := v_consent AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust AND consent_sms AND marketing_consent);
    END IF;
  END IF;

  -- what will be paid now: the goods at the prices acc_sale will use, less the discount
  -- 0125: a VIP customer with an approved VIP offer gets its discount on the products it covers, worked out here (never
  -- typed at the till); the redemption is recorded with the invoice below
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_line_disc := 0;
    IF v_cust IS NOT NULL THEN
      SELECT o.campaign_id, o.pct INTO v_off FROM app.vip_offers_for(v_seller, v_cust, now()) o
       WHERE o.product_ids IS NULL OR pr.id = ANY (o.product_ids) ORDER BY o.pct DESC LIMIT 1;
      IF FOUND THEN
        v_line_disc := round(coalesce(v_q, 0) * v_price * v_off.pct / 100, 0);
        v_redeem := v_redeem || jsonb_build_object('campaign_id', v_off.campaign_id, 'discount', v_line_disc);
      END IF;
    END IF;
    v_items := v_items || (x || jsonb_build_object('discount_amount', v_line_disc));
    v_total := v_total + coalesce(v_q, 0) * v_price - v_line_disc;
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', v_items, 'date', p->>'date',
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  -- one row per offer used on this invoice (a repeated call with the same key reuses the invoice and adds nothing)
  IF NOT coalesce((r ->> 'reused')::boolean, false) THEN
    INSERT INTO public.vip_offer_redemptions (seller_id, campaign_id, invoice_id, customer_id, discount_amount)
    SELECT v_seller, (e ->> 'campaign_id')::uuid, (r ->> 'invoice_id')::uuid, v_cust, sum((e ->> 'discount')::numeric)
    FROM jsonb_array_elements(v_redeem) e GROUP BY 2 HAVING sum((e ->> 'discount')::numeric) > 0;
  END IF;
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending,
                                 'vip_discount', (SELECT coalesce(sum((e ->> 'discount')::numeric), 0) FROM jsonb_array_elements(v_redeem) e));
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
GRANT CREATE ON SCHEMA public TO app_definer;
REVOKE ALL ON FUNCTION public.pos_add_phone(uuid,uuid,text) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_add_phone(uuid,uuid,text) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_add_phone(uuid,uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.pos_find_customers(uuid,text) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_find_customers(uuid,text) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_find_customers(uuid,text) TO authenticated;
REVOKE CREATE ON SCHEMA public FROM app_definer;
-- +migrate Down
CREATE OR REPLACE FUNCTION public.pos_sale(secret uuid, p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); d uuid; r jsonb; inv uuid; cashier uuid:=(app.current_claims()->>'sub')::uuid;
BEGIN
 IF coalesce(app.current_seller_role(),'') NOT IN ('owner','staff') OR cashier IS NULL THEN RAISE EXCEPTION 'ورود صندوق‌دار لازم است.'; END IF;
 SELECT id INTO d FROM app.pos_devices WHERE credential=secret AND active AND seller_id=sid FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'این دستگاه برای فروشگاه فعال نیست.'; END IF;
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
   INSERT INTO app.pos_sales VALUES(inv,sid,d,cashier);
 END IF;
 RETURN r;
END $$;
CREATE OR REPLACE FUNCTION public.quick_sale(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller(); v_phone text := app.normalize_phone(nullif(btrim(p ->> 'phone'), ''));
  v_name text := nullif(btrim(p ->> 'name'), ''); v_channel text := nullif(p ->> 'channel', ''); v_pay text := coalesce(p ->> 'pay', 'cash');
  v_cust uuid; v_new boolean := false; v_total numeric := 0; v_disc numeric := coalesce(app.parse_amount(p ->> 'discount_amount'), 0);
  v_consent boolean := coalesce((p ->> 'consent_sms')::boolean, false); v_consent_pending boolean := false;
  x jsonb; pr public.products%ROWTYPE; v_q integer; r jsonb;
  v_items jsonb := '[]'::jsonb; v_price numeric; v_off record; v_line_disc numeric; v_redeem jsonb := '[]'::jsonb;
BEGIN
  IF v_pay NOT IN ('cash', 'pos', 'bank', 'credit') THEN RAISE EXCEPTION 'روش پرداخت نامعتبر است.' USING ERRCODE = '22023'; END IF;
  IF v_channel IS NOT NULL AND v_channel NOT IN ('instagram', 'telegram', 'marketplace', 'referral', 'direct', 'offline', 'other') THEN
    RAISE EXCEPTION 'کانال نامعتبر است.' USING ERRCODE = '22023';
  END IF;
  IF nullif(btrim(p ->> 'phone'), '') IS NOT NULL AND v_phone IS NULL THEN RAISE EXCEPTION 'شماره همراه درست نیست (مثل ۰۹۱۲۱۲۳۴۵۶۷).' USING ERRCODE = '22023'; END IF;
  IF v_pay = 'credit' AND v_phone IS NULL THEN RAISE EXCEPTION 'برای فروش نسیه شماره مشتری لازم است.' USING ERRCODE = '22023'; END IF;
  PERFORM app.acc_ensure_chart(v_seller);

  IF v_phone IS NOT NULL THEN
    SELECT id INTO v_cust FROM public.customers WHERE seller_id = v_seller AND phone_norm = v_phone AND erased_at IS NULL
     ORDER BY created_at LIMIT 1 FOR UPDATE;
    IF NOT FOUND THEN
      -- a new customer's consent is what they said now (the consent history records it); default no
      INSERT INTO public.customers (seller_id, code, first_name, phone, acquisition_channel, marketing_consent, consent_sms)
      VALUES (v_seller, 'Q-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), left(v_name, 80), v_phone, v_channel, v_consent, v_consent)
      RETURNING id INTO v_cust;
      v_new := true;
    ELSE
      IF v_name IS NOT NULL THEN
        UPDATE public.customers SET first_name = left(v_name, 80) WHERE seller_id = v_seller AND id = v_cust AND first_name IS NULL;
      END IF;
      -- an existing customer without consent (never asked, or opted out): only the owner, with evidence, on the
      -- customer's page (record_consent_opt_in, 0009) — a tick at the till is not enough; say so
      v_consent_pending := v_consent AND NOT EXISTS (SELECT 1 FROM public.customers WHERE seller_id = v_seller AND id = v_cust AND consent_sms AND marketing_consent);
    END IF;
  END IF;

  -- what will be paid now: the goods at the prices acc_sale will use, less the discount
  -- 0125: a VIP customer with an approved VIP offer gets its discount on the products it covers, worked out here (never
  -- typed at the till); the redemption is recorded with the invoice below
  FOR x IN SELECT value FROM jsonb_array_elements(coalesce(p -> 'items', '[]')) LOOP
    SELECT * INTO pr FROM public.products WHERE seller_id = v_seller AND id = (x ->> 'product_id')::uuid;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown product' USING ERRCODE = 'P0002'; END IF;
    v_q := (x ->> 'quantity')::integer;
    v_price := round(coalesce(app.parse_amount(x ->> 'unit_price'), pr.sale_price), 0);
    v_line_disc := 0;
    IF v_cust IS NOT NULL THEN
      SELECT o.campaign_id, o.pct INTO v_off FROM app.vip_offers_for(v_seller, v_cust, now()) o
       WHERE o.product_ids IS NULL OR pr.id = ANY (o.product_ids) ORDER BY o.pct DESC LIMIT 1;
      IF FOUND THEN
        v_line_disc := round(coalesce(v_q, 0) * v_price * v_off.pct / 100, 0);
        v_redeem := v_redeem || jsonb_build_object('campaign_id', v_off.campaign_id, 'discount', v_line_disc);
      END IF;
    END IF;
    v_items := v_items || (x || jsonb_build_object('discount_amount', v_line_disc));
    v_total := v_total + coalesce(v_q, 0) * v_price - v_line_disc;
  END LOOP;
  v_total := greatest(v_total - v_disc, 0);

  r := public.acc_sale(jsonb_build_object(
    'idempotency_key', p ->> 'idempotency_key', 'customer_id', v_cust, 'items', v_items,
    'discount_amount', v_disc, 'note', left(coalesce(p ->> 'note', ''), 200),
    'payments', CASE WHEN v_pay = 'credit' OR v_total = 0 THEN '[]'::jsonb
                     ELSE jsonb_build_array(jsonb_build_object('account_id', app.acc_account(v_seller, v_pay), 'amount', v_total)) END));
  -- one row per offer used on this invoice (a repeated call with the same key reuses the invoice and adds nothing)
  IF NOT coalesce((r ->> 'reused')::boolean, false) THEN
    INSERT INTO public.vip_offer_redemptions (seller_id, campaign_id, invoice_id, customer_id, discount_amount)
    SELECT v_seller, (e ->> 'campaign_id')::uuid, (r ->> 'invoice_id')::uuid, v_cust, sum((e ->> 'discount')::numeric)
    FROM jsonb_array_elements(v_redeem) e GROUP BY 2 HAVING sum((e ->> 'discount')::numeric) > 0;
  END IF;
  RETURN r || jsonb_build_object('customer_id', v_cust, 'new_customer', v_new, 'consent_needs_owner', v_consent_pending,
                                 'vip_discount', (SELECT coalesce(sum((e ->> 'discount')::numeric), 0) FROM jsonb_array_elements(v_redeem) e));
END
$function$;
DROP FUNCTION public.pos_add_phone(uuid,uuid,text);
DROP FUNCTION public.pos_find_customers(uuid,text);
DROP TRIGGER pos_guard_phone ON public.customers;
DROP FUNCTION app.pos_guard_phone();
DROP TABLE app.pos_customer_phones;
ALTER TABLE app.pos_sales DROP COLUMN captured_at;
