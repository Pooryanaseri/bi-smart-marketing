-- +migrate Up
CREATE TABLE public.market_sources (
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id) ON DELETE CASCADE,
 id uuid NOT NULL DEFAULT gen_random_uuid(),
 url text NOT NULL CHECK(length(url)<=1000 AND url LIKE 'https://%'),
 kind text NOT NULL CHECK(kind IN ('telegram','instagram','web')),
 added_at timestamptz NOT NULL DEFAULT now(),
 observation text CHECK(observation IN ('discount','shipping','gift','collection','sample','bundle','menu','hours','stock')),
 observed_at timestamptz,
 observer uuid,
 post_id bigint CHECK(post_id>0), post_at timestamptz,
 price_toman bigint CHECK(price_toman BETWEEN 1 AND 999999999999),
 PRIMARY KEY(seller_id,id), UNIQUE(seller_id,url)
);
ALTER TABLE public.market_sources ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.market_sources FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(url,kind),UPDATE(observation,observed_at,observer),DELETE ON public.market_sources TO authenticated;
CREATE POLICY market_members ON public.market_sources TO authenticated USING (
 seller_id=(SELECT app.current_seller_id()) AND NOT (app.current_claims() ? 'monitor_visit') AND
 ((SELECT app.claimed_membership_role())='owner' OR (
 (SELECT app.claimed_membership_role())='support' AND (SELECT app.shop_guide()) AND (SELECT app.support_may_enter_data())
 AND EXISTS(SELECT FROM public.seller_members m WHERE m.seller_id=market_sources.seller_id AND m.user_id=app.current_user_id()
 AND m.status='active' AND NOT(m.support_blocks && ARRAY['marketing','market','products'])))));
CREATE POLICY own_note ON public.market_sources AS RESTRICTIVE FOR UPDATE TO authenticated
 WITH CHECK(observer=app.current_user_id() AND observed_at=now());
GRANT SELECT(seller_id,id,url,kind,post_id,post_at),UPDATE(post_id,post_at,price_toman) ON public.market_sources TO app_worker;
CREATE POLICY bot ON public.market_sources TO app_worker USING (
 seller_id=(SELECT app.current_seller_id()) AND kind='telegram' AND url LIKE 'https://t.me/%');
CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON public.market_sources FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER tenant BEFORE INSERT OR UPDATE ON public.market_sources FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER log AFTER INSERT OR UPDATE OR DELETE ON public.market_sources FOR EACH ROW EXECUTE FUNCTION app.audit_row('market_sources','seller_id','id');
-- +migrate Down
DO $$ BEGIN IF EXISTS(SELECT FROM public.market_sources) AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN RAISE EXCEPTION 'market sources exist'; END IF; END $$;
DROP TABLE public.market_sources;
