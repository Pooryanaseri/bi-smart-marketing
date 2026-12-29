-- +migrate Up
CREATE TABLE public.coach_reviews(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 id uuid NOT NULL DEFAULT gen_random_uuid(), kind text NOT NULL CHECK(kind IN ('profile','plan','campaigns','smart_suggestions')),
 body jsonb NOT NULL CHECK(jsonb_typeof(body)='object' AND octet_length(body::text)<160000),
 state text NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','info','rejected','consent','ready','done','cancelled')),
 version integer NOT NULL DEFAULT 1, reviewer uuid, authority text, decided timestamptz,
 history jsonb NOT NULL DEFAULT '[]', modified timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(seller_id,kind,id));
CREATE UNIQUE INDEX one_review_profile ON public.coach_reviews(seller_id) WHERE kind='profile';
ALTER TABLE public.coach_reviews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.coach_reviews FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(kind,id,body),UPDATE(body,state) ON public.coach_reviews TO authenticated;
GRANT SELECT ON public.coach_reviews TO app_definer;
CREATE POLICY review_read ON public.coach_reviews FOR SELECT TO app_definer USING(seller_id=(SELECT app.current_seller_id()));
CREATE POLICY reviews_scope ON public.coach_reviews TO authenticated USING(
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND
 (app.claimed_membership_role()='owner' OR (app.shop_guide() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.user_id=app.current_user_id() AND NOT(m.support_blocks && ARRAY['finance','accounting','goal','reports','sales'])))));
CREATE TRIGGER review_guard BEFORE INSERT OR DELETE OR UPDATE ON public.coach_reviews FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER review_audit AFTER INSERT OR UPDATE ON public.coach_reviews FOR EACH ROW EXECUTE FUNCTION app.audit_row('coach_reviews','seller_id','id,kind,state,version,reviewer');

CREATE FUNCTION app.review_authority() RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT CASE WHEN coalesce((SELECT p.support IS DISTINCT FROM 'monitor' FROM public.subscriptions s LEFT JOIN public.billing_plans p ON p.key=s.plan_key WHERE s.seller_id=app.current_seller_id()),
 EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id() AND m.role='support' AND m.status='active'))
 THEN 'support' ELSE 'owner' END
$$;
ALTER FUNCTION app.review_authority() OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.review_authority() FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.review_authority() TO authenticated;

CREATE FUNCTION app.review_live(person uuid,authority text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT authority=app.review_authority() AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=app.current_seller_id()
 AND m.role=authority AND m.user_id=person AND m.status='active' AND (authority='owner' OR (m.support_data AND
 NOT (m.support_blocks && ARRAY['customers','marketing','products','settings','finance','accounting','goal','reports','sales']))))
