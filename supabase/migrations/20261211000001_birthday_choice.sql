-- +migrate Up
CREATE TABLE app.birthday_plans (
 seller_id uuid PRIMARY KEY REFERENCES public.sellers ON DELETE CASCADE,
 active boolean NOT NULL, pct numeric NOT NULL CHECK (pct > 0 AND pct < 100),
 days int NOT NULL CHECK (days BETWEEN 1 AND 90), packages jsonb NOT NULL
);
CREATE TABLE app.birthday_letters (
 token uuid PRIMARY KEY DEFAULT gen_random_uuid(), seller_id uuid NOT NULL REFERENCES public.sellers ON DELETE CASCADE,
 customer_id uuid NOT NULL REFERENCES public.customers ON DELETE CASCADE, season int NOT NULL,
 valid_until timestamptz NOT NULL, send_until timestamptz NOT NULL, next_try timestamptz NOT NULL DEFAULT now(),
 attempts int NOT NULL DEFAULT 0, sent boolean NOT NULL DEFAULT false, phone_norm text NOT NULL,
 month_day int, pct numeric, packages jsonb, choice int, invoice_id uuid UNIQUE, sale_key text,
 UNIQUE(seller_id, customer_id, season)
);
CREATE INDEX birthday_due ON app.birthday_letters(seller_id,next_try) WHERE NOT sent;
REVOKE ALL ON app.birthday_plans,app.birthday_letters FROM PUBLIC,authenticated,app_worker,app_public_actions;

ALTER TABLE app.birthday_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.birthday_letters ENABLE ROW LEVEL SECURITY;
CREATE POLICY birthday_plan_tenant ON app.birthday_plans TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
CREATE POLICY birthday_letter_tenant ON app.birthday_letters TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
GRANT SELECT,INSERT,UPDATE ON app.birthday_plans,app.birthday_letters TO app_definer;

CREATE FUNCTION public.birthday_plan() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT to_jsonb(p) FROM app.birthday_plans p WHERE seller_id=app.require_seller()
$$;
CREATE FUNCTION public.save_birthday_plan(enabled boolean, percent_off numeric, valid_days int, groups jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); g jsonb; bundle jsonb; bundles jsonb:='[]'; cap numeric;
BEGIN
 PERFORM app.acc_require_owner();
 SELECT max_discount_pct INTO cap FROM public.messaging_settings WHERE seller_id=sid;
 IF percent_off IS NULL OR percent_off > coalesce(cap,0) OR jsonb_typeof(groups) IS DISTINCT FROM 'array' OR jsonb_array_length(groups)>8 THEN RAISE EXCEPTION 'درصد تخفیف یا فهرست بسته‌ها معتبر نیست.'; END IF;
 FOR g IN SELECT value FROM jsonb_array_elements(groups) LOOP
   SELECT jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'price',p.sale_price) ORDER BY p.name,p.id) INTO bundle
   FROM public.products p WHERE p.seller_id=sid AND p.is_active AND p.sale_price>0 AND g ? p.id::text;
   IF jsonb_array_length(g) NOT BETWEEN 1 AND 12 OR coalesce(jsonb_array_length(bundle),0)<>jsonb_array_length(g) THEN RAISE EXCEPTION 'کالای بسته معتبر نیست.'; END IF;
   bundles:=bundles||jsonb_build_array(bundle);
 END LOOP;
 INSERT INTO app.birthday_plans VALUES(sid,enabled,percent_off,valid_days,bundles)
 ON CONFLICT(seller_id) DO UPDATE SET active=excluded.active,pct=excluded.pct,days=excluded.days,packages=excluded.packages;
END $$;

