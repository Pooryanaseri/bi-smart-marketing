-- +migrate Up
CREATE TABLE public.studio_queue (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 seller_id uuid NOT NULL DEFAULT app.current_seller_id() REFERENCES public.sellers(id),
 author uuid NOT NULL DEFAULT app.current_user_id(),
 created_at timestamptz NOT NULL DEFAULT now(),
 due timestamptz NOT NULL,
 product_id uuid NOT NULL,
 product_name text NOT NULL,
 price numeric NOT NULL,
 channel text NOT NULL CHECK(channel IN ('telegram','bale','instagram')),
 destination text NOT NULL CHECK(length(destination) BETWEEN 1 AND 64),
 caption text NOT NULL CHECK(length(caption) BETWEEN 1 AND 1000),
 picture bytea CHECK(octet_length(picture) BETWEEN 100 AND 2200000),
 nonce uuid NOT NULL,
 state text NOT NULL DEFAULT 'queued' CHECK(state IN ('queued','sending','sent','cancelled','review','unknown','rejected')),
 claimed timestamptz,
 receipt text CHECK(length(receipt)<=96),
 media_key uuid,
 UNIQUE(seller_id,nonce),
 CHECK (state<>'queued' OR picture IS NOT NULL)
);
CREATE INDEX studio_due ON public.studio_queue(seller_id,state,due);
CREATE INDEX studio_media ON public.studio_queue(media_key) WHERE media_key IS NOT NULL;
ALTER TABLE public.studio_queue ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.studio_queue FROM PUBLIC,authenticated,anon,app_worker,app_definer,app_public_actions;
CREATE POLICY studio_read ON public.studio_queue FOR SELECT TO authenticated USING
 (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner');
CREATE POLICY studio_add ON public.studio_queue FOR INSERT TO authenticated WITH CHECK
 (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND author=(SELECT app.current_user_id()) AND state='queued' AND due BETWEEN now()-interval '1 minute' AND now()+interval '31 days');
CREATE POLICY studio_stop ON public.studio_queue FOR UPDATE TO authenticated USING
 (seller_id=(SELECT app.current_seller_id()) AND (SELECT app.claimed_membership_role())='owner' AND state='queued')
 WITH CHECK(seller_id=(SELECT app.current_seller_id()) AND state='cancelled' AND picture IS NULL);
GRANT SELECT, INSERT(due,product_id,product_name,price,channel,destination,caption,picture,nonce), UPDATE(state,picture) ON public.studio_queue TO authenticated;
CREATE POLICY studio_work ON public.studio_queue FOR ALL TO app_definer
 USING(seller_id=(SELECT app.current_seller_id())) WITH CHECK(seller_id=(SELECT app.current_seller_id()));
GRANT SELECT,UPDATE(state,claimed,receipt,media_key,picture) ON public.studio_queue TO app_definer;
-- Meta fetches a single approved JPEG during dispatch. A random capability never exposes the post text or seller.
CREATE POLICY studio_image ON public.studio_queue FOR SELECT TO app_public_actions USING (
 channel='instagram' AND state='sending' AND claimed>now()-interval '5 minutes'
 AND media_key=nullif(current_setting('app.studio_media',true),'')::uuid);
GRANT SELECT(picture) ON public.studio_queue TO app_public_actions;
CREATE TRIGGER zz_studio_support_guard BEFORE INSERT OR UPDATE OR DELETE ON public.studio_queue FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
CREATE TRIGGER studio_seller BEFORE INSERT OR UPDATE ON public.studio_queue FOR EACH ROW EXECUTE FUNCTION app.enforce_seller_id();
CREATE TRIGGER studio_audit AFTER INSERT OR UPDATE ON public.studio_queue FOR EACH ROW EXECUTE FUNCTION app.audit_row('studio_queue','seller_id','author,due,product_id,channel,state');
CREATE FUNCTION public.job_studio_take() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s uuid:=app.current_seller_id(); q public.studio_queue; k uuid;
BEGIN
 IF s IS NULL THEN RAISE EXCEPTION 'missing store' USING ERRCODE='42501'; END IF;
 UPDATE public.studio_queue SET state='unknown',media_key=NULL,picture=NULL
 WHERE seller_id=s AND state='sending' AND claimed<now()-interval '10 minutes';
 SELECT * INTO q FROM public.studio_queue WHERE seller_id=s AND state='queued' AND due<=now()
 ORDER BY due,id FOR UPDATE SKIP LOCKED LIMIT 1;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF q.due<now()-interval '30 minutes'
 OR NOT EXISTS (SELECT FROM public.seller_members WHERE seller_id=s AND user_id=q.author AND role='owner' AND status='active')
 OR NOT EXISTS (SELECT FROM public.messaging_settings WHERE seller_id=s AND messaging_enabled)
 OR NOT EXISTS (SELECT FROM public.products p WHERE p.seller_id=s AND p.id=q.product_id AND p.is_active AND p.name=q.product_name AND p.sale_price=q.price)
 OR coalesce((SELECT sum(quantity) FROM public.inventory_events WHERE seller_id=s AND product_id=q.product_id),0)<=0
 THEN UPDATE public.studio_queue SET state='review',picture=NULL WHERE id=q.id; RETURN '{"blocked":true}'::jsonb; END IF;
 IF q.channel='instagram' THEN k:=gen_random_uuid(); END IF;
 UPDATE public.studio_queue SET state='sending',claimed=now(),media_key=k WHERE id=q.id;
 RETURN jsonb_build_object('id',q.id,'channel',q.channel,'destination',q.destination,'caption',q.caption,'key',k,
 'image',CASE WHEN k IS NULL THEN encode(q.picture,'base64') END);
END $$;
CREATE FUNCTION public.job_studio_done(item uuid,result text,remote_id text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF result NOT IN ('sent','review','unknown','rejected') THEN RAISE EXCEPTION 'invalid state'; END IF;
 UPDATE public.studio_queue SET state=result,receipt=left(remote_id,96),picture=NULL,media_key=NULL
 WHERE seller_id=app.current_seller_id() AND id=item AND state='sending';
END $$;
ALTER FUNCTION public.job_studio_take() OWNER TO app_definer;
ALTER FUNCTION public.job_studio_done(uuid,text,text) OWNER TO app_definer;
REVOKE ALL ON FUNCTION public.job_studio_take(), public.job_studio_done(uuid,text,text) FROM PUBLIC,authenticated,anon,app_public_actions;
GRANT EXECUTE ON FUNCTION public.job_studio_take(),public.job_studio_done(uuid,text,text) TO app_worker;
-- +migrate Down
DO $$ BEGIN
 IF EXISTS(SELECT FROM public.studio_queue) AND current_setting('migrate.allow_data_loss',true) IS DISTINCT FROM 'on' THEN
 RAISE EXCEPTION 'studio queue contains posts'; END IF;
END $$;
DROP FUNCTION public.job_studio_take(),public.job_studio_done(uuid,text,text);
DROP TABLE public.studio_queue;
