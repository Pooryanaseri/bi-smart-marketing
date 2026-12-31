-- +migrate Up
ALTER TABLE public.market_sources
 ADD COLUMN rival text CHECK(length(btrim(rival)) BETWEEN 1 AND 80),
 ADD COLUMN area text CHECK(length(area)<=80),
 ADD COLUMN relation text CHECK(relation IN ('direct','indirect','example')),
 ADD COLUMN catalog boolean NOT NULL DEFAULT false CHECK(NOT catalog OR kind='web'),
 ADD COLUMN scanned_at timestamptz,
 ADD COLUMN scan_status text CHECK(scan_status IN ('checking','empty','found','error'));
GRANT INSERT(rival,area,relation),UPDATE(rival,area,relation,catalog) ON public.market_sources TO authenticated;
-- Metadata changes must never forge a previous observer or time.
DROP POLICY own_note ON public.market_sources;
CREATE FUNCTION app.market_note_guard() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 IF (NEW.observation,NEW.observer,NEW.observed_at) IS DISTINCT FROM (OLD.observation,OLD.observer,OLD.observed_at)
    AND (NEW.observer IS DISTINCT FROM app.current_user_id() OR NEW.observed_at IS DISTINCT FROM now()) THEN
   RAISE EXCEPTION 'invalid source observation' USING ERRCODE='42501';
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER check_note BEFORE UPDATE OF observation,observer,observed_at ON public.market_sources
 FOR EACH ROW EXECUTE FUNCTION app.market_note_guard();

GRANT SELECT(catalog,scanned_at,scan_status),UPDATE(scanned_at,scan_status) ON public.market_sources TO app_worker;
CREATE POLICY discover ON public.market_sources TO app_worker USING(
 seller_id=(SELECT app.current_seller_id()) AND kind='web' AND catalog);
GRANT SELECT(seller_id,source,config,enabled,adapter,legal_attestation,circuit_open_until) ON public.competitor_connectors TO app_worker;
CREATE POLICY catalog_sites ON public.competitor_connectors FOR SELECT TO app_worker USING(
 seller_id=(SELECT app.current_seller_id()) AND adapter='web_page' AND enabled AND legal_attestation IS NOT NULL);

CREATE TABLE public.market_events(
 seller_id uuid NOT NULL DEFAULT app.current_seller_id(), id uuid NOT NULL DEFAULT gen_random_uuid(),
 source_id uuid NOT NULL, occurred timestamptz NOT NULL DEFAULT now(),
 origin text NOT NULL CHECK(origin IN ('note','image','channel','forward','product')),
 item text CHECK(length(item)<=160), link text CHECK(length(link)<=500 AND link LIKE 'https://%'),
 price bigint CHECK(price BETWEEN 1 AND 999999999999), tags jsonb NOT NULL DEFAULT '{}' CHECK(jsonb_typeof(tags)='object' AND octet_length(tags::text)<=1600),
 external_key text CHECK(length(external_key)<=160),
 PRIMARY KEY(seller_id,id), UNIQUE(seller_id,source_id,external_key),
 FOREIGN KEY(seller_id,source_id) REFERENCES public.market_sources(seller_id,id) ON DELETE CASCADE);
CREATE INDEX market_history ON public.market_events(seller_id,source_id,occurred DESC);
INSERT INTO public.market_events(seller_id,source_id,origin,occurred,tags)
 SELECT seller_id,id,'note',observed_at,jsonb_build_object('note',observation) FROM public.market_sources WHERE observed_at IS NOT NULL;
INSERT INTO public.market_events(seller_id,source_id,origin,occurred,link,price)
 SELECT seller_id,id,'channel',post_at,url||'/'||post_id,price_toman FROM public.market_sources WHERE post_at IS NOT NULL;
ALTER TABLE public.market_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.market_events FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
GRANT SELECT,INSERT(source_id,origin,item,price,tags) ON public.market_events TO authenticated;
GRANT SELECT,INSERT(source_id,origin,occurred,item,link,price,tags,external_key) ON public.market_events TO app_worker;
CREATE POLICY event_scope ON public.market_events AS RESTRICTIVE TO authenticated,app_worker USING(
 seller_id=(SELECT app.current_seller_id()) AND EXISTS(SELECT FROM public.market_sources s WHERE s.seller_id=market_events.seller_id AND s.id=market_events.source_id));
CREATE POLICY read_history ON public.market_events FOR SELECT TO authenticated,app_worker USING(true);
CREATE POLICY human_input ON public.market_events FOR INSERT TO authenticated WITH CHECK(origin IN ('note','image'));
CREATE POLICY automated_input ON public.market_events FOR INSERT TO app_worker WITH CHECK(
 EXISTS(SELECT FROM public.market_sources s WHERE s.seller_id=market_events.seller_id AND s.id=source_id
 AND ((origin='product' AND s.kind='web' AND s.catalog) OR (origin IN ('channel','forward') AND s.kind='telegram'))));
CREATE TRIGGER guard BEFORE INSERT OR DELETE OR UPDATE ON public.market_events FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER tenant BEFORE INSERT OR UPDATE ON public.market_events FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER log AFTER INSERT OR UPDATE OR DELETE ON public.market_events FOR EACH ROW EXECUTE FUNCTION app.audit_row('market_events','seller_id','id');

-- +migrate Down
DO $$ BEGIN IF (EXISTS(SELECT FROM public.market_events) OR EXISTS(SELECT FROM public.market_sources WHERE rival IS NOT NULL OR catalog))
 AND coalesce(current_setting('migrate.allow_data_loss',true),'') <> 'on' THEN RAISE EXCEPTION 'market evidence exists'; END IF; END $$;
DROP TABLE public.market_events;
DROP POLICY catalog_sites ON public.competitor_connectors;
REVOKE SELECT(seller_id,source,config,enabled,adapter,legal_attestation,circuit_open_until) ON public.competitor_connectors FROM app_worker;
DROP POLICY discover ON public.market_sources;
DROP TRIGGER check_note ON public.market_sources;
DROP FUNCTION app.market_note_guard();
CREATE POLICY own_note ON public.market_sources AS RESTRICTIVE FOR UPDATE TO authenticated
 WITH CHECK(observer=app.current_user_id() AND observed_at=now());
ALTER TABLE public.market_sources DROP COLUMN rival,DROP COLUMN area,DROP COLUMN relation,DROP COLUMN catalog,DROP COLUMN scanned_at,DROP COLUMN scan_status;
