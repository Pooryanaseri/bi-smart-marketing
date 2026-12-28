-- +migrate Up
CREATE TABLE public.launch_goals(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 started date NOT NULL DEFAULT (now() AT TIME ZONE app.business_tz())::date,
 entered_by uuid NOT NULL DEFAULT app.current_user_id(),
 kind text NOT NULL CHECK(kind IN ('new','existing','limited')),
 barrier text NOT NULL CHECK(barrier IN ('unknown','reach','convert','basket','return','stock','full')),
 target bigint NOT NULL CHECK(target BETWEEN 1 AND 10000000000000),
 baseline bigint CHECK(baseline>0),capacity bigint CHECK(capacity>0),desired bigint CHECK(desired>0),
 breakeven bigint CHECK(breakeven>0),ticket bigint CHECK(ticket>0),
 PRIMARY KEY(seller_id,started));
ALTER TABLE public.launch_goals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.launch_goals FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(kind,barrier,target,baseline,capacity,desired,breakeven,ticket) ON public.launch_goals TO authenticated;
CREATE POLICY launch_access ON public.launch_goals FOR ALL TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND (
 (SELECT app.claimed_membership_role())='owner' OR ((SELECT app.shop_guide()) AND EXISTS(
 SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id()
 AND m.role='support' AND m.status='active' AND NOT (m.support_blocks && ARRAY['goal','finance','reports','sales','tasks'])))))
 WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND (
 (SELECT app.claimed_membership_role())='owner' OR ((SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()) AND EXISTS(
 SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id()
 AND m.role='support' AND m.status='active' AND NOT (m.support_blocks && ARRAY['goal','finance','reports','sales','tasks'])))));
CREATE TRIGGER launch_guard BEFORE INSERT OR DELETE OR UPDATE ON public.launch_goals FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER launch_tenant BEFORE INSERT ON public.launch_goals FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER launch_log AFTER INSERT ON public.launch_goals FOR EACH ROW EXECUTE FUNCTION app.audit_row('launch_goals','seller_id','started,kind,target,barrier');
ALTER TABLE public.shop_work DROP CONSTRAINT shop_work_task_check, ADD CONSTRAINT shop_work_task_check CHECK(task IN ('capture','listen','stock','fit','budget','quote','booking','intro','source','terms','offer','review','setup','handoff','basket','display'));
ALTER TABLE public.first_month DROP CONSTRAINT first_month_task_check, ADD CONSTRAINT first_month_task_check CHECK(task IN ('listen','source','display','offer','margin','review','record','visit','partner','stock','quote','basket'));
-- +migrate Down
DO $$ BEGIN IF (EXISTS(SELECT FROM public.launch_goals) OR EXISTS(SELECT FROM public.shop_work WHERE task IN ('basket','display')) OR EXISTS(SELECT FROM public.first_month WHERE task='basket')) AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN RAISE EXCEPTION 'launch goal history exists'; END IF; END $$;
ALTER TABLE public.first_month DROP CONSTRAINT first_month_task_check, ADD CONSTRAINT first_month_task_check CHECK(task IN ('listen','source','display','offer','margin','review','record','visit','partner','stock','quote')) NOT VALID;
ALTER TABLE public.shop_work DROP CONSTRAINT shop_work_task_check, ADD CONSTRAINT shop_work_task_check CHECK(task IN ('capture','listen','stock','fit','budget','quote','booking','intro','source','terms','offer','review','setup','handoff')) NOT VALID;
DROP TABLE public.launch_goals;
