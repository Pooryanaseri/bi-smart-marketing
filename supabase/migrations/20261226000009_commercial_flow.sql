-- +migrate Up
CREATE FUNCTION app.purchase_window(d date) RETURNS integer LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT CASE app.growth_model(d)->>'mode' WHEN 'project' THEN 90 WHEN 'once' THEN 60 WHEN 'rare' THEN 60 ELSE 7 END
$$;
REVOKE ALL ON FUNCTION app.purchase_window(date) FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.purchase_window(date) TO authenticated,app_definer;

CREATE TABLE public.growth_steps(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 started timestamptz NOT NULL DEFAULT now(), day date NOT NULL DEFAULT (now() at time zone app.business_tz())::date,
 task text NOT NULL CHECK(task IN ('due','identity','goal','trial','plan','return','start','check','capture','review')),
 result text NOT NULL CHECK(result IN ('done','blocked','helpful','failed')),
 PRIMARY KEY(seller_id,day,task));
ALTER TABLE public.growth_steps ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.growth_steps FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(task,result),UPDATE(result) ON public.growth_steps TO authenticated;
CREATE POLICY steps_owner ON public.growth_steps FOR ALL TO authenticated USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE POLICY steps_ops ON public.growth_steps FOR SELECT TO authenticated USING((SELECT public.am_operator()));
CREATE TRIGGER steps_guard BEFORE INSERT OR UPDATE OR DELETE ON public.growth_steps FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER steps_tenant BEFORE INSERT OR UPDATE ON public.growth_steps FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER steps_audit AFTER INSERT OR UPDATE ON public.growth_steps FOR EACH ROW EXECUTE FUNCTION app.audit_row('growth_steps','seller_id','day,task,result');

CREATE TABLE public.service_months(
 store_id uuid REFERENCES public.sellers(id) NOT NULL, period date NOT NULL CHECK(extract(day from period)=1),
 agent text NOT NULL CHECK(length(btrim(agent)) BETWEEN 1 AND 60),
 earned bigint NOT NULL CHECK(earned BETWEEN 0 AND 1000000000000),
 marketing bigint NOT NULL CHECK(marketing BETWEEN 0 AND 1000000000000),
 other_cost bigint NOT NULL CHECK(other_cost BETWEEN 0 AND 1000000000000),
 minutes integer NOT NULL CHECK(minutes BETWEEN 0 AND 44640),
 hourly bigint NOT NULL CHECK(hourly BETWEEN 0 AND 1000000000),
 renewal text NOT NULL CHECK(renewal IN ('new','renewed','lost','ongoing')),
 pilot boolean NOT NULL DEFAULT false,
 PRIMARY KEY(store_id,period));
ALTER TABLE public.service_months ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.service_months FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT,UPDATE(agent,earned,marketing,other_cost,minutes,hourly,renewal,pilot) ON public.service_months TO authenticated;
CREATE POLICY service_ops ON public.service_months FOR ALL TO authenticated USING((SELECT public.am_operator())) WITH CHECK((SELECT public.am_operator()));
CREATE TRIGGER service_audit AFTER INSERT OR UPDATE ON public.service_months FOR EACH ROW EXECUTE FUNCTION app.audit_row('service_months','store_id','period,renewal,minutes,pilot');
CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS MATERIALIZED (SELECT app.growth_model(p_as_of) m)
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm_fast(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN cfg
  WHERE m->>'mode' NOT IN ('project','once')
    AND (m->>'mode'<>'rare' OR r.recency_days >= (m->>'cycle')::integer)
    AND r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;


-- +migrate Down
CREATE OR REPLACE FUNCTION public.call_list(p_as_of date, p_limit integer DEFAULT 5)
 RETURNS TABLE(customer_id uuid, name text, code text, phone text, days_since integer, usual_days integer, year_spend numeric,
               year_profit numeric, orders integer, favourite text, score numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT r.customer_id, coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code), cu.code, cu.phone,
         r.recency_days, round(r.ipi_days)::integer, round(r.monetary), round(r.net_profit), r.lifetime_orders,
         (SELECT pc.name FROM public.invoice_items it
            JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
            JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
            JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
           WHERE it.seller_id = cu.seller_id AND i.customer_id = cu.id
           GROUP BY pc.name ORDER BY sum(it.quantity * it.unit_price) DESC LIMIT 1),
         round(r.monetary * coalesce(r.churn_probability, 0.5), 0)
  FROM public.customer_rfm_fast(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  WHERE r.lifetime_orders >= 2 AND r.ipi_days > 0
    AND r.recency_days > 1.5 * r.ipi_days AND r.recency_days <= 4 * r.ipi_days
    AND cu.marketing_consent AND NOT cu.archived_for_marketing AND cu.erased_at IS NULL AND coalesce(cu.phone, '') <> ''
    AND NOT EXISTS (SELECT 1 FROM public.call_logs l WHERE l.seller_id = cu.seller_id AND l.customer_id = cu.id
                     AND (l.called_at > app.day_start(p_as_of) - interval '14 days'
                          OR (l.outcome IN ('not_interested', 'wrong_number') AND l.called_at > app.day_start(p_as_of) - interval '90 days')))
  ORDER BY 11 DESC, r.customer_id
  LIMIT greatest(least(coalesce(p_limit, 5), 20), 1)
$function$;


DROP TABLE public.service_months, public.growth_steps;
DROP FUNCTION app.purchase_window(date);
