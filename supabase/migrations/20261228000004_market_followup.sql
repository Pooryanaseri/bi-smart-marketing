-- +migrate Up
ALTER TABLE public.shop_work ADD COLUMN outcome_confirmed boolean NOT NULL DEFAULT false CHECK(NOT outcome_confirmed OR result IS NOT DISTINCT FROM 'done');
GRANT UPDATE(outcome_confirmed) ON public.shop_work TO authenticated;
CREATE TABLE public.work_followups(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id(),work_id uuid NOT NULL,
 seq integer NOT NULL CHECK(seq>=0), actor uuid NOT NULL DEFAULT app.current_user_id(),
 recorded timestamptz NOT NULL DEFAULT clock_timestamp(),
 state text NOT NULL CHECK(state IN ('linked','retry','agreed','lost','closed','sold')),
 due date,customer_id uuid REFERENCES public.customers(id), invoice_id uuid REFERENCES public.invoices(id),
 PRIMARY KEY(seller_id,work_id,seq),
 FOREIGN KEY(seller_id,work_id) REFERENCES public.shop_work(seller_id,id),
 CHECK((state='linked')=(seq=0) AND (seq<>0 OR customer_id IS NOT NULL)),
 CHECK((state IN ('retry','agreed'))=(due IS NOT NULL)),CHECK((state='sold')=(invoice_id IS NOT NULL)),
 UNIQUE(seller_id,invoice_id));
CREATE INDEX shop_appointments ON public.shop_work(seller_id,appointment) WHERE appointment IS NOT NULL;
ALTER TABLE public.work_followups ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.work_followups FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(work_id,seq,state,due,customer_id,invoice_id) ON public.work_followups TO authenticated;
CREATE POLICY work_followups_read ON public.work_followups FOR SELECT TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND ((SELECT app.claimed_membership_role()) IN ('owner','staff') OR (SELECT app.shop_guide())));
CREATE POLICY work_followups_add ON public.work_followups FOR INSERT TO authenticated WITH CHECK(
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND
 (SELECT app.claimed_membership_role()) IN ('owner','staff') AND
 EXISTS(SELECT FROM public.shop_work w WHERE w.seller_id=work_followups.seller_id AND w.id=work_id AND w.appointment IS NOT NULL AND w.result='done') AND
 (customer_id IS NULL OR EXISTS(SELECT FROM public.customers c WHERE c.seller_id=work_followups.seller_id AND c.id=work_followups.customer_id AND c.erased_at IS NULL)) AND
 (invoice_id IS NULL OR EXISTS(SELECT FROM public.v_valid_invoices v WHERE v.seller_id=work_followups.seller_id AND v.id=work_followups.invoice_id AND v.status='completed')));
CREATE TRIGGER work_followups_guard BEFORE INSERT OR DELETE OR UPDATE ON public.work_followups FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER work_followups_tenant BEFORE INSERT ON public.work_followups FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER work_followups_log AFTER INSERT ON public.work_followups FOR EACH ROW EXECUTE FUNCTION app.audit_row('work_followups','seller_id','work_id,seq,state');
-- +migrate Down
DO $$ BEGIN IF (EXISTS(SELECT FROM public.work_followups) OR EXISTS(SELECT FROM public.shop_work WHERE outcome_confirmed)) AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN RAISE EXCEPTION 'followup data exists'; END IF; END $$;
DROP TABLE public.work_followups;
DROP INDEX public.shop_appointments;
ALTER TABLE public.shop_work DROP COLUMN outcome_confirmed;