-- season zero is the one invitation. Positive seasons are annual entitlements.
CREATE FUNCTION public.queue_birthday_letters(day_local date, yr int, md int, last_esfand boolean, legacy_dates date[])
RETURNS int LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); plan app.birthday_plans%ROWTYPE; zone text; n int;
BEGIN
 SELECT * INTO plan FROM app.birthday_plans WHERE seller_id=sid AND active;
 IF NOT FOUND THEN RETURN 0; END IF;
 SELECT timezone INTO zone FROM public.messaging_settings WHERE seller_id=sid;
 INSERT INTO app.birthday_letters(seller_id,customer_id,phone_norm,season,valid_until,send_until,pct,packages)
 SELECT sid,c.id,c.phone_norm,k.season,
   (day_local + CASE WHEN k.season=0 THEN 30 ELSE plan.days END)::timestamp AT TIME ZONE zone,
   (day_local + CASE WHEN k.season=0 THEN 14 ELSE 1 END)::timestamp AT TIME ZONE zone,
   plan.pct,plan.packages
 FROM public.customers c LEFT JOIN app.birthday_letters b ON b.seller_id=sid AND b.customer_id=c.id AND b.season=0
 CROSS JOIN LATERAL (SELECT CASE WHEN c.birth_date IS NULL AND b.month_day IS NULL THEN 0 ELSE yr END AS season) k
 WHERE c.seller_id=sid AND c.consent_sms AND NOT c.archived_for_marketing AND c.erased_at IS NULL
 AND c.phone_norm IS NOT NULL AND c.sms_undeliverable_at IS NULL
 AND (k.season=0 OR b.month_day=md OR (last_esfand AND b.month_day=1230) OR c.birth_date=ANY(legacy_dates))
 AND EXISTS(SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id=sid AND i.customer_id=c.id AND i.status='completed' AND (k.season>0 OR (i.purchased_at AT TIME ZONE zone)::date<day_local))
 ON CONFLICT(seller_id,customer_id,season) DO NOTHING;
 GET DIAGNOSTICS n=ROW_COUNT; RETURN n;
END $$;

CREATE FUNCTION public.claim_birthday_letters(at_time timestamptz, batch_size int)
RETURNS TABLE(token uuid,phone text,season int,store text,attempt int) LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 WITH due AS (
 SELECT b.token,c.phone,s.name FROM app.birthday_letters b
 JOIN public.customers c ON c.id=b.customer_id AND c.seller_id=b.seller_id AND c.phone_norm=b.phone_norm
 JOIN app.birthday_plans p ON p.seller_id=b.seller_id AND p.active
 JOIN public.sellers s ON s.id=b.seller_id JOIN public.messaging_settings m ON m.seller_id=b.seller_id
 WHERE b.seller_id=app.require_seller() AND NOT b.sent AND b.send_until>at_time AND b.next_try<=at_time AND b.attempts<3
 AND c.consent_sms AND NOT c.archived_for_marketing AND c.erased_at IS NULL AND c.sms_undeliverable_at IS NULL
 AND (SELECT count(*) FROM public.campaign_logs cl WHERE cl.seller_id=b.seller_id AND cl.customer_id=b.customer_id
   AND cl.status NOT IN ('failed','suppressed') AND (cl.queued_at AT TIME ZONE m.timezone)::date=(at_time AT TIME ZONE m.timezone)::date)<m.daily_message_cap
 AND m.messaging_enabled AND (m.quiet_hours_start=m.quiet_hours_end OR
 CASE WHEN m.quiet_hours_start>m.quiet_hours_end THEN (at_time AT TIME ZONE m.timezone)::time >=m.quiet_hours_end AND (at_time AT TIME ZONE m.timezone)::time<m.quiet_hours_start
 ELSE (at_time AT TIME ZONE m.timezone)::time<m.quiet_hours_start OR (at_time AT TIME ZONE m.timezone)::time>=m.quiet_hours_end END)
 ORDER BY b.send_until,b.token LIMIT greatest(0,least(batch_size,500)) FOR UPDATE OF b SKIP LOCKED)
 UPDATE app.birthday_letters b SET attempts=b.attempts+1,next_try=at_time+interval '10 minutes' FROM due
 WHERE b.token=due.token RETURNING b.token,due.phone,b.season,due.name,b.attempts
