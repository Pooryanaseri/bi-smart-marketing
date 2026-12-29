-- +migrate Up
CREATE TABLE public.business_findings (
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 id uuid NOT NULL DEFAULT gen_random_uuid(),
 author uuid NOT NULL DEFAULT app.current_user_id(),
 origin text NOT NULL DEFAULT app.claimed_membership_role() CHECK(origin IN ('owner','support')),
 saved timestamptz NOT NULL DEFAULT clock_timestamp(),
 revision integer NOT NULL DEFAULT 1,
 shared boolean NOT NULL DEFAULT false,
 body jsonb NOT NULL CHECK(jsonb_typeof(body)='object' AND octet_length(body::text)<=64000 AND length(btrim(coalesce(body->>'title',''))) BETWEEN 1 AND 160),
 PRIMARY KEY(seller_id,id)
);
ALTER TABLE public.business_findings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.business_findings FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT, INSERT(body,shared),UPDATE(body,shared,revision),DELETE ON public.business_findings TO authenticated;
CREATE POLICY findings_access ON public.business_findings AS RESTRICTIVE TO authenticated USING (
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit')
 AND ((SELECT app.claimed_membership_role())='owner' OR (SELECT app.shop_guide()))
);
CREATE POLICY findings_personal ON public.business_findings TO authenticated USING (
 author=(SELECT app.current_user_id()) AND origin=(SELECT app.claimed_membership_role())
) WITH CHECK (
 author=(SELECT app.current_user_id()) AND origin=(SELECT app.claimed_membership_role())
 AND (origin='owner' OR (SELECT app.support_may_enter_data()))
);
CREATE POLICY findings_exchange ON public.business_findings FOR SELECT TO authenticated USING (
 shared AND origin<>(SELECT app.claimed_membership_role())
);
CREATE TRIGGER finding_guard BEFORE INSERT OR DELETE OR UPDATE ON public.business_findings FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER finding_tenant BEFORE INSERT OR UPDATE ON public.business_findings FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER finding_log AFTER INSERT OR UPDATE OR DELETE ON public.business_findings FOR EACH ROW EXECUTE FUNCTION app.audit_row('business_findings','seller_id','id,revision');
-- +migrate Down
DROP TABLE public.business_findings;
