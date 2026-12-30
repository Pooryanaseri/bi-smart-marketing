-- +migrate Up

-- Immutable decisions bind to the visible content as well as its revision.
CREATE TABLE public.finding_checks (
 seller_id uuid NOT NULL DEFAULT app.current_seller_id(),
 finding_id uuid NOT NULL,
 revision integer NOT NULL,
 snapshot jsonb NOT NULL,
 accepted boolean NOT NULL,
 actor uuid NOT NULL DEFAULT app.current_user_id(),
 reviewed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(seller_id,finding_id,revision),
 FOREIGN KEY(seller_id,finding_id) REFERENCES public.business_findings(seller_id,id) ON DELETE CASCADE
);
ALTER TABLE public.finding_checks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.finding_checks FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(finding_id,revision,snapshot,accepted) ON public.finding_checks TO authenticated;
CREATE POLICY current_case ON public.finding_checks AS RESTRICTIVE TO authenticated USING (
 seller_id=(SELECT app.current_seller_id()) AND EXISTS (
   SELECT FROM public.business_findings f WHERE f.seller_id=finding_checks.seller_id AND f.shared
   AND f.id=finding_checks.finding_id AND f.revision=finding_checks.revision AND f.body=finding_checks.snapshot
   AND f.body->>'kind' IS DISTINCT FROM 'intro' AND f.body->>'stage' IN ('open','doing'))
);
CREATE POLICY read_decision ON public.finding_checks FOR SELECT TO authenticated USING (true);
CREATE POLICY decide ON public.finding_checks FOR INSERT TO authenticated WITH CHECK (
 (SELECT app.claimed_membership_role())='support' AND EXISTS (
   SELECT FROM public.business_findings f WHERE f.seller_id=finding_checks.seller_id AND f.id=finding_checks.finding_id AND f.origin='owner' AND app.shop_guide() AND app.support_may_enter_data())
);
CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON public.finding_checks FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER tenant BEFORE INSERT OR UPDATE ON public.finding_checks FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER log AFTER INSERT OR UPDATE OR DELETE ON public.finding_checks FOR EACH ROW EXECUTE FUNCTION app.audit_row('finding_checks','seller_id','finding_id,revision');

-- Immutable decisions bind to the visible content as well as its revision.
CREATE TABLE public.finding_votes (
 seller_id uuid NOT NULL DEFAULT app.current_seller_id(),
 finding_id uuid NOT NULL,
 revision integer NOT NULL,
 snapshot jsonb NOT NULL,
 accepted boolean NOT NULL,
 actor uuid NOT NULL DEFAULT app.current_user_id(),
 reviewed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 PRIMARY KEY(seller_id,finding_id,revision),
 FOREIGN KEY(seller_id,finding_id) REFERENCES public.business_findings(seller_id,id) ON DELETE CASCADE
);
ALTER TABLE public.finding_votes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.finding_votes FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(finding_id,revision,snapshot,accepted) ON public.finding_votes TO authenticated;
CREATE POLICY current_case ON public.finding_votes AS RESTRICTIVE TO authenticated USING (
 seller_id=(SELECT app.current_seller_id()) AND EXISTS (
   SELECT FROM public.business_findings f WHERE f.seller_id=finding_votes.seller_id AND f.shared
   AND f.id=finding_votes.finding_id AND f.revision=finding_votes.revision AND f.body=finding_votes.snapshot
   AND f.body->>'kind' IS DISTINCT FROM 'intro' AND f.body->>'stage' IN ('open','doing'))
);
CREATE POLICY read_decision ON public.finding_votes FOR SELECT TO authenticated USING (true);
CREATE POLICY decide ON public.finding_votes FOR INSERT TO authenticated WITH CHECK (
 (SELECT app.claimed_membership_role())='owner' AND EXISTS (
   SELECT FROM public.business_findings f WHERE f.seller_id=finding_votes.seller_id AND f.id=finding_votes.finding_id AND (f.origin='support' OR EXISTS (
       SELECT FROM public.finding_checks c WHERE (c.seller_id,c.finding_id,c.revision,c.snapshot)=(f.seller_id,f.id,f.revision,f.body) AND c.accepted)))
);
CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON public.finding_votes FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER tenant BEFORE INSERT OR UPDATE ON public.finding_votes FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER log AFTER INSERT OR UPDATE OR DELETE ON public.finding_votes FOR EACH ROW EXECUTE FUNCTION app.audit_row('finding_votes','seller_id','finding_id,revision');

-- +migrate Down
DROP TABLE public.finding_votes;
DROP TABLE public.finding_checks;
