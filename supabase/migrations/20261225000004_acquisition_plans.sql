-- +migrate Up
CREATE TABLE public.acquisition_plans (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 started timestamptz NOT NULL DEFAULT now(),
 ends date NOT NULL,
 spec jsonb NOT NULL CHECK (jsonb_typeof(spec)='object' AND octet_length(spec::text)<=8192),
 revision integer NOT NULL DEFAULT 0 CHECK(revision>=0),
 reach bigint CHECK(reach BETWEEN 0 AND 1000000000),
 spent bigint CHECK(spent BETWEEN 0 AND 10000000000000),
 closed timestamptz,
 decision text CHECK(decision IN ('stop','adapt','repeat')),
 review jsonb,
 CHECK ((closed IS NULL AND decision IS NULL AND review IS NULL) OR
        (closed IS NOT NULL AND decision IS NOT NULL AND review IS NOT NULL AND octet_length(review::text)<=8192)),
 UNIQUE(seller_id,id)
);
CREATE UNIQUE INDEX acquisition_one_active ON public.acquisition_plans(seller_id) WHERE closed IS NULL;
CREATE INDEX acquisition_history ON public.acquisition_plans(seller_id,started DESC);
CREATE TABLE public.acquisition_replies (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 plan_id uuid NOT NULL,
 customer_id uuid NOT NULL,
 created_at timestamptz NOT NULL DEFAULT now(),
 FOREIGN KEY(seller_id,plan_id) REFERENCES public.acquisition_plans(seller_id,id) ON DELETE CASCADE,
 FOREIGN KEY(seller_id,customer_id) REFERENCES public.customers(seller_id,id) ON DELETE CASCADE,
 UNIQUE(seller_id,plan_id,customer_id)
);

ALTER TABLE public.acquisition_plans ENABLE ROW LEVEL SECURITY;
CREATE POLICY acquisition_plans_owner ON public.acquisition_plans FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
REVOKE ALL ON public.acquisition_plans FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.acquisition_plans TO authenticated;
CREATE TRIGGER acquisition_plans_seller BEFORE INSERT OR UPDATE ON public.acquisition_plans FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

ALTER TABLE public.acquisition_replies ENABLE ROW LEVEL SECURITY;
CREATE POLICY acquisition_replies_owner ON public.acquisition_replies FOR ALL TO authenticated USING (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
REVOKE ALL ON public.acquisition_replies FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.acquisition_replies TO authenticated;
CREATE TRIGGER acquisition_replies_seller BEFORE INSERT OR UPDATE ON public.acquisition_replies FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();

GRANT INSERT(ends,spec),UPDATE(revision,reach,spent,closed,decision,review) ON public.acquisition_plans TO authenticated;
GRANT INSERT(plan_id,customer_id) ON public.acquisition_replies TO authenticated;
CREATE TRIGGER zz_acquisition_plans_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.acquisition_plans FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER zz_acquisition_replies_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.acquisition_replies FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER acquisition_plans_audit AFTER INSERT OR UPDATE ON public.acquisition_plans FOR EACH ROW EXECUTE FUNCTION app.audit_row('acquisition_plans','seller_id','revision,reach,spent,ends,closed,decision');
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

-- +migrate Down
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
    VALUES (f.seller_id, 'W-' || upper(substr(md5(gen_random_uuid()::text), 1, 8)), v_name, v_phone, 'direct', 'ویترین آنلاین')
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

DO $$ BEGIN
 IF EXISTS(SELECT FROM public.acquisition_plans) AND current_setting('migrate.allow_data_loss',true) IS DISTINCT FROM 'on' THEN
 RAISE EXCEPTION 'acquisition plans contain data'; END IF;
END $$;
DROP TABLE public.acquisition_replies;
DROP TABLE public.acquisition_plans;
