-- +migrate Up
ALTER TABLE public.hub_contacts ADD COLUMN barrier text CHECK(barrier IN ('budget','payment','choice','stock','trust','consult','time'));
GRANT INSERT(barrier),UPDATE(barrier) ON public.hub_contacts TO authenticated;
CREATE TABLE public.acquisition_votes(
 seller_id uuid PRIMARY KEY DEFAULT app.current_seller_id() REFERENCES public.sellers(id) ON DELETE CASCADE,
 demo boolean not null default false, trade text NOT NULL CHECK(length(trade) between 1 and 60),
 route text CHECK(route IN ('partner','local','social','community','search')),
 approach text CHECK(approach in ('gift','guide')),
 shared_at timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.acquisition_votes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.acquisition_votes FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,DELETE,INSERT(demo,trade,route,approach) ON public.acquisition_votes TO authenticated;
GRANT SELECT ON public.acquisition_votes TO app_definer;
CREATE POLICY vote_read ON public.acquisition_votes FOR SELECT TO app_definer USING(true);
CREATE POLICY vote_owner ON public.acquisition_votes FOR ALL TO authenticated USING(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner') WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND EXISTS(
 SELECT FROM public.sellers s left join public.business_profiles b on b.seller_id=s.id where s.id=app.current_seller_id()
 AND s.is_demo=acquisition_votes.demo AND coalesce(b.industry_key,s.industry)=acquisition_votes.trade AND acquisition_votes.trade<>'other'));
CREATE TRIGGER vote_guard BEFORE INSERT OR UPDATE OR DELETE ON public.acquisition_votes FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER vote_tenant BEFORE INSERT OR UPDATE ON public.acquisition_votes FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
GRANT CREATE ON SCHEMA public TO app_definer;
CREATE FUNCTION public.acquisition_peers() RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT jsonb_build_object('route',v.route,'approach',v.approach)
 FROM public.acquisition_votes me JOIN public.acquisition_votes v ON v.demo=me.demo AND v.trade=me.trade AND v.seller_id<>me.seller_id
 WHERE me.seller_id=app.current_seller_id() AND app.current_seller_role()='owner'
 AND me.shared_at>now()-interval '90 days' AND v.shared_at>now()-interval '90 days'
 AND v.route is not null and v.approach is not null
 GROUP BY v.route,v.approach HAVING count(*)>=5 ORDER BY count(*) DESC,v.route,v.approach LIMIT 1
$$;
ALTER FUNCTION public.acquisition_peers() OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.acquisition_peers() FROM PUBLIC,anon,app_worker,app_public_actions;
GRANT EXECUTE ON FUNCTION public.acquisition_peers() TO authenticated;
REVOKE CREATE ON SCHEMA public FROM app_definer;
CREATE OR REPLACE FUNCTION public.hub_referrals(manual boolean) RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); d date:=(now() AT TIME ZONE app.business_tz())::date; h public.hub_rules; pg public.referral_programs; c record; n int:=0; inv jsonb;
BEGIN
 IF (manual IS TRUE AND app.current_seller_role() IS DISTINCT FROM 'owner') OR (manual IS NOT TRUE AND NOT app.is_trusted_server_role()) THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO h FROM public.hub_rules WHERE seller_id=s FOR UPDATE;
 IF NOT FOUND OR h.quota=0 OR h.last_run>=d OR NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=s AND role='owner' AND status='active' AND user_id=h.author)
 OR NOT EXISTS(SELECT FROM public.messaging_settings WHERE seller_id=s AND messaging_enabled) THEN RETURN 0; END IF;
 SELECT * INTO pg FROM public.referral_programs WHERE seller_id=s AND enabled;
 IF NOT FOUND OR pg.referrer_reward_type<>'wallet' OR pg.referee_reward<=0 OR
 NOT coalesce((app.gift_gate(s,pg.referee_reward+pg.referrer_reward)->>'ok')::boolean,false) THEN RETURN 0; END IF;
 UPDATE public.hub_rules SET last_run=d WHERE seller_id=s;
 FOR c IN SELECT u.id FROM public.customers u JOIN public.v_valid_invoices i ON i.customer_id=u.id AND i.seller_id=s AND i.status='completed' AND i.purchased_at<app.day_start(d)
 WHERE u.seller_id=s AND u.erased_at IS NULL AND u.consent_sms AND u.phone IS NOT NULL AND NOT u.archived_for_marketing AND NOT app.in_global_holdout(s,u.id) AND NOT app.sms_undeliverable(s,u.id) AND NOT app.is_fatigued(s,u.id,now())
 AND NOT EXISTS (SELECT FROM public.smart_suggestions x WHERE x.seller_id=s AND x.customer_id=u.id AND x.suggestion_type='referral_invite')
 GROUP BY u.id HAVING count(*)>=pg.min_referrer_orders ORDER BY
 (select least(3,count(*)) from public.referral_logs r where r.seller_id=s and r.referrer_id=u.id and r.status='rewarded') DESC,
 (max(i.purchased_at)>=app.day_start(d-30)) DESC, least(count(distinct (i.purchased_at at time zone app.business_tz())::date),5) DESC,
 max(i.purchased_at) DESC,u.id LIMIT 80 LOOP
 inv:=app.hub_invite(c.id,d,h.author);
 IF (inv->>'invited')::boolean THEN
 PERFORM app.ensure_friend_link(s,c.id); n:=n+1; EXIT WHEN n>=h.quota;
 END IF;
 END LOOP;
 RETURN n;
