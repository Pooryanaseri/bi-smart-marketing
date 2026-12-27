-- +migrate Up
CREATE TABLE public.first_month (
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 day date NOT NULL DEFAULT (now() AT TIME ZONE app.business_tz())::date,
 trade text CHECK(trade IN ('fashion','grocery','beauty','cafe','gold','home','service','project','credit','other')),
 concern text CHECK(concern IN ('reach','convert','return','margin','unsure')),
 minutes smallint CHECK(minutes IN (1,3,5)),
 task text CHECK(task IN ('listen','source','display','offer','margin','review','record','visit','partner','stock','quote')),
 result text CHECK(result IN ('done','later','blocked')),
 PRIMARY KEY(seller_id,day),
 CHECK((task IS NULL)=(result IS NULL)),
 CHECK((trade IS NULL)=(concern IS NULL) AND (minutes IS NULL)=(concern IS NULL)),
 CHECK(result IS NOT NULL OR concern IS NOT NULL));
ALTER TABLE public.first_month ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.first_month FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(trade,concern,minutes,task,result),UPDATE(trade,concern,minutes,task,result) ON public.first_month TO authenticated;
CREATE POLICY first_owner ON public.first_month FOR ALL TO authenticated
 USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner')
 WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND day=(now() AT TIME ZONE app.business_tz())::date);
CREATE TRIGGER first_guard BEFORE INSERT OR UPDATE OR DELETE ON public.first_month FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER first_tenant BEFORE INSERT OR UPDATE ON public.first_month FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER first_audit AFTER INSERT OR UPDATE ON public.first_month FOR EACH ROW EXECUTE FUNCTION app.audit_row('first_month','seller_id','day,trade,concern,minutes,task,result');
-- +migrate Down
DROP TABLE public.first_month;
