-- +migrate Up
-- One shared instruction per shop. Never store customer data or the owner's private journal.
CREATE TABLE public.shop_work(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 id uuid NOT NULL DEFAULT gen_random_uuid(),
 opened timestamptz NOT NULL DEFAULT now(),
 assigned_by uuid NOT NULL DEFAULT app.current_user_id(),
 target text NOT NULL CHECK(target IN ('counter','support')),
 task text NOT NULL CHECK(task IN ('capture','listen','stock','fit','budget','quote','booking','intro','source','terms','offer','review','setup','handoff')),
 result text CHECK(result IN ('done','blocked','replace')),
 closed timestamptz, finished_by uuid,
 PRIMARY KEY(seller_id,id),
 CHECK((result IS NULL)=(closed IS NULL) AND (result IS NULL)=(finished_by IS NULL)),
 CHECK(target='support' OR task NOT IN ('setup','review','handoff','intro')));
CREATE UNIQUE INDEX shop_work_active ON public.shop_work(seller_id) WHERE result IS NULL;
CREATE INDEX shop_work_recent ON public.shop_work(seller_id,opened DESC);
ALTER TABLE public.shop_work ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shop_work FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(task,target),UPDATE(result) ON public.shop_work TO authenticated;

CREATE FUNCTION app.shop_guide() RETURNS boolean LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE WHEN app.claimed_membership_role()='support' AND NOT (app.current_claims() ? 'monitor_visit')
 THEN public.growth_read('inbox') IS NOT NULL AND EXISTS(
 SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id()
 AND m.role='support' AND m.status='active' AND NOT (m.support_blocks && ARRAY['customers','marketing','products','settings']))
 ELSE false END
$$;
REVOKE ALL ON FUNCTION app.shop_guide() FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.shop_guide() TO authenticated;
CREATE POLICY shop_work_read ON public.shop_work FOR SELECT TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND (
 (SELECT app.claimed_membership_role())='owner' OR (target='counter' AND (SELECT app.claimed_membership_role())='staff')
 OR (SELECT app.shop_guide())));
CREATE POLICY shop_work_add ON public.shop_work FOR INSERT TO authenticated WITH CHECK(
 seller_id=(SELECT app.current_seller_id()) AND (SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()));
CREATE POLICY shop_work_finish ON public.shop_work FOR UPDATE TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND result IS NULL AND NOT (app.current_claims() ? 'monitor_visit') AND
 ((target='counter' AND (SELECT app.claimed_membership_role()) IN ('owner','staff')) OR
 ((SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()))))
 WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND result IS NOT NULL AND
 ((target='counter' AND result<>'replace' AND (SELECT app.claimed_membership_role()) IN ('owner','staff')) OR
 ((target='support' OR result='replace') AND (SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()))));
CREATE FUNCTION app.close_shop_work() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 NEW.closed:=now(); NEW.finished_by:=app.current_user_id(); RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION app.close_shop_work() FROM PUBLIC,anon,authenticated,app_worker,app_public_actions;
CREATE TRIGGER shop_work_close BEFORE UPDATE ON public.shop_work FOR EACH ROW EXECUTE FUNCTION app.close_shop_work();
CREATE TRIGGER shop_work_guard BEFORE INSERT OR UPDATE OR DELETE ON public.shop_work FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER shop_work_tenant BEFORE INSERT OR UPDATE ON public.shop_work FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER shop_work_log AFTER INSERT OR UPDATE ON public.shop_work FOR EACH ROW EXECUTE FUNCTION app.audit_row('shop_work','seller_id','target,task,result,finished_by');
-- +migrate Down
DROP TABLE public.shop_work;
DROP FUNCTION app.close_shop_work();
DROP FUNCTION app.shop_guide();