END $$;

-- +migrate Down
DROP FUNCTION public.acquisition_peers();
DROP TABLE public.acquisition_votes;
ALTER TABLE public.hub_contacts DROP COLUMN barrier;
CREATE OR REPLACE FUNCTION public.hub_referrals(manual boolean) RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.require_seller(); d date:=(now() AT TIME ZONE app.business_tz())::date; h public.hub_rules; pg public.referral_programs; c record; n int:=0; inv jsonb;
BEGIN
 IF (manual IS TRUE AND app.current_seller_role() IS DISTINCT FROM 'owner') OR (manual IS NOT TRUE AND NOT app.is_trusted_server_role()) THEN RAISE EXCEPTION 'owner only' USING ERRCODE='42501'; END IF;
 SELECT * INTO h FROM public.hub_rules WHERE seller_id=s FOR UPDATE;
 IF NOT FOUND OR h.quota=0 OR h.last_run>=d OR NOT EXISTS(SELECT FROM public.seller_members WHERE seller_id=s AND role='owner' AND status='active' AND user_id=h.author)
 OR NOT EXISTS(SELECT FROM public.messaging_settings WHERE seller_id=s AND messaging_enabled) THEN RETURN 0; END IF;
 SELECT * INTO pg FROM public.referral_programs WHERE seller_id=s AND enabled;
 IF NOT FOUND OR pg.referrer_reward_type<>'wallet' OR pg.referee_reward<=0 OR
 NOT coalesce((app.gift_gate(s,pg.referee_reward+pg.referrer_reward)->>'ok')::boolean,false) THEN RETURN 0; END IF;
 UPDATE public.hub_rules SET last_run=d WHERE seller_id=s;
 FOR c IN SELECT u.id FROM public.customers u JOIN public.v_valid_invoices i ON i.customer_id=u.id AND i.seller_id=s AND i.status='completed' AND i.purchased_at<app.day_start(d)
 WHERE u.seller_id=s AND u.erased_at IS NULL AND u.consent_sms AND u.phone IS NOT NULL AND NOT u.archived_for_marketing AND NOT app.in_global_holdout(s,u.id) AND NOT app.sms_undeliverable(s,u.id) AND NOT app.is_fatigued(s,u.id,now())
 AND NOT EXISTS (SELECT FROM public.smart_suggestions x WHERE x.seller_id=s AND x.customer_id=u.id AND x.suggestion_type='referral_invite')
 GROUP BY u.id HAVING count(*)>=pg.min_referrer_orders ORDER BY max(i.purchased_at) DESC,count(*) DESC,u.id LIMIT 80 LOOP
 inv:=app.hub_invite(c.id,d,h.author);
 IF (inv->>'invited')::boolean THEN
 PERFORM app.ensure_friend_link(s,c.id); n:=n+1; EXIT WHEN n>=h.quota;
 END IF;
 END LOOP;
 RETURN n;
END $$;
