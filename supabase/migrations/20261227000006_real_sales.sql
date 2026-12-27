-- +migrate Up
CREATE TABLE public.owner_real_sales(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 through_day date NOT NULL,
 due bigint CHECK(due BETWEEN 0 AND 1000000000000),
 received bigint CHECK(received BETWEEN 0 AND due),
 mg bigint CHECK(mg BETWEEN 0 AND 1000000000000),
 CHECK((due IS NULL)=(received IS NULL) AND (due IS NOT NULL OR mg IS NOT NULL)),
 PRIMARY KEY(seller_id,through_day));
ALTER TABLE public.owner_real_sales ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.owner_real_sales FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(through_day,due,received,mg),UPDATE(due,received,mg) ON public.owner_real_sales TO authenticated;
CREATE POLICY value_owner ON public.owner_real_sales FOR ALL TO authenticated USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE TRIGGER value_guard BEFORE INSERT OR UPDATE OR DELETE ON public.owner_real_sales FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER value_tenant BEFORE INSERT OR UPDATE ON public.owner_real_sales FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER value_audit AFTER INSERT OR UPDATE ON public.owner_real_sales FOR EACH ROW EXECUTE FUNCTION app.audit_row('owner_real_sales','seller_id','through_day,due,received,mg');
-- +migrate Down
DROP TABLE public.owner_real_sales;
