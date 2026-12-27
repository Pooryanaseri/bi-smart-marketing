-- +migrate Up
-- Learn only from cohorts with a full 180 days of observation.
CREATE OR REPLACE FUNCTION app.purchase_window(d date) RETURNS integer LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 WITH profile AS MATERIALIZED (SELECT app.growth_model(d)->>'mode' mode),
 leads AS (SELECT customer_id,min(created_at) asked FROM public.inquiries
 WHERE seller_id=app.current_seller_id() AND created_at>=app.day_start(d-730) AND created_at<app.day_start(d-180)
 GROUP BY customer_id),
 times AS (SELECT ceil(extract(epoch from (b.first_at-l.asked))/86400)::int lag_days
 FROM leads l JOIN public.customers c ON c.id=l.customer_id AND c.erased_at IS NULL
 JOIN (SELECT customer_id,min(purchased_at) first_at FROM public.v_valid_invoices
 WHERE seller_id=app.current_seller_id() AND status='completed' AND purchased_at<app.day_start(d) GROUP BY customer_id) b USING(customer_id)
 WHERE b.first_at>=l.asked AND b.first_at<l.asked+interval '180 days')
 SELECT CASE WHEN count(*)>=12 THEN least(180,greatest(
 CASE (SELECT mode FROM profile) WHEN 'project' THEN 30 WHEN 'rare' THEN 21 WHEN 'once' THEN 21 ELSE 7 END,
 percentile_disc(0.9) WITHIN GROUP(ORDER BY lag_days)+1))
 ELSE CASE (SELECT mode FROM profile) WHEN 'project' THEN 90 WHEN 'once' THEN 60 WHEN 'rare' THEN 60 ELSE 7 END END FROM times
$$;

ALTER TABLE public.acquisition_plans ADD COLUMN tracking boolean NOT NULL DEFAULT false,
 ADD COLUMN measure_days integer CHECK(measure_days BETWEEN 7 AND 180);
UPDATE public.acquisition_plans SET measure_days=CASE WHEN spec->>'measureDays' IN ('7','60','90') THEN (spec->>'measureDays')::int ELSE 7 END;
ALTER TABLE public.acquisition_plans ALTER COLUMN measure_days SET NOT NULL;
CREATE FUNCTION app.plan_window_guard() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF TG_OP='INSERT' THEN
   NEW.measure_days:=app.purchase_window((NEW.started AT TIME ZONE app.business_tz())::date);
 ELSIF NEW.tracking IS DISTINCT FROM OLD.tracking AND
 (OLD.tracking OR OLD.ends>=(now() AT TIME ZONE app.business_tz())::date OR OLD.closed IS NOT NULL) THEN
   RAISE EXCEPTION 'دوره اجرای برنامه هنوز تمام نشده است.';
 END IF;
 RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION app.plan_window_guard() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER plan_window_guard BEFORE INSERT OR UPDATE OF tracking ON public.acquisition_plans FOR EACH ROW EXECUTE FUNCTION app.plan_window_guard();
GRANT UPDATE(tracking) ON public.acquisition_plans TO authenticated;
DROP INDEX public.acquisition_one_active;
CREATE UNIQUE INDEX acquisition_one_active ON public.acquisition_plans(seller_id) WHERE closed IS NULL AND NOT tracking;
CREATE INDEX acquisition_cohorts ON public.acquisition_plans(seller_id,started,ends);
CREATE TABLE public.owner_value_costs(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 through_day date NOT NULL,fee bigint NOT NULL CHECK(fee BETWEEN 0 AND 1000000000000),
 extra bigint NOT NULL CHECK(extra BETWEEN 0 AND 1000000000000),
 PRIMARY KEY(seller_id,through_day));
ALTER TABLE public.owner_value_costs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.owner_value_costs FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(through_day,fee,extra),UPDATE(fee,extra) ON public.owner_value_costs TO authenticated;
CREATE POLICY value_owner ON public.owner_value_costs FOR ALL TO authenticated USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE TRIGGER value_guard BEFORE INSERT OR UPDATE OR DELETE ON public.owner_value_costs FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER value_tenant BEFORE INSERT OR UPDATE ON public.owner_value_costs FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER value_audit AFTER INSERT OR UPDATE ON public.owner_value_costs FOR EACH ROW EXECUTE FUNCTION app.audit_row('owner_value_costs','seller_id','through_day,fee,extra');

-- +migrate Down
DROP INDEX public.acquisition_one_active;
CREATE UNIQUE INDEX acquisition_one_active ON public.acquisition_plans(seller_id) WHERE closed IS NULL;
DROP INDEX public.acquisition_cohorts;
DROP TRIGGER plan_window_guard ON public.acquisition_plans;
DROP FUNCTION app.plan_window_guard();
ALTER TABLE public.acquisition_plans DROP COLUMN tracking,DROP COLUMN measure_days;
DROP TABLE public.owner_value_costs;
CREATE OR REPLACE FUNCTION app.purchase_window(d date) RETURNS integer LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT CASE app.growth_model(d)->>'mode' WHEN 'project' THEN 90 WHEN 'once' THEN 60 WHEN 'rare' THEN 60 ELSE 7 END
$$;