$$;
CREATE FUNCTION public.finish_birthday_letter(link uuid, attempt int, ok boolean) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 UPDATE app.birthday_letters SET sent=ok WHERE seller_id=app.require_seller() AND token=link AND attempts=attempt AND NOT sent
$$;

CREATE FUNCTION public.birthday_link(link uuid, birth_month int DEFAULT NULL,birth_day int DEFAULT NULL, pick int DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE b app.birthday_letters%ROWTYPE; store text;
BEGIN
 SELECT l.* INTO b FROM app.birthday_letters l JOIN public.customers c ON c.id=l.customer_id AND c.seller_id=l.seller_id
 WHERE l.token=link AND l.attempts>0 AND l.valid_until>now() AND c.erased_at IS NULL AND c.phone_norm=l.phone_norm AND c.consent_sms AND NOT c.archived_for_marketing FOR UPDATE OF l;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF b.season=0 AND b.month_day IS NULL AND birth_month BETWEEN 1 AND 12 AND birth_day BETWEEN 1 AND (CASE WHEN birth_month<=6 THEN 31 ELSE 30 END) THEN
  UPDATE app.birthday_letters SET month_day=birth_month*100+birth_day WHERE token=link RETURNING * INTO b;
 ELSIF b.season>0 AND b.choice IS NULL AND pick BETWEEN 0 AND jsonb_array_length(b.packages) THEN
  UPDATE app.birthday_letters SET choice=pick WHERE token=link RETURNING * INTO b;
 END IF;
 SELECT name INTO store FROM public.sellers WHERE id=b.seller_id;
 RETURN jsonb_build_object('store',store,'invite',b.season=0,'saved',b.month_day IS NOT NULL,'choice',b.choice,'pct',b.pct,'packages',b.packages,'expires',b.valid_until,'used',b.invoice_id IS NOT NULL,'code',upper(left(b.token::text,8)));
END $$;

CREATE FUNCTION public.till_birthday(mobile text) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object('token',b.token,'pct',b.pct,'bundle',b.packages->(b.choice-1),'coupon',b.choice=0)
 FROM app.birthday_letters b JOIN public.customers c ON c.id=b.customer_id AND c.seller_id=b.seller_id
 WHERE b.seller_id=app.require_seller() AND c.phone_norm=app.normalize_phone(mobile) AND c.erased_at IS NULL
 AND b.choice IS NOT NULL AND b.invoice_id IS NULL AND b.valid_until>now() ORDER BY b.valid_until LIMIT 1
$$;
CREATE FUNCTION public.birthday_sale(p jsonb, link uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); b app.birthday_letters%ROWTYPE; line jsonb; subtotal numeric:=0; r jsonb; bundle jsonb;
BEGIN
 SELECT l.* INTO b FROM app.birthday_letters l JOIN public.customers c ON c.id=l.customer_id AND c.seller_id=sid
 WHERE l.seller_id=sid AND l.token=link AND c.phone_norm=app.normalize_phone(p->>'phone') AND c.erased_at IS NULL FOR UPDATE OF l;
 IF NOT FOUND OR b.choice IS NULL THEN RAISE EXCEPTION 'هدیه برای این مشتری فعال نیست.'; END IF;
 IF b.invoice_id IS NOT NULL AND b.sale_key=p->>'idempotency_key' THEN RETURN public.quick_sale(p); END IF;
 IF b.invoice_id IS NOT NULL OR b.valid_until<=now() THEN RAISE EXCEPTION 'هدیه مصرف شده یا منقضی است.'; END IF;
 IF b.choice=0 THEN
  SELECT sum(round((i->>'unit_price')::numeric)*(i->>'quantity')::int) INTO subtotal FROM jsonb_array_elements(p->'items') i;
 ELSE
  bundle:=b.packages->(b.choice-1);
  FOR line IN SELECT value FROM jsonb_array_elements(bundle) LOOP
   IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(p->'items') i WHERE i->>'product_id'=line->>'id' AND (i->>'quantity')::int>=1 AND (i->>'unit_price')::numeric=(line->>'price')::numeric) THEN RAISE EXCEPTION 'اقلام و قیمت بسته باید با پیشنهاد مشتری یکسان باشند.'; END IF;
   subtotal:=subtotal+(line->>'price')::numeric;
  END LOOP;
 END IF;
 IF coalesce(subtotal,0)<=0 THEN RAISE EXCEPTION 'مبلغ کالا معتبر نیست.'; END IF;
 r:=public.quick_sale(p||jsonb_build_object('discount_amount',round(subtotal*b.pct/100)));
 IF (r->>'reused')::boolean OR (r->>'customer_id')::uuid IS DISTINCT FROM b.customer_id THEN RAISE EXCEPTION 'این فاکتور برای هدیه قابل استفاده نیست.'; END IF;
 UPDATE app.birthday_letters SET invoice_id=(r->>'invoice_id')::uuid,sale_key=p->>'idempotency_key' WHERE token=link;
 RETURN r;
