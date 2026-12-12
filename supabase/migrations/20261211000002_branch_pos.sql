-- +migrate Up
CREATE TABLE app.pos_branches (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), seller_id uuid NOT NULL REFERENCES public.sellers(id),
 name text NOT NULL CHECK (length(trim(name)) BETWEEN 1 AND 80), UNIQUE(seller_id,name), UNIQUE(seller_id,id)
);
CREATE TABLE app.pos_devices (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), credential uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 seller_id uuid NOT NULL, branch_id uuid NOT NULL, name text NOT NULL CHECK(length(trim(name)) BETWEEN 1 AND 80),
 active boolean NOT NULL DEFAULT true, UNIQUE(seller_id,id),
 FOREIGN KEY(seller_id,branch_id) REFERENCES app.pos_branches(seller_id,id)
);
CREATE TABLE app.pos_sales (
 invoice_id uuid PRIMARY KEY, seller_id uuid NOT NULL, device_id uuid NOT NULL, cashier_id uuid NOT NULL,
 FOREIGN KEY(seller_id,device_id) REFERENCES app.pos_devices(seller_id,id),
 FOREIGN KEY(seller_id,invoice_id) REFERENCES public.invoices(seller_id,id)
);
CREATE INDEX pos_sales_device ON app.pos_sales(seller_id,device_id);
ALTER TABLE app.pos_branches ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.pos_devices ENABLE ROW LEVEL SECURITY;
ALTER TABLE app.pos_sales ENABLE ROW LEVEL SECURITY;
CREATE POLICY pos_branches_tenant ON app.pos_branches TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
CREATE POLICY pos_devices_tenant ON app.pos_devices TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
CREATE POLICY pos_sales_tenant ON app.pos_sales TO app_definer USING(seller_id=app.current_seller_id()) WITH CHECK(seller_id=app.current_seller_id());
GRANT SELECT,INSERT ON app.pos_branches,app.pos_devices,app.pos_sales TO app_definer;
GRANT UPDATE(active) ON app.pos_devices TO app_definer;

CREATE FUNCTION public.pos_add_branch(label text) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result uuid;
BEGIN
 PERFORM app.acc_require_owner();
 INSERT INTO app.pos_branches(seller_id,name) VALUES(app.require_seller(),trim(label)) RETURNING id INTO result;
 RETURN result;
END $$;
CREATE FUNCTION public.pos_bind_device(branch uuid,label text) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE result uuid;
BEGIN
 PERFORM app.acc_require_owner();
 INSERT INTO app.pos_devices(seller_id,branch_id,name) VALUES(app.require_seller(),branch,trim(label)) RETURNING credential INTO result;
 RETURN result;
END $$;
CREATE FUNCTION public.pos_revoke_device(device uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM app.acc_require_owner();
 UPDATE app.pos_devices SET active=false WHERE id=device AND seller_id=app.require_seller();
END $$;
CREATE FUNCTION public.pos_station(secret uuid) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object('branch',b.name,'device',d.name) FROM app.pos_devices d JOIN app.pos_branches b ON b.id=d.branch_id
 WHERE d.seller_id=app.require_seller() AND d.credential=secret AND d.active
$$;
CREATE FUNCTION public.pos_sale(secret uuid, p jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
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
CREATE FUNCTION public.pos_overview() RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE sid uuid:=app.require_seller(); result jsonb;
BEGIN
 PERFORM app.acc_require_owner();
 WITH sales AS (
   SELECT d.branch_id,i.customer_id,i.total_amount FROM public.v_valid_invoices i
   LEFT JOIN app.pos_sales s ON s.invoice_id=i.id AND s.seller_id=sid LEFT JOIN app.pos_devices d ON d.id=s.device_id
   WHERE i.seller_id=sid AND i.status='completed'
 ), summary AS (
   SELECT branch_id,grouping(branch_id) AS overall,count(*) AS invoices,count(DISTINCT customer_id) AS customers,
   sum(total_amount) AS amount FROM sales GROUP BY GROUPING SETS ((branch_id),())
 )
 SELECT jsonb_build_object('branches',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',b.id,'name',b.name,
 'invoices',coalesce(t.invoices,0),'amount',coalesce(t.amount,0),'customers',coalesce(t.customers,0)) ORDER BY b.name),'[]') FROM app.pos_branches b LEFT JOIN summary t ON t.branch_id=b.id AND t.overall=0 WHERE b.seller_id=sid),
 'total',(SELECT to_jsonb(t) FROM summary t WHERE overall=1),'other',(SELECT to_jsonb(t) FROM summary t WHERE overall=0 AND branch_id IS NULL),
 'devices',(SELECT coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'branch',b.name) ORDER BY b.name,d.name),'[]') FROM app.pos_devices d JOIN app.pos_branches b ON b.id=d.branch_id WHERE d.seller_id=sid AND d.active)) INTO result;
 RETURN result;
END $$;
GRANT CREATE ON SCHEMA public TO app_definer;
REVOKE ALL ON FUNCTION public.pos_add_branch(text) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_add_branch(text) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_add_branch(text) TO authenticated;
REVOKE ALL ON FUNCTION public.pos_bind_device(uuid,text) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_bind_device(uuid,text) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_bind_device(uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.pos_revoke_device(uuid) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_revoke_device(uuid) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_revoke_device(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.pos_station(uuid) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_station(uuid) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_station(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.pos_sale(uuid,jsonb) FROM PUBLIC,anon;
ALTER FUNCTION public.pos_sale(uuid,jsonb) OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_sale(uuid,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.pos_overview() FROM PUBLIC,anon;
ALTER FUNCTION public.pos_overview() OWNER TO app_definer;
GRANT EXECUTE ON FUNCTION public.pos_overview() TO authenticated;
REVOKE CREATE ON SCHEMA public FROM app_definer;
-- +migrate Down
DROP FUNCTION public.pos_add_branch(text);
DROP FUNCTION public.pos_bind_device(uuid,text);
DROP FUNCTION public.pos_revoke_device(uuid);
DROP FUNCTION public.pos_station(uuid);
DROP FUNCTION public.pos_sale(uuid,jsonb);
DROP FUNCTION public.pos_overview();
DROP TABLE app.pos_sales,app.pos_devices,app.pos_branches;