$$;
ALTER FUNCTION app.review_live(uuid,text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.review_live(uuid,text) FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.review_live(uuid,text) TO authenticated;

CREATE FUNCTION app.review_terms(data jsonb) RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT jsonb_build_object('review_profile',coalesce((select version from public.coach_reviews where seller_id=app.current_seller_id() and kind='profile'),0)) || (data-ARRAY['status','updated_at','starts_at','approved_at','approved_by','decision_note','executed_at','result_type','result_metadata_json','campaign_id'])
$$;
REVOKE ALL ON FUNCTION app.review_terms(jsonb) FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION app.review_terms(jsonb) TO authenticated,app_definer;

CREATE FUNCTION app.check_review() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
DECLARE who text:=app.claimed_membership_role(); actor uuid:=app.current_user_id();
BEGIN
 IF TG_OP='UPDATE' THEN
  NEW.version:=OLD.version+1;
  IF NEW.kind='profile' THEN
   IF who='support' AND ((OLD.body->>'noContact'='true' AND NEW.body->>'noContact' IS DISTINCT FROM 'true')
   OR (OLD.body->>'noDiscount'='true' AND NEW.body->>'noDiscount' IS DISTINCT FROM 'true')
   OR (nullif(OLD.body->>'budget','') IS NOT NULL AND (nullif(NEW.body->>'budget','') IS NULL OR (NEW.body->>'budget')::numeric>(OLD.body->>'budget')::numeric))) THEN RAISE EXCEPTION 'افزایش سقف هزینه و برداشتن محدودیت فقط با مالک است.' USING ERRCODE='42501'; END IF;
  ELSIF NEW.state='pending' AND OLD.state NOT IN ('done','cancelled') THEN
    NEW.authority:=NULL;NEW.reviewer:=NULL;NEW.decided:=NULL;
  ELSIF NEW.state='cancelled' AND OLD.state NOT IN ('done','cancelled') THEN NULL;
  ELSIF OLD.state='consent' AND NEW.state='ready' AND who='owner' AND NEW.body=OLD.body AND app.review_live(OLD.reviewer,OLD.authority) THEN NULL;
  ELSIF OLD.state='ready' AND NEW.state='done' AND who='owner' AND NEW.kind='plan' AND NEW.body-'result'=OLD.body-'result'
    AND length(btrim(NEW.body#>>'{result,note}'))>0 THEN NULL;
  ELSIF OLD.state IN ('pending','info') AND NEW.state IN ('ready','rejected','info','consent') AND app.review_live(actor,who) THEN
    IF NEW.state IN ('rejected','info') AND coalesce(length(btrim(NEW.body->>'note')),0)=0 THEN RAISE EXCEPTION 'دلیل تصمیم را ثبت کنید.'; END IF;
    IF NEW.state IN ('ready','consent') AND NEW.kind='plan' AND who='support' AND NEW.state='ready' AND
     (NEW.body->>'risk' IS DISTINCT FROM 'observe' OR NEW.body->>'cost' IS DISTINCT FROM '0') THEN RAISE EXCEPTION 'مجوز مالک لازم است.'; END IF;
    NEW.reviewer:=actor;NEW.authority:=who;NEW.decided:=now();
  ELSE RAISE EXCEPTION 'این تصمیم مجاز نیست.' USING ERRCODE='42501'; END IF;
 END IF;
 NEW.modified:=clock_timestamp();
 NEW.history:=NEW.history||jsonb_build_object('actor',actor,'role',who,'at',NEW.modified,'state',NEW.state,'note',NEW.body->>'note','action',NEW.body->>'action','version',NEW.version);
 RETURN NEW;
END $$;
CREATE TRIGGER check_review BEFORE INSERT OR UPDATE ON public.coach_reviews FOR EACH ROW EXECUTE FUNCTION app.check_review();

-- Decisions made through the old UI, bulk plan, and API meet the same gate.
CREATE FUNCTION app.guard_native_review() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF NEW.status NOT IN ('approved','running','scheduled','executed') THEN RETURN NEW; END IF;
 -- Only the table owner outside SET ROLE may restore historical, already executed records.
 IF TG_TABLE_NAME='smart_suggestions' AND NEW.status='executed' AND current_setting('role')='none'
 AND session_user=pg_get_userbyid((SELECT relowner FROM pg_class WHERE oid=TG_RELID))
 AND app.current_seller_id() IS NULL THEN RETURN NEW; END IF;
 IF NEW.seller_id IS DISTINCT FROM app.current_seller_id() THEN RAISE EXCEPTION 'فروشگاه در دسترس نیست.' USING ERRCODE='42501'; END IF;
 IF app.review_authority()<>'support' THEN RETURN NEW; END IF;
 IF (TG_OP='INSERT' OR OLD.status='draft') AND NEW.status='approved' THEN
   NEW.status:='pending_approval'; NEW.approved_by:=NULL;NEW.approved_at:=NULL; RETURN NEW;
 END IF;
 IF NOT EXISTS(SELECT FROM public.coach_reviews r WHERE r.seller_id=NEW.seller_id AND r.kind=TG_TABLE_NAME AND r.id=NEW.id
   AND r.state='ready' AND r.authority='support' AND app.review_live(r.reviewer,r.authority)
   AND r.body->'terms'=app.review_terms(to_jsonb(NEW))) THEN
   RAISE EXCEPTION 'ابتدا مربی باید همین نسخه را در بخش بررسی پیشنهادها تأیید کند.' USING ERRCODE='42501';
 END IF;
 RETURN NEW;
END $$;
ALTER FUNCTION app.guard_native_review() OWNER TO app_definer;
REVOKE ALL ON FUNCTION app.guard_native_review() FROM PUBLIC,anon,authenticated,app_worker,app_public_actions;
CREATE TRIGGER zz_review BEFORE INSERT OR UPDATE ON public.campaigns FOR EACH ROW EXECUTE FUNCTION app.guard_native_review();
CREATE TRIGGER zz_review BEFORE INSERT OR UPDATE ON public.smart_suggestions FOR EACH ROW EXECUTE FUNCTION app.guard_native_review();
-- +migrate Down
DROP TRIGGER zz_review ON public.campaigns;
DROP TRIGGER zz_review ON public.smart_suggestions;
DROP FUNCTION app.guard_native_review();
DROP TABLE public.coach_reviews;
DROP FUNCTION app.check_review(),app.review_terms(jsonb),app.review_live(uuid,text),app.review_authority();