END $$;
CREATE FUNCTION public.birthday_unsubscribe(link uuid) RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path='' AS $$
 SELECT set_config('app.consent_source','opt_out_link',true);
 UPDATE public.customers c SET consent_sms=false FROM app.birthday_letters b
 WHERE b.token=link AND b.attempts>0 AND b.phone_norm=c.phone_norm AND b.seller_id=c.seller_id AND b.customer_id=c.id AND c.erased_at IS NULL
$$;
REVOKE ALL ON FUNCTION public.birthday_unsubscribe(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.birthday_unsubscribe(uuid) TO app_public_actions;
REVOKE ALL ON FUNCTION public.birthday_link(uuid,int,int,int) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.queue_birthday_letters(date,int,int,boolean,date[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.till_birthday(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.finish_birthday_letter(uuid,int,boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.save_birthday_plan(boolean,numeric,int,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.claim_birthday_letters(timestamptz,int) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.birthday_plan() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.birthday_sale(jsonb,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.birthday_plan() TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_birthday_plan(boolean,numeric,int,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.till_birthday(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.birthday_sale(jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.queue_birthday_letters(date,int,int,boolean,date[]) TO app_worker;
GRANT EXECUTE ON FUNCTION public.claim_birthday_letters(timestamptz,int) TO app_worker;
GRANT EXECUTE ON FUNCTION public.finish_birthday_letter(uuid,int,boolean) TO app_worker;
GRANT EXECUTE ON FUNCTION public.birthday_plan() TO app_worker;
GRANT EXECUTE ON FUNCTION public.birthday_link(uuid,int,int,int) TO app_public_actions;
GRANT CREATE ON SCHEMA public TO app_definer;
ALTER FUNCTION public.birthday_plan() OWNER TO app_definer;
ALTER FUNCTION public.save_birthday_plan(boolean,numeric,int,jsonb) OWNER TO app_definer;
ALTER FUNCTION public.queue_birthday_letters(date,int,int,boolean,date[]) OWNER TO app_definer;
ALTER FUNCTION public.claim_birthday_letters(timestamptz,int) OWNER TO app_definer;
ALTER FUNCTION public.finish_birthday_letter(uuid,int,boolean) OWNER TO app_definer;
ALTER FUNCTION public.till_birthday(text) OWNER TO app_definer;
ALTER FUNCTION public.birthday_sale(jsonb,uuid) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
-- +migrate Down
DROP FUNCTION public.birthday_unsubscribe(uuid);
DROP FUNCTION public.birthday_link(uuid,int,int,int);
DROP FUNCTION public.birthday_plan();
DROP FUNCTION public.birthday_sale(jsonb,uuid);
DROP FUNCTION public.claim_birthday_letters(timestamptz,int);
DROP FUNCTION public.finish_birthday_letter(uuid,int,boolean);
DROP FUNCTION public.queue_birthday_letters(date,int,int,boolean,date[]);
DROP FUNCTION public.save_birthday_plan(boolean,numeric,int,jsonb);
DROP FUNCTION public.till_birthday(text);
DROP TABLE app.birthday_letters, app.birthday_plans;
