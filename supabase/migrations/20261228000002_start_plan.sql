-- +migrate Up
ALTER TABLE public.launch_goals ADD COLUMN duration integer NOT NULL DEFAULT 30 CHECK(duration BETWEEN 30 AND 365),
 ADD COLUMN open_days integer CHECK(open_days BETWEEN 1 AND duration);
GRANT INSERT(duration,open_days) ON public.launch_goals TO authenticated;
ALTER TABLE public.shop_work ADD COLUMN instruction text CHECK(length(instruction)<=480);
GRANT INSERT(instruction) ON public.shop_work TO authenticated;

-- Append corrections. Only the latest entry per store and trading date is used.
CREATE TABLE public.trade_checks(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 id uuid NOT NULL DEFAULT gen_random_uuid(),
 checked timestamptz NOT NULL DEFAULT clock_timestamp(),
 author uuid NOT NULL DEFAULT app.current_user_id(),
 day date NOT NULL,
 state text NOT NULL CHECK(state IN ('closed','none','visited','missing','offline','recorded')),
 PRIMARY KEY(seller_id,id));
CREATE INDEX trade_check_latest ON public.trade_checks(seller_id,day DESC,checked DESC);
ALTER TABLE public.trade_checks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.trade_checks FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(day,state) ON public.trade_checks TO authenticated;
CREATE POLICY trade_checks_read ON public.trade_checks FOR SELECT TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND ((SELECT app.claimed_membership_role()) IN ('owner','staff') OR (SELECT app.shop_guide())));
CREATE POLICY trade_checks_add ON public.trade_checks FOR INSERT TO authenticated WITH CHECK(
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND
 (SELECT app.claimed_membership_role()) IN ('owner','staff') AND
 day BETWEEN (now() AT TIME ZONE app.business_tz())::date-1 AND (now() AT TIME ZONE app.business_tz())::date);
CREATE TRIGGER trade_checks_guard BEFORE INSERT OR DELETE OR UPDATE ON public.trade_checks FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER trade_checks_tenant BEFORE INSERT ON public.trade_checks FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER trade_checks_log AFTER INSERT ON public.trade_checks FOR EACH ROW EXECUTE FUNCTION app.audit_row('trade_checks','seller_id','id,day,state');
-- +migrate Down
DO $$ BEGIN IF (EXISTS(SELECT FROM public.trade_checks) OR EXISTS(SELECT FROM public.launch_goals WHERE duration<>30 OR open_days IS NOT NULL) OR EXISTS(SELECT FROM public.shop_work WHERE instruction IS NOT NULL)) AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN RAISE EXCEPTION 'start plan data exists'; END IF; END $$;
DROP TABLE public.trade_checks;
ALTER TABLE public.shop_work DROP COLUMN instruction;
ALTER TABLE public.launch_goals DROP COLUMN duration,DROP COLUMN open_days;
