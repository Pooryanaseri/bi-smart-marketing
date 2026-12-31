-- +migrate Up
DROP TRIGGER IF EXISTS renewal_guard ON public.renewal_requests;
CREATE TRIGGER renewal_guard BEFORE INSERT OR UPDATE OR DELETE ON public.renewal_requests FOR EACH STATEMENT EXECUTE FUNCTION app.guard_support_write();
-- Reconcile databases upgraded from early coach releases, without replacing approval data or grants.
CREATE OR REPLACE FUNCTION app.review_terms(data jsonb) RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT jsonb_build_object('review_profile',coalesce((select version from public.coach_reviews where seller_id=app.current_seller_id() and kind='profile'),0)) || (data-ARRAY['status','updated_at','starts_at','approved_at','approved_by','decision_note','executed_at','result_type','result_metadata_json','campaign_id'])
$$;

CREATE OR REPLACE FUNCTION app.guard_native_review() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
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

CREATE OR REPLACE FUNCTION app.growth_count(s uuid,u uuid,k text,t timestamptz,e timestamptz) RETURNS int
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE k
WHEN 'contacts' THEN (SELECT count(*) FROM public.call_logs WHERE seller_id=s AND called_at>=t AND called_at<$5)
    WHEN 'addons' THEN (SELECT count(*) FROM public.till_addons WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'decisions' THEN (SELECT count(*) FROM public.insights WHERE seller_id=s AND decided_by=u AND decided_at>=t AND decided_at<$5)
    WHEN 'close' THEN (SELECT count(*) FROM public.acc_cash_closes WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'expenses' THEN (SELECT count(*) FROM public.acc_entries e WHERE e.seller_id=s AND e.kind='expense'
      AND e.created_at>=t AND e.created_at<$5 AND NOT EXISTS
      (SELECT FROM public.acc_entries r WHERE r.seller_id=e.seller_id AND r.reverses_id=e.id AND r.created_at<$5))
    WHEN 'stocktake' THEN (SELECT count(DISTINCT product_id) FROM public.inventory_events WHERE seller_id=s AND event_type='adjustment' AND created_at>=t AND created_at<$5)
    WHEN 'prices' THEN (SELECT count(DISTINCT (tracking_id,observed_at,price)) FROM public.competitor_price_observations WHERE seller_id=s AND price>0 AND (origin IN ('manual','csv') OR (origin LIKE 'adapter:%' AND availability='in_stock'))
       AND created_at>=t AND created_at<$5)
    WHEN 'inquiries' THEN (SELECT count(*) FROM public.inquiries WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'followup' THEN (SELECT count(*) FROM public.inquiries WHERE seller_id=s AND followed_up_at>=t AND followed_up_at<$5)
    WHEN 'reasons' THEN (SELECT count(*) FROM public.return_reasons WHERE seller_id=s AND created_at>=t AND created_at<$5)
 ELSE 0 END::int
$$;

-- +migrate Down
-- Keep the canonical definitions already present in a clean install of version 4.
CREATE OR REPLACE FUNCTION app.growth_count(s uuid,u uuid,k text,t timestamptz,e timestamptz) RETURNS int
LANGUAGE sql STABLE SET search_path='' AS $$
 SELECT CASE k
WHEN 'contacts' THEN (SELECT count(*) FROM public.call_logs WHERE seller_id=s AND called_at>=t AND called_at<$5)
    WHEN 'addons' THEN (SELECT count(*) FROM public.till_addons WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'decisions' THEN (SELECT count(*) FROM public.insights WHERE seller_id=s AND decided_by=u AND decided_at>=t AND decided_at<$5)
    WHEN 'close' THEN (SELECT count(*) FROM public.acc_cash_closes WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'expenses' THEN (SELECT count(*) FROM public.acc_entries e WHERE e.seller_id=s AND e.kind='expense'
      AND e.created_at>=t AND e.created_at<$5 AND NOT EXISTS
      (SELECT FROM public.acc_entries r WHERE r.seller_id=e.seller_id AND r.reverses_id=e.id AND r.created_at<$5))
    WHEN 'stocktake' THEN (SELECT count(DISTINCT product_id) FROM public.inventory_events WHERE seller_id=s AND event_type='adjustment' AND created_at>=t AND created_at<$5)
    WHEN 'prices' THEN (SELECT count(*) FROM public.competitor_price_observations WHERE seller_id=s AND origin IN ('manual','csv')
       AND created_at>=t AND created_at<$5)
    WHEN 'inquiries' THEN (SELECT count(*) FROM public.inquiries WHERE seller_id=s AND created_at>=t AND created_at<$5)
    WHEN 'followup' THEN (SELECT count(*) FROM public.inquiries WHERE seller_id=s AND followed_up_at>=t AND followed_up_at<$5)
    WHEN 'reasons' THEN (SELECT count(*) FROM public.return_reasons WHERE seller_id=s AND created_at>=t AND created_at<$5)
 ELSE 0 END::int
$$;
