-- +migrate Up
-- Incomplete interviews never enter the reporting or goal history.
CREATE TABLE public.discovery_drafts(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 author uuid NOT NULL DEFAULT app.current_user_id(),id uuid NOT NULL DEFAULT gen_random_uuid(),
 saved timestamptz NOT NULL DEFAULT clock_timestamp(),base uuid,
 answers jsonb NOT NULL CHECK(jsonb_typeof(answers)='object' AND octet_length(answers::text)<=24000),
 PRIMARY KEY(seller_id,author),FOREIGN KEY(seller_id,base) REFERENCES public.store_interviews(seller_id,id));
ALTER TABLE public.discovery_drafts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.discovery_drafts FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(base,answers),UPDATE(answers,id,saved,base),DELETE ON public.discovery_drafts TO authenticated;
CREATE POLICY draft_own ON public.discovery_drafts TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND author=(SELECT app.current_user_id()) AND (SELECT app.shop_guide()) AND
 EXISTS(SELECT FROM public.seller_members m WHERE m.user_id=app.current_user_id() AND m.seller_id=app.current_seller_id() AND m.role='support' AND m.status='active' AND NOT(m.support_blocks && ARRAY['goal','finance','reports','sales','tasks'])))
 WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND author=(SELECT app.current_user_id()) AND (SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()));
CREATE TRIGGER discovery_guard BEFORE INSERT OR DELETE OR UPDATE ON public.discovery_drafts FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER discovery_tenant BEFORE INSERT OR UPDATE ON public.discovery_drafts FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER discovery_log AFTER INSERT OR UPDATE OR DELETE ON public.discovery_drafts FOR EACH ROW EXECUTE FUNCTION app.audit_row('discovery_drafts','seller_id','id,author');

-- The monitoring desk only gets coded findings, never private answers.
CREATE TABLE public.discovery_checks(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 author uuid NOT NULL DEFAULT app.current_user_id(), id uuid NOT NULL DEFAULT gen_random_uuid(),
 saved timestamptz NOT NULL DEFAULT clock_timestamp(),meeting_id uuid,
 phase text NOT NULL CHECK(phase IN ('draft','incomplete','check','ready','completed','running','reviewed')),
 score smallint NOT NULL CHECK(score BETWEEN 0 AND 100), flags integer NOT NULL CHECK(flags BETWEEN 0 AND 65535),
 PRIMARY KEY(seller_id,id),FOREIGN KEY(seller_id,meeting_id) REFERENCES public.store_interviews(seller_id,id));
CREATE INDEX discovery_recent ON public.discovery_checks(seller_id,author,saved DESC);
ALTER TABLE public.discovery_checks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.discovery_checks FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(meeting_id,phase,score,flags) ON public.discovery_checks TO authenticated;
CREATE POLICY checks_read ON public.discovery_checks FOR SELECT TO authenticated USING(
 (SELECT public.support_role_live()) IN ('admin','lead') OR
 (seller_id=(SELECT app.current_seller_id()) AND author=(SELECT app.current_user_id()) AND (SELECT app.shop_guide())));
CREATE POLICY checks_write ON public.discovery_checks FOR INSERT TO authenticated WITH CHECK(
 seller_id=(SELECT app.current_seller_id()) AND author=(SELECT app.current_user_id()) AND (SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data()));
CREATE TRIGGER discovery_checks_guard BEFORE INSERT OR DELETE OR UPDATE ON public.discovery_checks FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER discovery_checks_tenant BEFORE INSERT OR UPDATE ON public.discovery_checks FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER discovery_checks_log AFTER INSERT ON public.discovery_checks FOR EACH ROW EXECUTE FUNCTION app.audit_row('discovery_checks','seller_id','id,author,phase,score');

ALTER TABLE public.shop_work ADD COLUMN branch_scope text CHECK(length(branch_scope) BETWEEN 1 AND 80);
GRANT INSERT(branch_scope) ON public.shop_work TO authenticated;
GRANT CREATE ON SCHEMA public TO app_definer;
CREATE FUNCTION public.discovery_branches() RETURNS TABLE(name text) LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT b.name FROM app.pos_branches b WHERE b.seller_id=app.current_seller_id()
 AND app.claimed_membership_role() IN ('owner','support') AND EXISTS(SELECT FROM app.pos_devices d WHERE d.seller_id=b.seller_id AND d.branch_id=b.id AND d.active) ORDER BY b.name
$$;
ALTER FUNCTION public.discovery_branches() OWNER TO app_definer;
CREATE FUNCTION public.discovery_receipts(branch_name text) RETURNS TABLE(invoice_id uuid) LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT s.invoice_id FROM app.pos_branches b JOIN app.pos_devices d ON d.branch_id=b.id AND d.seller_id=b.seller_id
 JOIN app.pos_sales s ON s.device_id=d.id AND s.seller_id=d.seller_id
 WHERE b.seller_id=app.current_seller_id() AND b.name=branch_name AND app.claimed_membership_role() IN ('owner','support')
$$;
ALTER FUNCTION public.discovery_receipts(text) OWNER TO app_definer;
REVOKE CREATE ON SCHEMA public FROM app_definer;
REVOKE ALL ON FUNCTION public.discovery_branches(),public.discovery_receipts(text) FROM PUBLIC,anon,app_public_actions,app_worker;
GRANT EXECUTE ON FUNCTION public.discovery_branches(),public.discovery_receipts(text) TO authenticated;
-- +migrate Down
DO $$ BEGIN IF (EXISTS(SELECT FROM public.discovery_checks) OR EXISTS(SELECT FROM public.discovery_drafts) OR EXISTS(SELECT FROM public.shop_work WHERE branch_scope IS NOT NULL)) AND coalesce(current_setting('migrate.allow_data_loss',true),'')<>'on' THEN RAISE EXCEPTION 'discovery data exists'; END IF; END $$;
DROP FUNCTION public.discovery_receipts(text),public.discovery_branches();
DROP TABLE public.discovery_drafts,public.discovery_checks;
ALTER TABLE public.shop_work DROP COLUMN branch_scope;
